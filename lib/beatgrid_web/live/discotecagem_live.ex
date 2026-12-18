defmodule BeatgridWeb.DiscotecagemLive do
  @moduledoc """
  A mesa de discotecagem: dois decks visíveis (inspirados na Numark DJ2GO2 Touch),
  mixer central com crossfader e eco, e reprodução automática de um set com as
  transições acontecendo NA TELA — para estudar e para dançar.

  Divisão de autoridade (regras do post-mortem da mesa antiga, ver
  docs/superpowers/specs/2026-07-02-discotecagem-design.md):

    * O SERVIDOR é o dono da ordem do set. Ele mantém o ponteiro (faixa atual) e
      empurra ao cliente apenas uma *dica revogável* da próxima entrada
      (`dj_hint`, via `Sets.entry_after/2` com leitura fresca). Edições no set
      chegam por `{:set_changed, id}` e substituem a dica antes da transição.
    * O CLIENTE (hook `.DjConsole` + `assets/js/dj/engine.js`) é o dono do áudio:
      dois `<audio>` fixos, ganho SÓ por automação WebAudio, transição disparada
      no deck ocioso com gate de `canplay`. Ele reporta `transition_started` /
      `track_ended` / `deck_error` e o servidor adota a realidade sonora.
    * Um único avanço por fronteira de faixa (token no engine + dica trocada a
      cada avanço) — nunca os dois lados avançando ao mesmo tempo.

  A controladora MIDI entra pelo hook `.DjMidi` (Web MIDI), que traduz mensagens
  cruas em ações semânticas (`assets/js/dj/midi_map.js`) e as despacha ao console
  por eventos de janela — a mesa na tela espelha cada gesto físico.
  """
  use BeatgridWeb, :live_view
  on_mount BeatgridWeb.SetNames

  import BeatgridWeb.BoothInstruments,
    only: [deck_panel: 1, deck_pads: 1, mixer: 1, next_card: 1, show_timeline: 1]

  import BeatgridWeb.BoothTracks, only: [queue_panel: 1, library_panel: 1, version_path: 1]

  import BeatgridWeb.UI

  alias Beatgrid.Analysis
  alias Beatgrid.BoothQueue
  alias Beatgrid.GroupSessions
  alias Beatgrid.GroupSessions.Session
  alias Beatgrid.Library
  import Beatgrid.Library.Track, only: [playback_id: 1]
  alias Beatgrid.Library.Health
  alias Beatgrid.Library.MusicalOpening
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Lyrics
  alias Beatgrid.Playback
  alias Beatgrid.SetGroups
  alias Beatgrid.Sets
  alias BeatgridWeb.BoothLibrary
  alias BeatgridWeb.RecordOpening
  alias BeatgridWeb.SetChoices
  alias BeatgridWeb.TrackIdentity

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Analysis.subscribe_grids()
      Playback.subscribe_markers()
      Lyrics.subscribe()
      SetGroups.subscribe()
      GroupSessions.subscribe()
    end

    {:ok,
     socket
     |> assign(
       page_title: "Discotecagem",
       sets: Sets.list(),
       group_picker: nil,
       set_health: Sets.set_health(),
       set: nil,
       fx_set_profile: nil,
       recover_client_set?: true,
       entries: [],
       subscribed_sets: MapSet.new(),
       deck_a: nil,
       deck_b: nil,
       lyrics_a: [],
       lyrics_b: [],
       active_deck: nil,
       playing?: false,
       auto?: true,
       # Ao fim da última faixa o set recomeça pela primeira. O navegador guarda a
       # escolha (localStorage) e a reporta no mount e na reconexão.
       loop_set?: true,
       pointer_id: nil,
       predecessors: nil,
       room_available?: true,
       # Faixas que já foram ao ar nesta sessão do set (deck_started/transição).
       # Efêmero e por-set: zera ao trocar de set. Marca a Fila e a Biblioteca.
       played: MapSet.new(),
       hint: nil,
       hint_deck: nil,
       preflight: nil,
       rail_tab: nil,
       crate: BoothLibrary.search(%BoothLibrary{}, %{}),
       library_folders: Library.GenreFolders.list(),
       lyric_pick: %{},
       lyric_announce: "",
       queue_announce: "",
       queue_undo: nil,
       # Booth problems of every listed track (Fila + Biblioteca), read when either
       # list changes; and the seat being handed to another recording, if any.
       health: %{},
       swapping: nil,
       midi: %{connected: false, name: nil}
     )
     |> SetChoices.refresh()
     |> refresh_health()}
  end

  # ── seleção e partida ────────────────────────────────────────────────────────

  @impl true
  def handle_params(params, _uri, socket) do
    id = params["set"]
    socket = assign(socket, :group_picker, nil)

    cond do
      id == (socket.assigns.set && socket.assigns.set.id) -> {:noreply, socket}
      is_nil(id) -> {:noreply, clear_selected_set(socket)}
      true -> {:noreply, select_set(socket, id)}
    end
  end

  @impl true
  def handle_event("select_set", %{"set_id" => ""}, socket),
    do: {:noreply, push_patch(socket, to: ~p"/discotecagem")}

  def handle_event("select_set", %{"set_id" => id}, socket),
    do: {:noreply, push_patch(socket, to: ~p"/discotecagem?set=#{id}")}

  def handle_event("browse_groups", _, socket) do
    {:noreply,
     if(socket.assigns.group_picker,
       do: assign(socket, :group_picker, nil),
       else: browse_groups(socket)
     )}
  end

  def handle_event("close_groups", _, socket), do: {:noreply, assign(socket, :group_picker, nil)}

  def handle_event("open_group", %{"group" => id}, socket) do
    with %{groups: groups} <- socket.assigns.group_picker,
         true <- Enum.any?(groups, &(&1.id == id && &1.ready)),
         {:ok, session} <- GroupSessions.start(id, :booth) do
      {:noreply, push_patch(socket, to: ~p"/discotecagem?set=#{session.id}")}
    else
      _ ->
        {:noreply,
         socket
         |> browse_groups()
         |> put_flash(:error, "Confira os blocos do grupo. A fila atual foi mantida.")}
    end
  end

  def handle_event(
        "save_fx_profile",
        %{"set_id" => set_id, "profile" => profile},
        %{assigns: %{set: %{id: set_id} = set}} = socket
      )
      when is_binary(profile) do
    case BoothQueue.save_profile(set, if(profile == "", do: nil, else: profile), :booth) do
      {:ok, saved} -> {:reply, %{ok: true}, assign(socket, :fx_set_profile, saved)}
      {:error, _} -> {:reply, %{ok: false}, socket}
    end
  end

  def handle_event("save_fx_profile", _params, socket), do: {:reply, %{ok: false}, socket}

  def handle_event("room_output", %{"available" => available}, socket) when is_boolean(available),
    do: {:noreply, assign(socket, room_available?: available)}

  def handle_event(
        "copy_session",
        %{"id" => id},
        %{assigns: %{set: %Session{id: id} = session}} = socket
      ) do
    case GroupSessions.copy(session, :booth) do
      {:ok, _} ->
        {:noreply, put_flash(socket, :info, "Cópia da fila salva nas sessões do grupo.")}

      _ ->
        {:noreply, put_flash(socket, :error, "Não foi possível salvar a cópia.")}
    end
  end

  def handle_event("copy_session", _, socket), do: {:noreply, socket}

  def handle_event("play_set", _params, %{assigns: %{room_available?: false}} = socket),
    do: {:noreply, socket}

  def handle_event("play_set", _params, %{assigns: %{set: %{} = set}} = socket) do
    case BoothQueue.entries(set) do
      [] ->
        {:noreply,
         put_flash(
           socket,
           :error,
           if(match?(%Session{}, set), do: "Fila vazia.", else: "Este set está vazio.")
         )}

      [first | _] = entries ->
        Playback.set_now_playing(%{track_id: first.track.id, set_id: set.id})
        Playback.activate_quiet_mode()

        {:noreply,
         socket
         |> assign(
           entries: entries,
           deck_a: first.track,
           lyrics_a: Lyrics.lines(first.track),
           active_deck: "a",
           playing?: true,
           pointer_id: playback_id(first.track),
           predecessors: nil,
           # dj_stop wipes the client's armed hint — a restart must re-push the
           # same hint, so the dedupe cannot compare against the stale assign
           hint: nil
         )
         |> push_event("dj_stop", %{})
         |> push_event("dj_auto", %{on: socket.assigns.auto?})
         |> push_event("dj_load", %{
           deck: "a",
           track: track_payload(first.track),
           autoplay: true,
           set_id: set.id,
           at_ms: default_start(first.track)
         })
         |> push_hint(Sets.hint_after(entries, playback_id(first.track), nil, loop_opts(socket)))}
    end
  end

  def handle_event("play_set", _params, socket), do: {:noreply, socket}

  # The selected owner is a set or a private performance. Each edit carries the
  # owner ID, so a stale action cannot modify a different queue.
  def handle_event(
        "queue_add",
        %{"set_id" => set_id, "track_id" => id} = params,
        %{assigns: %{set: %{id: set_id} = set}} = socket
      ) do
    with {:ok, place} <- queue_place(params),
         %{} = track <- get_track(id),
         {:ok, added} <- queue_add(socket.assigns, track, place) do
      {:noreply, announce_queue(socket, added, if(place == :next, do: :next, else: :added))}
    else
      :invalid ->
        {:noreply, socket}

      {:error, %{code: :invalid_position}} ->
        {:noreply,
         socket
         |> refresh_queue(BoothQueue.entries(set))
         |> put_flash(:error, "A fila mudou. Escolha a posição de novo.")}

      _missing ->
        {:noreply, put_flash(socket, :error, "Faixa não encontrada — atualize a lista.")}
    end
  end

  def handle_event(
        "queue_move",
        %{"set_id" => set_id, "track_id" => id, "to" => to},
        %{assigns: %{set: %{id: set_id} = set}} = socket
      ) do
    with %{track: track} <- in_set_entry(socket, id),
         {:ok, position} <- queue_place(%{"to" => to}),
         {:ok, _ordinal} <- BoothQueue.move(set, id, position, :booth) do
      {:noreply, announce_queue(socket, track, :moved)}
    else
      _stale -> {:noreply, refresh_queue(socket, BoothQueue.entries(set))}
    end
  end

  def handle_event(
        "queue_remove",
        %{"set_id" => set_id, "track_id" => id},
        %{assigns: %{set: %{id: set_id} = set, pointer_id: pointer}} = socket
      ) do
    case in_set_entry(socket, id) do
      %{track: _} when id == pointer ->
        {:noreply, put_flash(socket, :error, "A faixa no ar não sai da fila.")}

      %{track: track} ->
        case BoothQueue.remove(set, track, :booth) do
          {:ok, undo} ->
            socket = assign(socket, queue_undo: Map.put(undo, :token, Ecto.UUID.generate()))
            {:noreply, announce_queue(socket, track, :removed)}

          {:error, _} ->
            {:noreply, refresh_queue(socket, BoothQueue.entries(set))}
        end

      nil ->
        {:noreply, socket}
    end
  end

  # A late click must never undo a more recent removal, even for the same recording.
  def handle_event(
        "queue_undo",
        %{"set_id" => set_id, "token" => token},
        %{
          assigns: %{
            set: %{id: set_id} = set,
            queue_undo: %{token: token, entry: seat, order: order}
          }
        } = socket
      ) do
    case BoothQueue.restore(set, seat, order, :booth) do
      :ok ->
        {:noreply, socket |> assign(queue_undo: nil) |> announce_queue(seat.track, :added)}

      {:error, %{code: :stale_order}} ->
        {:noreply,
         socket
         |> refresh_queue(BoothQueue.entries(set))
         |> put_flash(:error, "A fila mudou. Não foi possível desfazer a remoção.")}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Não foi possível devolver a faixa à fila.")}
    end
  end

  # ── saúde na linha: trocar a gravação de um lugar da fila, marcar defeito ──

  def handle_event(
        "swap_start",
        %{"set_id" => set_id, "track_id" => id},
        %{assigns: %{set: %{id: set_id}}} = socket
      ) do
    case in_set_entry(socket, id) do
      %{track: track, position: position} ->
        if swappable?(socket.assigns, id) do
          query = track.tag_title || Path.rootname(track.filename)

          {:noreply,
           socket
           |> assign(
             swapping: %{track: track, position: position, token: Ecto.UUID.generate()},
             rail_tab: "biblioteca",
             crate: BoothLibrary.search(socket.assigns.crate, %{"q" => query}),
             lyric_pick: %{},
             lyric_announce: ""
           )
           |> refresh_health()}
        else
          {:noreply, put_flash(socket, :error, swap_refusal())}
        end

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("swap_cancel", _params, socket), do: {:noreply, assign(socket, swapping: nil)}

  def handle_event(
        "queue_replace",
        %{"set_id" => set_id, "track_id" => id, "token" => token},
        %{
          assigns: %{
            set: %{id: set_id} = set,
            swapping: %{track: old, position: position, token: token}
          }
        } = socket
      ) do
    with {:swappable, true} <- {:swappable, swappable?(socket.assigns, playback_id(old))},
         %{} = new <- get_track(id),
         {:ok, _seat} <- BoothQueue.replace(set, old, new, position, :booth) do
      artist = if new.tag_artist, do: " (#{new.tag_artist})", else: ""
      text = "#{new.tag_title || new.filename}#{artist} entrou no nº #{position}"

      {:noreply,
       socket
       |> assign(swapping: nil)
       |> refresh_queue(BoothQueue.entries(set))
       |> assign(queue_announce: text)}
    else
      {:swappable, false} ->
        {:noreply, socket |> assign(swapping: nil) |> put_flash(:error, swap_refusal())}

      _stale ->
        {:noreply,
         socket
         |> assign(swapping: nil)
         |> refresh_queue(BoothQueue.entries(set))
         |> put_flash(:error, "A troca não foi feita: a fila mudou. Confira e tente de novo.")}
    end
  end

  def handle_event("toggle_defect", %{"track_id" => id}, socket) do
    with %{} = track <- get_track(id),
         {:ok, _track} <- Tracks.toggle_defect(track) do
      {:noreply, refresh_health(socket)}
    else
      _missing ->
        {:noreply, put_flash(socket, :error, "Faixa não encontrada — atualize a lista.")}
    end
  end

  def handle_event(event, _params, socket)
      when event in [
             "queue_add",
             "queue_move",
             "queue_remove",
             "queue_undo",
             "swap_start",
             "queue_replace"
           ],
      do: {:noreply, socket}

  def handle_event("load_deck", %{"deck" => deck, "track_id" => id} = params, socket)
      when deck in ["a", "b"] do
    # The engine checks the platter when the LOAD arrives. A silent breather
    # still owns the set pointer while its outgoing platter is free.
    key = BoothQueue.load_key(socket.assigns.entries, socket.assigns.pointer_id, id)

    with %{} = track <- get_track(key),
         nil <- Health.blocking_problem(track) do
      {at_ms, socket} = load_position(socket, params["at_ms"], track)

      {:noreply,
       push_event(socket, "dj_load", %{
         deck: deck,
         track: track_payload(track),
         autoplay: false,
         at_ms: at_ms
       })}
    else
      nil ->
        {:noreply, put_flash(socket, :error, "Faixa não encontrada — atualize a lista.")}

      problem ->
        message = "#{health_label(problem)}. O deck #{String.upcase(deck)} não foi alterado."
        {:noreply, socket |> refresh_health() |> put_flash(:error, message)}
    end
  end

  # Ejeta um deck parado (o cliente ainda recusa se estiver audível).
  # Marcar: a cue where the deck's needle stands, kept on the track like any other
  # marker. Every view holding the track hears about it (markers_changed).
  def handle_event("mark_cue", %{"deck" => deck, "ms" => ms}, socket)
      when deck in ["a", "b"] and is_integer(ms) and ms >= 0 do
    track = socket.assigns[Map.fetch!(%{"a" => :deck_a, "b" => :deck_b}, deck)]

    socket =
      with %{} = track <- track,
           true <- is_nil(track.duration_ms) or ms < track.duration_ms,
           {:ok, _track} <- Tracks.add_marker(track, ms) do
        Playback.broadcast_markers_changed(track.id)
        socket
      else
        _ -> put_flash(socket, :error, "Não foi possível marcar o cue nessa posição.")
      end

    {:noreply, socket}
  end

  def handle_event("mark_cue", _params, socket), do: {:noreply, socket}

  def handle_event("eject_deck", %{"deck" => deck}, socket) when deck in ["a", "b"] do
    if socket.assigns.playing? and socket.assigns.active_deck == deck do
      {:noreply, put_flash(socket, :error, "Deck #{String.upcase(deck)} está no ar.")}
    else
      {:noreply, push_event(socket, "dj_eject", %{deck: deck})}
    end
  end

  # The browser owns both platters. Publish the result only after the
  # engine has checked for a live deck, a held cue or a scratch in progress.
  def handle_event("deck_loaded", %{"deck" => deck, "track_id" => id} = params, socket)
      when deck in ["a", "b"] do
    case get_track(id) do
      nil ->
        {:noreply, socket}

      track ->
        socket = socket |> release_replaced_pause(deck, id) |> assign_deck(deck, track)
        previous = params["replaced_hint_id"]

        case socket.assigns.hint do
          %{delivery_id: ^previous, planned_track_id: ^id} = hint when id != previous ->
            {:noreply, restore_planned_hint(socket, hint, track)}

          %{delivery_id: ^previous} = hint ->
            hint = hint |> replace_hint_track(track) |> read_pair_evidence()
            {:noreply, assign(socket, hint: hint, hint_deck: deck)}

          _ ->
            {:noreply, socket}
        end
    end
  end

  def handle_event("deck_ejected", %{"deck" => deck}, socket) when deck in ["a", "b"] do
    socket = socket |> release_replaced_pause(deck, nil) |> assign_deck(deck, nil)
    {:noreply, if(socket.assigns.hint_deck == deck, do: push_hint(socket, nil), else: socket)}
  end

  # ── fila ↔ biblioteca (o botão do browse alterna; girar navega as linhas) ──

  def handle_event("rail_tab", %{"tab" => tab}, socket) when tab in ["fila", "biblioteca"],
    do: {:noreply, assign(socket, rail_tab: tab)}

  def handle_event("toggle_rail_tab", _params, socket) do
    tab = if browse_target(socket.assigns) == "fila", do: "biblioteca", else: "fila"
    {:noreply, assign(socket, rail_tab: tab)}
  end

  def handle_event("search_library", params, socket),
    do: show_library(socket, BoothLibrary.search(socket.assigns.crate, params))

  def handle_event("clear_library", _, socket),
    do: show_library(socket, BoothLibrary.clear(socket.assigns.crate))

  def handle_event("remove_library_filter", params, socket),
    do: show_library(socket, BoothLibrary.remove_filter(socket.assigns.crate, params))

  def handle_event("reset_library", _, socket),
    do: show_library(socket, BoothLibrary.reset(socket.assigns.crate))

  def handle_event("swap_library_bpm", _, socket),
    do: show_library(socket, BoothLibrary.swap_bpm(socket.assigns.crate))

  def handle_event("reverse_library", _, socket),
    do: show_library(socket, BoothLibrary.reverse(socket.assigns.crate))

  def handle_event("library_page", params, socket),
    do: show_library(socket, BoothLibrary.navigate(socket.assigns.crate, params))

  # Which of a track's matching verses its library row shows and loads.
  def handle_event("step_lyric_hit", %{"track_id" => id, "dir" => dir}, socket)
      when dir in ["1", "-1"] do
    case Enum.find(socket.assigns.crate.tracks, &(&1.id == id)) do
      %{lyric_hits: [_ | _] = hits} ->
        index =
          Integer.mod(
            Map.get(socket.assigns.lyric_pick, id, 0) + String.to_integer(dir),
            length(hits)
          )

        hit = Enum.at(hits, index)

        {:noreply,
         assign(socket,
           lyric_pick: Map.put(socket.assigns.lyric_pick, id, index),
           lyric_announce: "Verso #{index + 1} de #{length(hits)}, em #{format_ms(hit.ms)}"
         )}

      _ ->
        {:noreply, socket}
    end
  end

  # O cliente avisa quando os DOIS decks silenciaram (pausa manual, fim sem
  # próxima, player global assumiu): o quiet mode não pode ficar preso ligado
  # com a sala em silêncio, e um deck pausado pode receber carga.
  def handle_event("console_idle", _params, socket) do
    Playback.deactivate_quiet_mode()
    {:noreply, assign(socket, playing?: false)}
  end

  def handle_event("toggle_auto", _params, socket) do
    auto = not socket.assigns.auto?
    {:noreply, socket |> assign(auto?: auto) |> push_event("dj_auto", %{on: auto})}
  end

  def handle_event("toggle_loop", _params, socket) do
    loop = not socket.assigns.loop_set?
    {:noreply, socket |> set_loop(loop) |> push_event("dj_loop", %{on: loop})}
  end

  def handle_event("set_loop", %{"on" => loop}, socket) when is_boolean(loop),
    do: {:noreply, set_loop(socket, loop)}

  def handle_event("stop_all", _params, socket) do
    Playback.release_now_playing()
    Playback.deactivate_quiet_mode()

    {:noreply,
     socket
     |> assign(playing?: false, active_deck: nil, pointer_id: nil, hint: nil, hint_deck: nil)
     |> push_event("dj_stop", %{})}
  end

  # ── protocolo do console (o cliente reporta, o servidor adota a realidade) ──

  def handle_event("deck_started", %{"deck" => deck, "track_id" => id}, socket)
      when deck in ["a", "b"] do
    {:noreply, follow_started_deck(socket, deck, id)}
  end

  def handle_event(
        "transition_started",
        %{"to_track_id" => to_id, "deck" => deck} = params,
        socket
      )
      when deck in ["a", "b"] do
    {:noreply, socket |> maybe_learn_fire_point(params) |> follow_started_deck(deck, to_id)}
  end

  # Checagem pré-viagem: o que quebraria o set no meio da estrada, ANTES de sair.
  def handle_event("preflight", _params, socket) do
    case socket.assigns.set do
      nil -> {:noreply, put_flash(socket, :error, "Escolha um set primeiro.")}
      set -> {:noreply, assign(socket, preflight: Sets.preflight(BoothQueue.entries(set)))}
    end
  end

  def handle_event("close_preflight", _params, socket),
    do: {:noreply, assign(socket, preflight: nil)}

  # O DJ cancelou a transição que acabou de disparar (tecla X): a faixa
  # resgatada volta a ser o ponteiro do set e a dica seguinte é re-armada — o
  # deck derrubado acabou de silenciar, então o preload o reencontra livre.
  def handle_event("transition_cancelled", %{"track_id" => id, "deck" => deck}, socket)
      when deck in ["a", "b"] do
    {:noreply, follow_started_deck(socket, deck, id)}
  end

  # O cliente armou a dica num deck concreto — cabeçalho do deck + card Próxima.
  def handle_event(
        "hint_armed",
        %{"deck" => deck, "track_id" => id},
        %{assigns: %{hint: %{delivery_id: id}}} = socket
      )
      when deck in ["a", "b"],
      do: {:noreply, socket |> assign(hint_deck: deck) |> assign_deck_by_id(deck, id)}

  def handle_event("hint_armed", _superseded, socket), do: {:noreply, socket}

  # A record that is no longer on air (the outgoing side of a passage) ending late
  # must not stop the session: the deck on air still plays under quiet mode.
  def handle_event("track_ended", %{"track_id" => id}, %{assigns: %{pointer_id: on_air}} = socket)
      when not is_nil(on_air) and on_air != id,
      do: {:noreply, socket}

  def handle_event("track_ended", %{"track_id" => id}, socket) do
    Playback.set_now_playing(%{track_id: Session.recording_id(id), set_id: nil})
    Playback.deactivate_quiet_mode()

    {:noreply,
     assign(socket, playing?: false, active_deck: nil, pointer_id: nil, hint: nil, hint_deck: nil)}
  end

  # Erro de mídia: a faixa é PULADA, nunca derruba o som (regra nunca-mais).
  def handle_event("deck_error", %{"deck" => deck, "track_id" => id} = params, socket)
      when deck in ["a", "b"] do
    if deck == socket.assigns.active_deck do
      {:noreply, failed_active_deck(socket, deck, id, error_was_playing(params, socket))}
    else
      {:noreply, failed_preload(socket, id)}
    end
  end

  # A deck report naming no real deck is noise, never a reason to crash the booth.
  def handle_event(event, _params, socket)
      when event in ["deck_started", "transition_started", "transition_cancelled", "deck_error"],
      do: {:noreply, socket}

  # The browser owns transport on reconnect. The URL owns an explicit queue choice.
  def handle_event("console_resync", params, socket) do
    socket =
      socket
      |> reconcile_resync_set(params["set_id"])
      |> assign(
        auto?: params["auto"] == true,
        loop_set?: Map.get(params, "loop", socket.assigns.loop_set?) != false,
        room_available?:
          Map.get(params, "room_available", socket.assigns.room_available?) != false
      )

    decks = params["decks"]

    case params do
      %{"playing_track_id" => id, "deck" => deck} when is_binary(id) and deck in ["a", "b"] ->
        {:noreply, restore_playing_session(socket, deck, id, params)}

      %{"paused_deck" => deck} when deck in ["a", "b"] and is_map(decks) ->
        {:noreply, restore_paused_session(socket, deck, decks, params["manual_hint"])}

      _ ->
        {:noreply, restore_loaded_decks(socket, decks)}
    end
  end

  def handle_event("midi_status", params, socket) do
    {:noreply,
     assign(socket, midi: %{connected: params["connected"] == true, name: params["name"]})}
  end

  # Edição estrutural do set ao vivo: recarrega a fila e troca a dica armada
  # ANTES da transição disparar — a raiz do bug da festa, agora coberta.
  @impl true
  def handle_info({:set_changed, set_id}, %{assigns: %{set: %{id: set_id} = set}} = socket) do
    entries = BoothQueue.entries(set)

    if entries == [] and is_nil(BoothQueue.get(set_id)) do
      {:noreply,
       socket
       |> assign(sets: Sets.list())
       |> SetChoices.refresh()
       |> push_patch(to: ~p"/discotecagem", replace: true)}
    else
      {:noreply, socket |> refresh_queue(entries) |> refresh_opening(set_id)}
    end
  end

  def handle_info({:set_changed, id}, socket), do: {:noreply, refresh_opening(socket, id)}

  # The browser also holds unacknowledged loads and deferred hints. Send the
  # marker delta by track ID so it reaches those as well as either platter.
  def handle_info({:markers_changed, id}, socket) do
    case get_track(id) do
      nil ->
        {:noreply, socket}

      track ->
        socket =
          Enum.reduce(deliveries(socket.assigns, id), socket, fn key, acc ->
            changed = Session.tag(track, key)
            acc |> push_markers(changed) |> refresh_marker_hint(changed)
          end)

        {:noreply, socket}
    end
  end

  # One recording may occupy several slots in a linked set. Match the underlying
  # recording in the browser, including loads still waiting for acknowledgement.
  def handle_info({:beat_grid_ready, id, bpm, beats}, socket) do
    {:noreply, push_event(socket, "dj_grid", %{recording_id: id, bpm: bpm, beats: beats})}
  end

  # A transcription that ends while a deck holds the track: the band, ticks and list
  # appear without a reload. Sent by track ID so pending loads and hints pick it up too.
  def handle_info({:lyrics_changed, id}, socket) do
    transcript = transcript_payload(id)

    socket =
      Enum.reduce([deck_a: :lyrics_a, deck_b: :lyrics_b], socket, fn {deck, key}, acc ->
        case acc.assigns[deck] do
          %{id: ^id} -> assign(acc, key, transcript.lyrics)
          _ -> acc
        end
      end)

    socket =
      if socket.assigns.hint, do: update(socket, :hint, &read_pair_evidence/1), else: socket

    socket =
      Enum.reduce(deliveries(socket.assigns, id), socket, fn key, acc ->
        push_event(acc, "dj_lyrics", Map.put(transcript, :track_id, key))
      end)

    {:noreply, socket}
  end

  def handle_info({event, _}, %{assigns: %{group_picker: picker}} = socket)
      when event in [:group_changed, :group_sessions_changed] and not is_nil(picker),
      do: {:noreply, browse_groups(socket)}

  def handle_info(_msg, socket), do: {:noreply, socket}

  # Saiu da página com a mesa no ar: o áudio morre junto (elementos locais),
  # então anuncia "nada tocando" para as outras telas. Se a mesa estava parada,
  # o player global pode estar tocando — não tocamos no ponteiro dele.
  @impl true
  def terminate(_reason, %{assigns: %{playing?: true}}) do
    Playback.release_now_playing()
    Playback.deactivate_quiet_mode()
  end

  def terminate(_reason, _socket), do: :ok

  # ── helpers ──────────────────────────────────────────────────────────────────

  defp error_was_playing(%{"was_playing" => value}, _socket) when is_boolean(value), do: value
  defp error_was_playing(_params, socket), do: socket.assigns.playing?

  defp failed_active_deck(socket, _deck, id, _was_playing)
       when id != socket.assigns.pointer_id,
       do: put_flash(socket, :error, "Erro ao carregar a faixa preparada.")

  defp failed_active_deck(socket, _deck, _id, false) do
    Playback.release_now_playing()
    Playback.deactivate_quiet_mode()

    socket
    |> put_flash(:error, "Erro na faixa pausada — escolha a próxima antes de tocar.")
    |> assign(playing?: false, active_deck: nil, pointer_id: nil, predecessors: nil)
    |> push_hint(nil)
  end

  defp failed_active_deck(socket, deck, id, true) do
    socket = put_flash(socket, :error, "Erro ao tocar a faixa.")

    if next = next_after_failed(socket, id) do
      # The client queues the load if the other deck is still releasing a ramp.
      push_event(socket, "dj_load", %{
        deck: other_deck(deck),
        track: track_payload(next.track),
        autoplay: true,
        set_id: socket.assigns.set.id,
        at_ms: transition_to_ms(next.transition, next.track)
      })
    else
      Playback.set_now_playing(%{track_id: Session.recording_id(id), set_id: nil})
      Playback.deactivate_quiet_mode()

      assign(socket,
        playing?: false,
        active_deck: nil,
        pointer_id: nil,
        hint: nil,
        hint_deck: nil
      )
    end
  end

  defp failed_preload(%{assigns: %{hint: %{delivery_id: id, planned_track_id: id}}} = socket, id) do
    socket
    |> put_flash(:error, "Erro ao carregar a faixa preparada.")
    |> push_hint(next_after_failed(socket, id))
  end

  defp failed_preload(%{assigns: %{hint: %{delivery_id: id} = hint}} = socket, id) do
    socket
    |> put_flash(:error, "Erro ao carregar a substituta.")
    |> restore_planned_hint(hint, get_track(hint.planned_track_id))
  end

  defp failed_preload(socket, _stale_id), do: socket

  # Restore the exact reservation, even if a previous broken track was skipped.
  # Re-read its timing because the DJ may have edited a cue during the override.
  defp restore_planned_hint(socket, hint, planned_track) do
    with %{} <- planned_track,
         %{} = source <- get_track(hint.source_track_id) do
      planned = Sets.retime_hint(%{hint | track: planned_track}, source, planned_track)
      push_effective_hint(socket, identify_hint(socket, planned))
    else
      nil -> push_hint(socket, nil)
    end
  end

  defp next_after_failed(socket, id) do
    set = socket.assigns.set
    set && BoothQueue.next(set, id, active_track(socket), loop_opts(socket))
  end

  defp restore_paused_session(socket, deck, decks, manual) do
    socket = restore_loaded_decks(socket, decks)
    track = if deck == "a", do: socket.assigns.deck_a, else: socket.assigns.deck_b

    if track do
      hint = Sets.live_hint(socket.assigns.entries, track, nil, loop_opts(socket))
      socket = assign(socket, active_deck: deck, pointer_id: playback_id(track), playing?: false)
      restore_resynced_hint(socket, hint, manual, true)
    else
      socket
    end
  end

  defp browse_groups(socket) do
    assign(socket,
      preflight: nil,
      group_picker: %{groups: SetGroups.choices(), latest: GroupSessions.latest()}
    )
  end

  defp select_set(socket, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %{} = set <- BoothQueue.get(id) do
      entries = BoothQueue.entries(set)

      socket =
        socket
        |> subscribe_once(id)
        |> assign(
          set: set,
          fx_set_profile: BoothQueue.profile(set),
          queue_undo: nil,
          entries: entries,
          predecessors: nil,
          played: MapSet.new(),
          preflight: nil,
          swapping: nil
        )
        |> refresh_health()
        |> push_event("dj_set", %{id: id})

      if track = active_track(socket) do
        Playback.update_now_playing_set(track.id, in_set_entry(socket, playback_id(track)) && id)
        predecessors = BoothQueue.handoff(set, entries, track)
        hint = Sets.live_hint(entries, track, predecessors, loop_opts(socket))
        socket |> assign(predecessors: predecessors) |> push_hint(hint)
      else
        socket
      end
    else
      _ ->
        socket |> clear_selected_set() |> put_flash(:error, "Set não encontrado.")
    end
  end

  defp release_replaced_pause(
         %{assigns: %{playing?: false, active_deck: deck, pointer_id: id}} = socket,
         deck,
         replacement
       )
       when id != replacement do
    Playback.release_now_playing()
    socket |> assign(active_deck: nil, pointer_id: nil, predecessors: nil) |> push_hint(nil)
  end

  defp release_replaced_pause(socket, _deck, _replacement), do: socket

  defp clear_selected_set(socket) do
    if socket.assigns.pointer_id,
      do: Playback.update_now_playing_set(Session.recording_id(socket.assigns.pointer_id), nil)

    socket
    |> assign(
      set: nil,
      fx_set_profile: nil,
      recover_client_set?: false,
      queue_undo: nil,
      entries: [],
      predecessors: nil,
      played: MapSet.new(),
      preflight: nil,
      swapping: nil
    )
    |> push_event("dj_set", %{id: nil})
    |> push_hint(nil)
  end

  defp loop_opts(socket), do: [loop: socket.assigns.loop_set?]

  # Re-reads the next record for the one on air: switching the loop at the last
  # record arms the opener or clears it, like any queue edit.
  defp set_loop(socket, loop),
    do: socket |> assign(loop_set?: loop) |> refresh_queue(socket.assigns.entries)

  defp queue_predecessors(%{pointer_id: nil}, _request_id), do: nil

  defp queue_predecessors(assigns, request_id) do
    predecessors =
      case Enum.split_while(assigns.entries, &(playback_id(&1.track) != assigns.pointer_id)) do
        {_, []} -> assigns.predecessors
        {before, _} -> Enum.map(Enum.reverse(before), &playback_id(&1.track))
      end

    # A former predecessor requested as Próxima now belongs ahead of us.
    # Keeping its old place in playback history would skip it on refresh.
    if request_id && predecessors, do: List.delete(predecessors, request_id), else: predecessors
  end

  defp refresh_queue(socket, entries, request_id \\ nil) do
    predecessors = queue_predecessors(socket.assigns, request_id)
    undo = socket.assigns.queue_undo
    # A duplicate PubSub acknowledgement leaves undo intact. A new order
    # invalidates the saved position, including edits made in another tab.
    socket =
      if undo && undo.order != Enum.map(entries, &playback_id(&1.track)),
        do: assign(socket, queue_undo: nil),
        else: socket

    report = socket.assigns.preflight && Sets.preflight(entries)
    swapping = refresh_swap(socket.assigns.swapping, entries)

    socket =
      socket
      |> assign(entries: entries, preflight: report, swapping: swapping)
      |> refresh_health()

    outgoing = active_track(socket)

    if outgoing && playback_id(outgoing) == socket.assigns.pointer_id do
      hint = Sets.live_hint(entries, outgoing, predecessors, loop_opts(socket))
      socket |> assign(predecessors: predecessors) |> push_hint(hint)
    else
      socket
    end
  end

  defp show_library(socket, nil), do: {:noreply, socket}

  defp show_library(socket, crate) do
    picks =
      if crate.action in ["down", "up"],
        do: Map.take(socket.assigns.lyric_pick, Enum.map(crate.tracks, & &1.id)),
        else: %{}

    {:noreply,
     socket |> assign(crate: crate, lyric_pick: picks, lyric_announce: "") |> refresh_health()}
  end

  # The chips are static markup: one query when the Fila or the library result
  # changes, never on a deck tick. The booth shows what stops or spoils a record.
  defp refresh_health(%{assigns: %{entries: entries, crate: %{tracks: lib_tracks}}} = socket) do
    health =
      (Enum.map(entries, & &1.track) ++ lib_tracks)
      |> Health.for_tracks()
      |> Map.new(fn {id, problems} ->
        {id, Enum.filter(problems, &(Health.severity(&1) in [:blocking, :preparation]))}
      end)

    assign(socket, health: health)
  end

  # A confirmation is valid only for the recording and ordinal the DJ chose.
  defp refresh_swap(nil, _entries), do: nil

  defp refresh_swap(%{track: old, position: position} = swap, entries) do
    case Enum.at(entries, position - 1) do
      %{track: track} -> if playback_id(track) == playback_id(old), do: %{swap | track: track}
      _moved_or_removed -> nil
    end
  end

  # The record on air keeps its seat, and so does one the DJ put on a deck by hand.
  # The armed Próxima can go: the edit re-arms the free deck, as removing it does.
  defp swappable?(%{pointer_id: id}, id), do: false

  defp swappable?(%{hint: hint, deck_a: deck_a, deck_b: deck_b}, id) do
    match?(%{delivery_id: ^id}, hint) or id not in [playback_id(deck_a), playback_id(deck_b)]
  end

  defp swap_refusal, do: "A faixa no ar ou carregada num deck não é trocada."

  # A sung line found by the library search: the deck is cued there, stopped.
  # The position comes from the client, so anything unreadable loads at the start.
  # Lyrics from another version of the file can point past the end: say so. With
  # no measured duration the engine clamps against the decoded file.
  defp load_position(socket, at_ms, %{duration_ms: duration}) when is_binary(at_ms) do
    case Integer.parse(at_ms) do
      {ms, ""} when is_integer(duration) and ms >= duration ->
        {0,
         put_flash(
           socket,
           :error,
           "O verso de #{format_ms(ms)} fica depois do fim da faixa (#{format_ms(duration)}). " <>
             "Carregada do início; a letra pode ser de outra versão do arquivo."
         )}

      {ms, ""} when ms >= 0 ->
        {ms, socket}

      _ ->
        {0, socket}
    end
  end

  defp load_position(socket, nil, track), do: {default_start(track), socket}
  defp load_position(socket, _at_ms, _track), do: {0, socket}

  defp default_start(track), do: MusicalOpening.info(track).start_ms

  defp opening_payload(track) do
    info = MusicalOpening.info(track)

    if MusicalOpening.youtube?(track) or info.confidence == :manual do
      Map.merge(info, %{
        summary: RecordOpening.summary(info),
        description: RecordOpening.description(info)
      })
    end
  end

  # Ids vêm do cliente: um id malformado não pode derrubar a LiveView (o
  # remount destruiria o áudio), e um id sumido vira nil, não crash.
  defp get_track(id), do: BoothQueue.track(id)

  defp reconcile_resync_set(%{assigns: %{set: nil}} = socket, nil), do: socket
  defp reconcile_resync_set(%{assigns: %{set: %{id: id}}} = socket, id), do: socket

  defp reconcile_resync_set(%{assigns: %{set: nil, recover_client_set?: true}} = socket, id)
       when is_binary(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{} = set <- BoothQueue.get(uuid) do
      socket
      |> subscribe_once(set.id)
      |> assign(
        set: set,
        fx_set_profile: BoothQueue.profile(set),
        entries: BoothQueue.entries(set)
      )
      |> refresh_health()
      |> push_patch(to: ~p"/discotecagem?set=#{set.id}", replace: true)
    else
      _ -> sync_client_queue(socket)
    end
  end

  defp reconcile_resync_set(socket, _client_id), do: sync_client_queue(socket)

  defp sync_client_queue(socket) do
    socket
    |> push_event("dj_set", %{id: socket.assigns.set && socket.assigns.set.id})
    |> clear_client_hint()
  end

  defp subscribe_once(socket, set_id), do: SetChoices.subscribe(socket, [set_id])

  # A namesake's label names its opening track, so an edit to it relabels the picker.
  defp refresh_opening(%{assigns: %{set_details: details}} = socket, id)
       when is_map_key(details, id),
       do: SetChoices.refresh(socket)

  defp refresh_opening(socket, _id), do: socket

  defp queue_place(%{"at" => "end"}), do: {:ok, :end}
  defp queue_place(%{"at" => "next"}), do: {:ok, :next}

  defp queue_place(%{"to" => to}) when is_binary(to) or is_integer(to) do
    case Integer.parse(to_string(to)) do
      {position, ""} when position > 0 -> {:ok, position}
      _other -> :invalid
    end
  end

  defp queue_place(_params), do: :invalid

  defp queue_add(assigns, track, place) do
    BoothQueue.add(
      assigns.set,
      track,
      place,
      assigns.pointer_id,
      queue_predecessors(assigns, track.id),
      :booth
    )
  end

  # Reloads now (the set_changed broadcast arrives after this reply) so the
  # announcement names the ordinal the DJ will see.
  defp announce_queue(socket, track, change) do
    entries = BoothQueue.entries(socket.assigns.set)
    title = track.tag_title || track.filename

    position =
      Enum.find_value(entries, &(playback_id(&1.track) == playback_id(track) && &1.position))

    text =
      case change do
        :removed -> "#{title} saiu da fila"
        :next -> "#{title} é a Próxima, nº #{position}"
        _added_or_moved -> "#{title} na fila, nº #{position}"
      end

    request_id = if change == :next, do: playback_id(track)
    socket |> refresh_queue(entries, request_id) |> assign(queue_announce: text)
  end

  defp in_set_entry(%{assigns: %{set: nil}}, _id), do: nil

  defp in_set_entry(%{assigns: %{entries: entries}}, id),
    do: Enum.find(entries, &(playback_id(&1.track) == id))

  # Records a track as "played this set session" — a track goes here the moment
  # it hits a deck (load or transition), marking it in the Fila and Biblioteca.
  defp mark_played(socket, id) when is_binary(id),
    do: assign(socket, played: MapSet.put(socket.assigns.played, id))

  defp mark_played(socket, _id), do: socket

  # O DJ disparou a dica com a própria mão (tecla T / botão da viagem) ou deixou
  # a janela AUTO disparar depois de adiar — os dois são decisões humanas sobre
  # O PONTO, então o par aprende. "ended" (a faixa morreu) e "palette" (disparo
  # avulso da paleta, sem par do set) não ensinam nada.
  defp maybe_learn_fire_point(%{assigns: %{set: %Session{}}} = socket, _), do: socket

  defp maybe_learn_fire_point(
         socket,
         %{
           "origin" => origin,
           "from_track_id" => from_id,
           "to_track_id" => to_id,
           "at_ms" => at,
           "set_id" => armed_set
         }
       )
       when origin in ["hint", "window"] and is_binary(from_id) and is_integer(at) do
    with {:ok, set_id} <- Ecto.UUID.cast(armed_set),
         {:ok, ms} <- Sets.learn_fire_point(set_id, to_id, from_id, at),
         %{id: ^set_id} <- socket.assigns.set do
      put_flash(socket, :info, "📌 Ponto aprendido — este par agora sai em #{format_ms(ms)}.")
    else
      _nothing_learned -> socket
    end
  end

  defp maybe_learn_fire_point(socket, _params), do: socket

  defp assign_deck(socket, "a", track),
    do: assign(socket, deck_a: track, lyrics_a: Lyrics.lines(track))

  defp assign_deck(socket, "b", track),
    do: assign(socket, deck_b: track, lyrics_b: Lyrics.lines(track))

  defp follow_started_deck(socket, deck, id) do
    {socket, hint} = adopt_started_deck(socket, deck, id)
    push_hint(socket, hint)
  end

  defp adopt_started_deck(socket, deck, id) do
    Playback.activate_quiet_mode()

    resuming? =
      not socket.assigns.playing? and socket.assigns.active_deck == deck and
        socket.assigns.pointer_id == id

    socket =
      socket
      |> assign(active_deck: deck, playing?: true)
      |> assign_deck_by_id(deck, id)
      |> mark_played(id)

    case in_set_entry(socket, id) do
      nil ->
        Playback.set_now_playing(%{track_id: Session.recording_id(id), set_id: nil})
        hint = resumed_removed_source_hint(socket, resuming?)

        {assign(socket,
           pointer_id: id,
           predecessors: if(resuming?, do: socket.assigns.predecessors)
         ), hint}

      _entry ->
        set = socket.assigns.set
        Playback.set_now_playing(%{track_id: Session.recording_id(id), set_id: set.id})

        {assign(socket, pointer_id: id, predecessors: nil),
         BoothQueue.next(set, id, nil, loop_opts(socket))}
    end
  end

  defp restore_playing_session(socket, deck, id, params) do
    {socket, hint} = adopt_started_deck(socket, deck, id)

    socket
    |> restore_loaded_decks(params["decks"])
    |> restore_resynced_hint(hint, params["manual_hint"], params["has_hint"] == true)
  end

  defp restore_loaded_decks(socket, %{"a" => a, "b" => b}) do
    a = get_track(a)
    b = get_track(b)
    socket = socket |> assign_deck("a", a) |> assign_deck("b", b) |> push_markers(a)
    if a == b, do: socket, else: push_markers(socket, b)
  end

  defp restore_loaded_decks(socket, _decks), do: socket

  # Retain the boundary already armed, including skipped preloads. A manually
  # substituted record owns its own entry; editing the planned track cannot reclaim it.
  defp refresh_marker_hint(
         %{
           assigns: %{
             pointer_id: source,
             hint:
               %{source_track_id: source, planned_track_id: target, delivery_id: target} = hint
           }
         } = socket,
         changed
       ) do
    with true <- playback_id(changed) in [source, target],
         %{} = outgoing <- current_record(source, changed),
         %{} = incoming <- current_record(target, changed) do
      push_hint(socket, Sets.retime_hint(hint, outgoing, incoming))
    else
      _removed -> socket
    end
  end

  defp refresh_marker_hint(socket, _changed), do: socket

  defp current_record(id, changed) do
    if playback_id(changed) == id, do: changed, else: get_track(id)
  end

  defp deliveries(assigns, id) do
    tracks = [
      assigns.deck_a,
      assigns.deck_b,
      assigns.hint && assigns.hint.track | Enum.map(assigns.entries, & &1.track)
    ]

    keys = for %{id: ^id} = track <- tracks, do: playback_id(track)
    Enum.uniq([id | keys])
  end

  defp push_markers(socket, nil), do: socket

  defp push_markers(socket, track),
    do:
      push_event(socket, "dj_markers", %{
        track_id: playback_id(track),
        markers: track.cue_points || [],
        opening: opening_payload(track)
      })

  defp assign_deck_by_id(socket, deck, id) do
    current = if deck == "a", do: socket.assigns.deck_a, else: socket.assigns.deck_b

    cond do
      current && playback_id(current) == id -> socket
      track = get_track(id) -> assign_deck(socket, deck, track)
      true -> socket
    end
  end

  defp active_track(%{assigns: %{active_deck: deck, pointer_id: id} = assigns})
       when deck in ["a", "b"] do
    track = if deck == "a", do: assigns.deck_a, else: assigns.deck_b
    if playback_id(track) == id, do: track, else: get_track(id)
  end

  defp active_track(_socket), do: nil

  defp other_deck("a"), do: "b"
  defp other_deck("b"), do: "a"

  defp preflight_label(issue), do: issue |> Sets.preflight_problem() |> health_label()

  defp transition_to_ms(%{"to_ms" => ms}, _track) when is_integer(ms) and ms >= 0, do: ms
  defp transition_to_ms(_transition, track), do: default_start(track)

  # No recognized words and no analysis yet both draw an empty lyric lane.
  # Only a completed pass can inform the instrumental score.
  defp transcript_payload(id) do
    case Lyrics.for_track(id) do
      nil -> %{transcribed: false, lyrics: []}
      %{lines: lines} -> %{transcribed: true, lyrics: lines}
    end
  end

  defp track_payload(track) do
    transcript = transcript_payload(track.id)
    {art_a, art_b} = cover_gradient(track.tag_artist)

    %{
      id: playback_id(track),
      recording_id: track.id,
      src: ~p"/audio/#{track.id}",
      title: track.tag_title || track.filename,
      artist: track.tag_artist,
      rel_path: track.rel_path,
      identity_key: Tuple.to_list(TrackIdentity.display_key(track)),
      bpm: Library.effective(track).bpm,
      # The beats the analyzer tracked on the record (nil until it is analysed again).
      beats: track.beat_times_ms,
      duration_ms: track.duration_ms,
      markers: track.cue_points || [],
      opening: opening_payload(track),
      lyrics: transcript.lyrics,
      transcribed: transcript.transcribed,
      # The spinning vinyl label: album art if trusted, else initials on a stable
      # gradient — matching the covers used everywhere else in the app.
      cover: cover_src(track),
      initials: initials(track.tag_artist),
      art_a: art_a,
      art_b: art_b
    }
  end

  # Empurra a dica ao console, deduplicada: rearmar a mesma dica recarregaria o
  # preload do deck ocioso à toa. `nil` limpa (fim do set / entrada removida).
  defp push_hint(socket, nil) do
    if socket.assigns.hint == nil do
      socket
    else
      clear_client_hint(socket)
    end
  end

  defp push_hint(socket, planned) do
    planned = identify_hint(socket, planned)
    hint = preserve_manual_hint(socket.assigns.hint, planned)
    push_effective_hint(socket, hint)
  end

  defp push_effective_hint(socket, hint) do
    hint = read_pair_evidence(hint)

    if same_hint?(socket.assigns.hint, hint) do
      assign(socket, hint: hint)
    else
      socket
      # hint_deck volta quando o cliente confirmar onde armou (hint_armed)
      |> assign(hint: hint, hint_deck: nil)
      |> push_event("dj_hint", %{
        track: track_payload(hint.track),
        transition: hint.transition,
        transition_label: transition_label(hint.transition && hint.transition["type"]),
        position: hint.position,
        planned_track_id: hint.planned_track_id,
        source_track_id: hint.source_track_id,
        set_id: hint.set_id
      })
    end
  end

  # Read on the server at arming time and when either record's lyrics change:
  # the card warns before the fire, at the reference length of the transition.
  defp read_pair_evidence(hint) do
    case get_track(hint.source_track_id) do
      nil ->
        Map.merge(hint, %{voice_clash: nil, transition_options: nil})

      outgoing ->
        Map.merge(hint, %{
          voice_clash: Sets.voice_clash(outgoing, hint),
          transition_options: Sets.transition_options(outgoing, hint.track)
        })
    end
  end

  defp clear_client_hint(socket),
    do: socket |> assign(hint: nil, hint_deck: nil) |> push_event("dj_hint_clear", %{})

  defp identify_hint(socket, hint) do
    Map.merge(hint, %{
      planned_track_id: playback_id(hint.track),
      delivery_id: playback_id(hint.track),
      source_track_id: socket.assigns.pointer_id,
      set_id: socket.assigns.set && socket.assigns.set.id
    })
  end

  defp preserve_manual_hint(
         %{delivery_id: actual, track: track, planned_track_id: planned} = current,
         hint
       )
       when actual != planned do
    if hint_boundary(current) == hint_boundary(hint),
      do: replace_hint_track(hint, track),
      else: hint
  end

  defp preserve_manual_hint(_current, planned), do: planned

  defp replace_hint_track(hint, track),
    do: %{
      hint
      | track: track,
        delivery_id: playback_id(track),
        transition: replacement_transition(hint.transition)
    }

  defp replacement_transition(nil), do: nil

  defp replacement_transition(transition) do
    Map.merge(transition, %{
      "to_ms" => nil,
      "alternative_type" => nil,
      "reason" => "O DJ substituiu a faixa que estava armada.",
      "timing_reason" =>
        "A saída segue o ponto armado. A substituta entra da posição escolhida no deck."
    })
  end

  defp restore_resynced_hint(socket, nil, _manual, client_has_hint?) do
    if client_has_hint?, do: clear_client_hint(socket), else: push_hint(socket, nil)
  end

  defp restore_resynced_hint(socket, hint, manual, _client_has_hint?) do
    planned = identify_hint(socket, hint)
    hint = restore_manual_hint(socket, planned, manual)
    push_effective_hint(socket, hint)
  end

  defp restore_manual_hint(
         socket,
         %{planned_track_id: planned, source_track_id: source, set_id: set} = hint,
         %{
           "planned_track_id" => planned,
           "source_track_id" => source,
           "set_id" => set,
           "deck" => deck,
           "track_id" => actual
         }
       )
       when actual != planned and deck in ["a", "b"] do
    loaded = if deck == "a", do: socket.assigns.deck_a, else: socket.assigns.deck_b

    if deck == other_deck(socket.assigns.active_deck) and playback_id(loaded) == actual,
      do: replace_hint_track(hint, loaded),
      else: hint
  end

  defp restore_manual_hint(_socket, hint, _manual), do: hint

  defp hint_boundary(hint), do: Map.take(hint, [:planned_track_id, :source_track_id, :set_id])

  defp same_hint?(
         %{delivery_id: id, transition: transition} = current,
         %{delivery_id: id, transition: transition} = new
       ),
       do: hint_boundary(current) == hint_boundary(new)

  defp same_hint?(_current, _new), do: false

  defp resumed_removed_source_hint(%{assigns: %{set: %{}}} = socket, true) do
    if track = active_track(socket),
      do:
        Sets.live_hint(
          BoothQueue.entries(socket.assigns.set),
          track,
          socket.assigns.predecessors,
          loop_opts(socket)
        )
  end

  defp resumed_removed_source_hint(_socket, _resuming), do: nil

  # The manual-fire palette: {engine key, button label, one-line description, accent}.
  defp transition_buttons(:classicas) do
    [
      {"cut", "Corte", "troca seca", "#e6e9f2"},
      {"fade", "Fade", "desce um, sobe o outro", "#8b7bf0"},
      {"crossfade", "Xfade", "deslize longo com sync", "#2d9cff"},
      {"echo", "Eco", "cauda de delay no tempo", "#ffb020"},
      {"filter", "Filtro", "varredura tira o corpo", "#5ad1a0"},
      {"lowpass", "Afunda", "some embaixo d'água", "#6c5ce7"},
      {"bass_swap", "Grave", "graves trocam de mão", "#ff5d6c"},
      {"brake", "Freio", "o prato para, o outro entra", "#e08e00"}
    ]
  end

  # Short chip labels — the full name + behavior live in the tooltip.
  defp transition_buttons(:scratch) do
    [
      {"scratch_cut", "Rasgo", "Rasgo — baby scratch no tempo e dropa", "#ff8c42"},
      {"spinback", "Rebob", "Rebobina — rebobina e cai no drop", "#e84dc4"},
      {"chirp", "Chirp", "Chirp — picota nas viradas, eco ressoa", "#ff6b9d"},
      {"transform", "Transf", "Transforma — picota o rastejo em 1/8 com eco", "#48dbfb"},
      {"scribble", "Risca", "Riscada — rabisco cresce até o drop", "#feca57"}
    ]
  end

  attr :label, :string, required: true
  attr :icon, :string, required: true
  slot :inner_block

  defp tool_summary(assigns) do
    ~H"""
    <summary class="dj-tool-trigger booth-feedback">
      <.icon name={@icon} class="size-4" />
      <span class="dj-tool-label">{@label}</span>
      {render_slot(@inner_block)}
      <.icon name="hero-chevron-down" class="dj-tool-chevron size-3" />
    </summary>
    """
  end

  attr :key, :string, required: true
  attr :label, :string, required: true
  attr :desc, :string, required: true
  attr :color, :string, required: true

  defp fire_chip(assigns) do
    ~H"""
    <button
      type="button"
      data-dj-fire={@key}
      title={@desc}
      disabled
      class="dj-fire-key booth-feedback"
      style={"--tc:#{@color}"}
    >
      {@label}
    </button>
    """
  end

  defp rehearsal_panel(assigns) do
    assigns =
      assign(assigns, :kinds, [
        {"cut", "Corte na entrada", "Corte"},
        {"blend", "Mistura", "Mistura"},
        {"bass_swap", "Troca de graves", "Troca de graves"}
      ])

    ~H"""
    <div id="dj-rehearsal" phx-update="ignore">
      <span id="dj-passage-arrival" role="status" class="sr-only"></span>
      <button
        type="button"
        aria-haspopup="dialog"
        aria-controls="dj-rehearse-dialog"
        class="booth-feedback booth-press flex min-h-9 w-full items-center justify-center gap-1.5 rounded-md border border-white/10 px-3 text-body font-semibold text-ink-secondary hover:border-primary/50 hover:text-ink"
      >
        <.icon name="hero-musical-note" class="size-4" /> Ensaiar a próxima
      </button>
      <div data-reservation hidden class="mt-2">
        <p
          id="dj-passage-clock"
          role="timer"
          aria-live="off"
          aria-label="Tempo até o ponto ensaiado em minutos e segundos"
          hidden
          class="mb-2 flex flex-wrap items-baseline justify-between gap-x-2 border-t border-white/10 pt-2"
        >
          <span class="text-body-sm font-medium text-ink-secondary"></span>
          <strong class="font-mono text-title leading-none font-semibold text-ink tabular-nums"></strong>
        </p>
        <p data-passage-state role="status" tabindex="-1" class="text-body text-ink"></p>
        <div class="mt-2 flex flex-wrap gap-2">
          <button
            type="button"
            data-confirm
            disabled
            class="min-h-9 rounded-md bg-primary-deep px-3 text-body font-semibold text-white disabled:opacity-40"
          >Confirmar para a pista</button>
          <button
            type="button"
            data-disarm
            class="min-h-9 rounded-md border border-white/10 px-3 text-body text-ink-secondary"
          >Desarmar</button>
        </div>
      </div>
      <BeatgridWeb.PassageScore.result
        id="dj-room-score"
        title="Último ensaio levado à pista"
        compare
      />
      <.rehearsal_dialog>
        <fieldset class="my-3 grid gap-x-4 text-body sm:grid-cols-3">
          <legend class="sr-only">Transição do ensaio</legend>
          <label
            :for={{kind, name, _short} <- @kinds}
            class="flex min-h-9 cursor-pointer items-center gap-2 border-b border-white/10 py-1 has-disabled:cursor-default has-disabled:text-ink-muted sm:grid sm:grid-cols-[auto_1fr] sm:gap-x-2 sm:gap-y-0"
          >
            <input
              type="radio"
              name="dj-rehearse-kind"
              value={kind}
              checked={kind == "cut"}
              disabled={kind == "bass_swap"}
              aria-describedby={kind == "bass_swap" && "dj-bass-availability"}
            />
            <span data-blend-name={kind == "blend" && "true"}>{name}</span>
            <span
              data-score-for={kind}
              hidden
              class="ml-auto shrink-0 font-mono text-body-sm tabular-nums text-ink-secondary sm:col-start-2 sm:ml-0"
            ></span>
          </label>
        </fieldset>
        <p id="dj-bass-availability" data-bass-limit hidden class="mb-2 text-body-sm text-ink-muted">
          O trecho é curto para a troca de graves.
        </p>
        <div class="relative overflow-hidden rounded-md border border-white/10 bg-base">
          <div class="flex flex-wrap items-baseline gap-x-2 px-2 pt-1">
            <span class="text-caption font-semibold uppercase tracking-wider text-amber">Sai</span>
            <span data-out class="min-w-0 text-body font-medium text-ink [overflow-wrap:anywhere]"></span>
          </div>
          <canvas
            data-wave="out"
            aria-label="Onda e volume da faixa que sai"
            role="img"
            class="block h-14 w-full"
          ></canvas>
          <div class="flex flex-wrap items-baseline gap-x-2 border-t border-white/8 px-2 pt-1">
            <span class="text-caption font-semibold uppercase tracking-wider text-green">Entra</span>
            <span data-in class="min-w-0 text-body font-medium text-ink [overflow-wrap:anywhere]"></span>
          </div>
          <canvas
            data-wave="in"
            aria-label="Onda e volume da faixa que entra"
            role="img"
            class="block h-14 w-full"
          ></canvas>
          <div class="flex items-center gap-3 border-t border-white/8 px-2 pt-1 text-body-sm text-ink-muted">
            <span>Volume dos decks</span>
            <span class="inline-flex items-center gap-1">
              <span aria-hidden="true" class="w-3 border-t-2 border-amber"></span> Saída
            </span>
            <span class="inline-flex items-center gap-1">
              <span aria-hidden="true" class="w-3 border-t-2 border-dashed border-green"></span>
              Entrada
            </span>
          </div>
          <canvas
            data-gains
            role="img"
            aria-label="Volume dos decks"
            aria-describedby="dj-rehearsal-timing"
            class="block h-8 w-full"
          ></canvas>
          <div data-bass-plot hidden class="border-t border-white/8">
            <div class="px-2 pt-1 text-body-sm text-ink-muted">Graves · 200 Hz</div>
            <canvas
              data-bass
              role="img"
              aria-label="Troca de graves entre os decks"
              aria-describedby="dj-rehearsal-timing"
              class="block h-8 w-full"
            ></canvas>
          </div>
          <span data-cursor hidden class="pointer-events-none absolute inset-y-0 w-px bg-primary"></span>
        </div>
        <p id="dj-rehearsal-timing" data-timing class="mt-1 font-mono text-body-sm text-ink-muted">
        </p>
        <BeatgridWeb.PassageScore.result id="dj-rehearsal-score" identify />
        <div class="mt-4 flex flex-wrap items-center gap-3">
          <button
            type="button"
            data-listen
            aria-describedby="dj-rehearse-status"
            disabled
            class="min-h-9 rounded-md border border-primary/40 bg-primary/15 px-3 text-body font-semibold text-ink hover:border-primary disabled:opacity-40"
          >Ouvir no fone</button>
          <button
            type="button"
            data-replay-final
            hidden
            disabled
            aria-describedby="dj-rehearse-status"
            class="min-h-9 rounded-md border border-white/10 px-3 text-body font-semibold text-ink-secondary hover:border-primary/50 hover:text-ink disabled:opacity-40"
          >Ouvir do início no fone</button>
          <label class="flex items-center gap-2 text-body">
            Fone
            <select data-pan class="h-9 rounded-md border border-white/10 bg-input px-2 text-body">
              <option value="0">Estéreo</option>
              <option value="-1">Só esquerda</option>
              <option value="1">Só direita</option>
            </select>
          </label>
        </div>
        <div class="mt-2 flex flex-wrap items-center gap-x-2 gap-y-1">
          <label for="dj-compare-with" class="text-body text-ink-secondary">Comparar com</label>
          <select
            id="dj-compare-with"
            data-compare-with
            class="h-9 rounded-md border border-white/10 bg-input px-2 text-body"
          >
            <option
              :for={{kind, name, short} <- @kinds}
              value={kind}
              data-short={short}
              selected={kind == "blend"}
              disabled={kind != "blend"}
              hidden={kind != "blend"}
            >
              {name}
            </option>
          </select>
          <button
            type="button"
            data-listen-both
            aria-describedby="dj-rehearse-status"
            aria-controls="dj-heard-differences"
            disabled
            class="min-h-9 rounded-md border border-white/10 px-3 text-body font-semibold text-ink-secondary hover:border-primary/50 hover:text-ink disabled:opacity-40"
          >Ouvir as duas</button>
        </div>
        <table id="dj-heard-differences" hidden class="mt-3 w-full table-fixed text-left text-body">
          <caption class="pb-1 text-left font-semibold text-ink">Diferenças no fone</caption>
          <thead>
            <tr class="text-ink-secondary">
              <th scope="col" class="w-1/4 py-1 pr-2 font-normal">Leitura</th>
              <th :for={_ <- 1..2} scope="col" class="py-1 pr-2 font-semibold"></th>
            </tr>
          </thead>
          <tbody></tbody>
          <template>
            <tr class="border-t border-white/10 align-top">
              <th scope="row" class="py-1.5 pr-2 font-normal text-ink-secondary"></th>
              <td :for={_ <- 1..2} class="py-1.5 pr-2">
                <span data-value class="tabular-nums"></span>
                <span
                  data-state
                  class="block text-body-sm text-ink-muted data-[state=watch]:text-amber data-[state=poor]:text-coral-soft"
                ></span>
              </td>
            </tr>
          </template>
        </table>
        <section data-cue-assist hidden aria-label="Encaixe da entrada no fone" class="mt-3">
          <div class="flex flex-wrap items-center gap-x-3">
            <span class="text-body font-semibold text-ink">Encaixe da entrada</span>
            <button
              type="button"
              data-cue-check
              class="min-h-9 text-body font-semibold text-primary-soft hover:underline disabled:text-ink-muted aria-disabled:text-ink-muted"
            >Verificar encaixe</button>
            <button
              type="button"
              data-cue-try
              hidden
              class="min-h-9 text-body font-semibold text-primary-soft hover:underline disabled:text-ink-muted"
            >Experimentar ajuste</button>
            <button
              type="button"
              data-cue-restore
              hidden
              class="min-h-9 text-body font-semibold text-primary-soft hover:underline"
            >Restaurar CUE</button>
          </div>
          <p data-cue-note aria-live="polite" tabindex="-1" class="text-body text-ink-muted"></p>
        </section>
        <details class="mt-3 border-y border-white/10 py-2">
          <summary class="booth-feedback cursor-pointer text-body font-semibold text-ink">
            Ajustar no fone
          </summary>
          <p class="mt-2 text-body text-ink-muted">
            Edite a cópia no fone. Ao confirmar, os dois decks usam os ajustes salvos no ponto da passagem.
          </p>
          <p data-sync-hint hidden class="mt-2 text-body text-ink-secondary">
            O SYNC precisa do BPM dos dois decks. Use o pitch para acertar o andamento de ouvido.
          </p>
          <div class="booth-panel mt-3 grid gap-4 sm:grid-cols-2">
            <fieldset
              :for={{side, label} <- [{"out", "Saída"}, {"into", "Entrada"}]}
              data-side={side}
              disabled
              class="disabled:[&_button]:opacity-40 disabled:[&_input]:opacity-40"
            >
              <legend class="text-body font-semibold text-ink">
                {label} · <span data-mix-deck></span>
              </legend>
              <div class="my-2 flex items-center justify-between gap-2">
                <span data-tempo class="font-mono text-body text-ink-secondary"></span>
                <button
                  type="button"
                  data-sync
                  title="Igualar o BPM ao outro deck no fone e manter o CUE."
                  class="min-h-9 rounded-md border border-white/10 px-2 text-body disabled:opacity-40"
                >SYNC</button>
              </div>
              <button
                type="button"
                data-pulse-sync
                hidden
                disabled
                class="mb-2 min-h-9 rounded-md border border-white/10 px-2 py-1 text-left text-body text-ink"
              >
                Ouvir outra contagem
              </button>
              <label
                :for={
                  {key, name, low, high} <- [
                    {"rate", "Pitch", -20, 20},
                    {"filter", "Filtro", -100, 100},
                    {"tone", "Tom (EQ)", -100, 100},
                    {"level", "Volume", 0, 100}
                  ]
                }
                for={"rehearsal-#{side}-#{key}"}
                class="grid grid-cols-[1fr_auto] items-center gap-x-2 py-1 text-body"
              >
                <span>{name}</span><output data-readout={key} class="font-mono text-ink-secondary"></output>
                <input
                  type="range"
                  id={"rehearsal-#{side}-#{key}"}
                  data-mix={key}
                  min={low}
                  max={high}
                  step={if key == "rate", do: "0.1", else: "1"}
                  class="col-span-2 w-full accent-primary"
                />
              </label>
              <label class="mt-2 flex items-center gap-2 text-body">
                <input type="checkbox" data-mix="vinyl" /> Vinil (muda a afinação)
              </label>
              <div
                :if={side == "into"}
                data-cue-manual
                role="group"
                aria-label="Ataque da entrada no fone"
                aria-describedby="dj-cue-offset"
                class="mt-3"
              >
                <div class="flex flex-wrap items-baseline justify-between gap-x-2">
                  <span class="text-body font-semibold text-ink">Ataque da entrada</span>
                  <span
                    id="dj-cue-offset"
                    data-cue-offset
                    class="font-mono text-body-sm tabular-nums text-ink-secondary"
                  ></span>
                </div>
                <div class="mt-1 flex flex-wrap gap-2">
                  <button
                    :for={
                      {step, label} <- [{"earlier", "25 ms mais cedo"}, {"later", "25 ms mais tarde"}]
                    }
                    type="button"
                    data-cue-step={step}
                    disabled
                    class="min-h-9 rounded-md border border-white/10 px-2 text-body text-ink-secondary hover:border-primary/50 disabled:opacity-40 aria-disabled:opacity-40"
                  >{label}</button>
                </div>
              </div>
            </fieldset>
          </div>
          <button
            type="button"
            data-copy-mix
            disabled
            class="mt-3 min-h-9 rounded-md border border-white/10 px-3 text-body disabled:opacity-40"
          >
            Copiar ajustes atuais da cabine
          </button>
        </details>
        <div class="mt-4 flex flex-wrap items-center gap-x-3 gap-y-1">
          <button
            id="dj-rehearsal-arm"
            type="button"
            data-arm
            aria-describedby="dj-rehearse-status"
            disabled
            class="min-h-9 rounded-md border border-primary/40 px-3 text-body font-semibold text-ink hover:border-primary disabled:opacity-40"
          >Armar esta passagem</button>
          <button
            type="button"
            data-select-compared
            hidden
            aria-controls="dj-rehearsal-arm"
            class="min-h-11 text-body font-semibold text-primary-soft hover:underline"
          ></button>
        </div>
      </.rehearsal_dialog>
    </div>
    """
  end

  slot :inner_block, required: true

  defp rehearsal_dialog(assigns) do
    ~H"""
    <dialog
      id="dj-rehearse-dialog"
      aria-labelledby="dj-rehearse-title"
      class="booth-sheet fixed inset-0 m-auto hidden max-h-[90dvh] w-[min(94vw,40rem)] flex-col overflow-hidden rounded-xl border border-white/10 bg-surface text-ink shadow-[var(--shadow-elevated)] open:flex backdrop:bg-black/70"
    >
      <header class="flex shrink-0 items-center justify-between gap-3 border-b border-white/8 px-4 py-1 sm:px-5">
        <div class="min-w-0 py-2">
          <h2 id="dj-rehearse-title" class="text-heading font-semibold">Ensaiar a próxima</h2>
          <p
            id="dj-rehearse-status"
            role="status"
            class="mt-1 text-body text-ink-secondary empty:hidden"
          >
          </p>
        </div>
        <button
          type="button"
          data-close
          aria-label="Fechar ensaio"
          class="booth-feedback booth-press grid size-11 shrink-0 place-items-center rounded-md text-ink-secondary hover:bg-input hover:text-ink"
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </header>
      <div class="min-h-0 overflow-y-auto overscroll-contain px-4 pt-3 pb-5 sm:px-5">
        <p class="text-body text-ink-muted">Compare a mesma entrada com as faixas dos decks.</p>
        {render_slot(@inner_block)}
      </div>
    </dialog>
    """
  end

  # An explicit hardware or screen selection takes precedence over the default.
  defp active_block(%{set: %Session{}, entries: entries, pointer_id: pointer}) do
    Enum.find_value(entries, fn e -> if playback_id(e.track) == pointer, do: e.block end)
  end

  defp active_block(_), do: nil

  defp browse_target(%{rail_tab: nil, entries: []}), do: "biblioteca"
  defp browse_target(%{rail_tab: nil}), do: "fila"
  defp browse_target(%{rail_tab: selected}), do: selected

  defp recording_identity(assigns) do
    deck_tracks =
      Enum.reject([assigns.deck_a, assigns.deck_b, assigns.hint && assigns.hint.track], &is_nil/1)

    tracks = Enum.map(assigns.entries, & &1.track) ++ assigns.crate.tracks ++ deck_tracks
    TrackIdentity.ambiguous_ids(tracks)
  end

  defp empty_hint_label(%{set: nil}), do: "Sem próxima armada"
  defp empty_hint_label(%{set: %Session{}, entries: []}), do: "Fila vazia"
  defp empty_hint_label(%{entries: []}), do: "Set sem faixas"

  defp empty_hint_label(%{playing?: true, pointer_id: pointer, entries: entries, set: set}) do
    source = if match?(%Session{}, set), do: "grupo", else: "set"

    cond do
      playback_id(List.last(entries).track) == pointer -> "Última faixa do #{source}"
      Enum.any?(entries, &(playback_id(&1.track) == pointer)) -> "Sem próxima armada"
      true -> "Faixa fora do #{source} — sem próxima armada"
    end
  end

  defp empty_hint_label(_), do: "Sem próxima armada"

  defp hint_position(%{hint: nil}), do: nil

  defp hint_position(%{hint: %{track: track}, entries: entries}),
    do: Enum.find_value(entries, &(playback_id(&1.track) == playback_id(track) && &1.position))

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        active_block: active_block(assigns),
        group_session: match?(%Session{}, assigns.set),
        start_label:
          if(match?(%Session{}, assigns.set),
            do: "Tocar grupo do início",
            else: "Tocar set do início"
          ),
        browse_target: browse_target(assigns),
        ambiguous_ids: recording_identity(assigns),
        deck_ids: [
          {"a", playback_id(assigns.deck_a)},
          {"b", playback_id(assigns.deck_b)}
        ],
        hint_position: hint_position(assigns),
        empty_hint_label: empty_hint_label(assigns),
        swap: assigns.swapping
      )

    ~H"""
    <.app_shell flash={@flash} active={:discotecagem} socket={@socket} viewport>
      <div
        id="dj-booth"
        class="dj-booth"
        data-source-focus="false"
        phx-mounted={JS.ignore_attributes("data-source-focus")}
      >
        <div class="dj-session">
          <header
            id="dj-preparation"
            class="dj-session-header"
          >
            <h1 class="text-title font-semibold tracking-tight">Discotecagem</h1>
            <div class="dj-view-switch" role="group" aria-label="Vista da discotecagem">
              <button
                id="dj-mix-focus"
                type="button"
                aria-pressed="true"
                aria-controls="dj-console"
                phx-mounted={JS.ignore_attributes("aria-pressed")}
                title="Mesa de mixagem"
              >
                <.icon name="hero-adjustments-horizontal" class="size-3.5" /> Mesa
              </button>
              <button
                id="dj-source-focus"
                type="button"
                aria-pressed="false"
                aria-controls="dj-console"
                aria-keyshortcuts="/"
                phx-mounted={JS.ignore_attributes("aria-pressed")}
                title="Escolher faixas da fila e da biblioteca (/)"
              >
                <.icon name="hero-queue-list" class="size-3.5" /> Faixas
              </button>
            </div>
            <div
              role="group"
              aria-label="Escolher set ou grupo"
              class="dj-session-source flex min-w-0 items-center gap-1.5"
            >
              <form
                id="dj-set-picker"
                phx-change="select_set"
                data-active={to_string(!@group_session)}
                class="dj-source-choice"
              >
                <label
                  :if={!@group_session}
                  for="dj-original-set"
                  class="pl-2 text-body font-semibold"
                >Sets</label>
                <select
                  id="dj-original-set"
                  name="set_id"
                  aria-label="Escolher set"
                  title={if @set && !@group_session, do: @set.name, else: "Escolher set"}
                  class="h-full w-full min-w-0 truncate bg-transparent px-1.5 text-body text-ink"
                >
                  <option :if={@group_session} value="sets" disabled selected>Sets</option>
                  <option value="">{if @group_session, do: "Sem set", else: "Escolher set…"}</option>
                  <option :for={s <- @sets} value={s.id} selected={@set && @set.id == s.id}>
                    {SetChoices.label(s, @set_details)}{if broken = @set_health[s.id],
                      do: " · #{broken} fora da biblioteca"}
                  </option>
                </select>
              </form>
              <button
                id="dj-groups"
                type="button"
                class="dj-source-choice gap-1.5 px-2 text-body"
                data-active={to_string(@group_session)}
                aria-expanded={to_string(!is_nil(@group_picker))}
                aria-controls={@group_picker && "dj-group-picker"}
                title={if @group_session, do: "Grupo · " <> @set.name, else: "Escolher grupo"}
                phx-click="browse_groups"
              >
                <strong class="font-semibold">Grupos</strong>
                <span :if={@group_session} class="min-w-0 flex-1 truncate text-left text-ink">
                  {@set.name}
                </span>
                <span
                  :if={@active_block}
                  class="max-w-[45%] shrink-0 truncate text-body-sm"
                  title={@active_block["name"]}
                >
                  <span class="font-mono">{pad_block(@active_block["number"])}</span>
                  · {@active_block["name"]}
                </span>
                <.icon name="hero-chevron-down" class="size-3 shrink-0" />
              </button>
              <section
                :if={@group_picker}
                id="dj-group-picker"
                aria-label="Grupos de sets"
                class="absolute inset-x-0 top-full z-10 mx-auto max-h-[60dvh] max-w-xl overflow-auto rounded-lg border border-white/15 bg-surface px-4 text-body"
                phx-mounted={JS.focus(to: "#close-groups")}
                phx-window-keydown={JS.push("close_groups") |> JS.focus(to: "#dj-groups")}
                phx-key="Escape"
                phx-click-away="close_groups"
              >
                <header class="sticky top-0 flex flex-wrap items-center gap-2 bg-surface py-2">
                  <h2 class="mr-auto text-heading font-semibold">Grupos de sets</h2>
                  <.link
                    href={~p"/grupos"}
                    target="_blank"
                    rel="noopener"
                    class="font-semibold text-primary-soft hover:underline"
                  >Montar grupo ↗</.link>
                  <button
                    id="close-groups"
                    type="button"
                    class="group-action"
                    phx-click={JS.push("close_groups") |> JS.focus(to: "#dj-groups")}
                  >Fechar</button>
                </header>
                <p class="pb-3 text-ink-secondary">
                  Nova fila usa a montagem atual. Retomar abre a última fila salva.
                  <span :if={@playing?} class="block text-primary-soft">A música atual continua. A próxima vem da fila escolhida.</span>
                </p>
                <BeatgridWeb.GroupPicker.rows
                  groups={@group_picker.groups}
                  latest={@group_picker.latest}
                  source={if !@group_session, do: @set}
                  current={if @group_session, do: @set}
                  booth
                />
              </section>
              <button
                :if={@set}
                type="button"
                id="dj-preflight-toggle"
                phx-click={if @preflight, do: "close_preflight", else: "preflight"}
                aria-expanded={to_string(!is_nil(@preflight))}
                aria-controls={@preflight && "dj-preflight"}
                title="Conferir arquivos, marcadores e BPM da fila"
                class="booth-feedback booth-press inline-flex h-9 shrink-0 items-center gap-1.5 rounded-lg px-2 text-body-sm font-medium text-ink-secondary hover:bg-white/5 hover:text-ink aria-expanded:bg-primary/10 aria-expanded:text-primary"
              >
                <.icon name="hero-clipboard-document-check" class="dj-preflight-icon size-4" />
                Conferir
              </button>
            </div>
            <div
              role="group"
              aria-label="Transporte"
              class="dj-session-transport flex flex-wrap items-center gap-1.5"
            >
              <button
                :if={@set}
                type="button"
                phx-click="play_set"
                aria-label={@start_label}
                title={@start_label}
                disabled={@entries == [] or !@room_available?}
                aria-describedby={!@room_available? && "dj-out-recovery"}
                class="booth-press booth-feedback inline-flex h-9 items-center gap-1.5 rounded-md border border-white/10 bg-input px-3 text-body font-semibold text-ink hover:border-primary/50 hover:text-primary-soft disabled:cursor-not-allowed disabled:opacity-40"
              >
                <.icon name="hero-play-solid" class="size-3.5" />
                <span class="dj-play-full-label">{@start_label}</span>
                <span class="dj-play-short-label hidden">Do início</span>
              </button>
              <%!-- Os efeitos automáticos dos dois decks: liga/desliga, e a bandeja de ajustes
                   (fx_booth.js pinta o estado; fx_sheet.js monta a bandeja). --%>
              <div
                id="dj-fxauto-group"
                role="group"
                aria-label="Efeitos automáticos dos dois decks"
                phx-update="ignore"
                class="booth-fxauto"
              >
                <button
                  id="dj-fxauto"
                  type="button"
                  aria-pressed="false"
                  title="Liga e desliga o Auto de efeitos nos dois decks."
                  class="booth-feedback booth-fxauto-toggle"
                >
                  <span class="booth-fxauto-dot" aria-hidden="true"></span> FX Auto
                </button>
                <button
                  id="dj-fxsheet-toggle"
                  type="button"
                  aria-expanded="false"
                  aria-controls="dj-fxsheet"
                  title="Ajustes dos efeitos automáticos"
                  class="booth-press booth-fxauto-open"
                >
                  <span class="fx-profile-indicator">
                    <strong>Perfis e efeitos</strong>
                    <span data-profile-label>Minha mesa</span>
                    <span data-fxauto-level>Média</span>
                    <span data-profile-next hidden></span>
                  </span>
                  <.icon name="hero-chevron-up" class="size-3" />
                </button>
              </div>
              <button
                type="button"
                phx-click="toggle_auto"
                aria-pressed={to_string(@auto?)}
                title="Com AUTO ligado, o console dispara as transições na janela marcada."
                class={[
                  "inline-flex h-9 items-center gap-1.5 rounded-lg border px-2.5 text-body-sm font-semibold",
                  @auto? && "border-amber/30 bg-amber/10 text-amber",
                  !@auto? && "border-white/10 text-ink-muted hover:text-ink"
                ]}
              >
                <span class={["size-1.5 rounded-full", (@auto? && "bg-amber") || "bg-ink-faint"]}></span>
                Auto
              </button>
              <button
                id="dj-set-loop"
                type="button"
                phx-click="toggle_loop"
                aria-pressed={to_string(@loop_set?)}
                title="Quando a última faixa termina, a fila recomeça pela primeira."
                class="booth-press inline-flex h-9 items-center gap-1.5 rounded-lg px-2 text-body-sm font-medium text-ink-muted hover:bg-white/5 hover:text-ink"
              >
                <span class={[
                  "size-1.5 rounded-full",
                  (@loop_set? && "bg-amber") || "bg-ink-faint"
                ]}></span>
                <.icon name="hero-arrow-path" class="size-3.5" /> {if @group_session,
                  do: "Repetir grupo",
                  else: "Repetir set"}
              </button>
              <button
                type="button"
                phx-click="stop_all"
                disabled={not @playing? and is_nil(@deck_a) and is_nil(@deck_b)}
                aria-label="Parar os dois decks"
                class="inline-flex h-9 items-center gap-1.5 rounded-lg border border-coral/30 px-2.5 text-body-sm font-semibold text-coral hover:bg-coral/10 disabled:cursor-not-allowed disabled:opacity-40"
              >
                <.icon name="hero-stop-solid" class="size-3.5" /> Parar
              </button>
              <button
                id="dj-trip-toggle"
                type="button"
                aria-haspopup="dialog"
                aria-controls="dj-trip"
                title="Modo viagem em tela cheia"
                class="booth-feedback booth-press inline-flex h-9 items-center gap-1.5 rounded-lg px-2 text-body-sm font-medium text-ink-muted hover:bg-white/5 hover:text-ink"
              >
                <.icon name="hero-arrows-pointing-out" class="size-4" /> Viagem
              </button>
              <button
                id="dj-workspace-expand"
                type="button"
                aria-expanded="false"
                aria-controls="dj-workspace-dock"
                title="Abrir fila e biblioteca"
                phx-mounted={JS.ignore_attributes("aria-expanded")}
                phx-click={
                  JS.toggle_attribute({"aria-expanded", "true", "false"})
                  |> JS.focus_first(to: "#dj-workspace-dock")
                }
                class="booth-feedback booth-press hidden h-9 shrink-0 items-center justify-center gap-1 rounded-lg border border-white/10 bg-input px-2 text-body-sm font-semibold text-ink-secondary hover:text-ink aria-expanded:border-primary/40 aria-expanded:bg-primary/10 aria-expanded:text-primary"
              >
                <span class="dj-workspace-open-label flex items-center gap-1">
                  <.icon name="hero-queue-list" class="size-4" /> Painéis
                </span>
                <span class="dj-workspace-close-label hidden items-center gap-1">
                  <.icon name="hero-x-mark" class="size-4" /> Fechar
                </span>
              </button>
            </div>
          </header>

          <section
            :if={@preflight}
            id="dj-preflight"
            aria-label={if @group_session, do: "Conferência do grupo", else: "Conferência do set"}
            phx-mounted={JS.focus_first()}
            class={[
              "mt-3 rounded-xl border p-3 desk:absolute desk:inset-x-0 desk:top-full desk:z-20 desk:mt-1 desk:max-h-[40dvh] desk:overflow-y-auto desk:bg-surface desk:shadow-[var(--shadow-elevated)]",
              @preflight.total == 0 && "border-white/8 bg-surface",
              @preflight.total > 0 && @preflight.issues == [] && "border-green/30 bg-green/5",
              @preflight.issues != [] && "border-amber/30 bg-amber/5"
            ]}
          >
            <div class="flex items-center justify-between gap-2">
              <p class="text-body-sm font-semibold">
                {cond do
                  @preflight.total == 0 ->
                    if @group_session, do: "A fila está vazia.", else: "O set está vazio."

                  @preflight.issues == [] ->
                    "#{@preflight.total} faixas conferidas. Tudo pronto."

                  true ->
                    "#{length(@preflight.issues)} de #{@preflight.total} faixas com pendência"
                end}
              </p>
              <button
                type="button"
                phx-click={JS.push("close_preflight") |> JS.focus(to: "#dj-preflight-toggle")}
                phx-keydown={JS.push("close_preflight") |> JS.focus(to: "#dj-preflight-toggle")}
                phx-key="Escape"
                aria-label="Fechar checagem"
                class="booth-feedback booth-press grid size-8 shrink-0 place-items-center rounded-md text-ink-faint hover:bg-white/5 hover:text-ink"
              >
                <.icon name="hero-x-mark" class="size-4" />
              </button>
            </div>
            <ul :if={@preflight.issues != []} class="mt-1.5 space-y-0.5">
              <li :for={issue <- @preflight.issues} class="text-caption text-ink-secondary">
                <span class="font-mono text-ink-faint">#{issue.position}</span>
                <span class="font-medium">{issue.title}</span>
                — {Enum.map_join(issue.problems, " · ", &preflight_label/1)}
                <.version_path
                  :if={entry = Enum.at(@entries, issue.position - 1)}
                  track={entry.track}
                />
              </li>
            </ul>
          </section>
        </div>

        <div
          id="dj-console"
          data-set-id={@set && @set.id}
          data-fx-set-id={(@set && @set.id) || ""}
          data-fx-set-profile={@fx_set_profile || ""}
          phx-hook=".DjConsole"
          data-auto={to_string(@auto?)}
          data-rail-tab={@browse_target}
          class="dj-stage-layout"
        >
          <%!-- Profile handovers follow the playing deck.
               fx_sheet.js monta os pedais, os controles e o catálogo a partir de fx_catalog.js. --%>
          <section
            id="dj-fxsheet"
            aria-labelledby="dj-fxsheet-title"
            phx-update="ignore"
            hidden
            class="booth-fxsheet"
          >
            <header class="booth-fxsheet-head">
              <button
                type="button"
                role="switch"
                aria-checked="false"
                data-sheet-on
                aria-label="Auto ligado nos dois decks"
                class="booth-fxswitch"
              ></button>
              <h2 id="dj-fxsheet-title" class="booth-fxsheet-title">Efeitos automáticos</h2>
              <div class="booth-fxviews" role="tablist" aria-label="Vista da bandeja">
                <button
                  type="button"
                  role="tab"
                  class="booth-press"
                  id="dj-fxsheet-tab-perfis"
                  data-sheet-tab="perfis"
                  aria-selected="true"
                  aria-controls="dj-fxsheet-perfis"
                >
                  <.icon name="hero-squares-2x2" class="size-3.5" /> Perfis
                </button>
                <button
                  type="button"
                  role="tab"
                  class="booth-press"
                  id="dj-fxsheet-tab-efeitos"
                  data-sheet-tab="efeitos"
                  aria-selected="false"
                  aria-controls="dj-fxsheet-efeitos"
                >
                  <.icon name="hero-adjustments-vertical" class="size-3.5" /> Efeitos
                </button>
                <button
                  type="button"
                  role="tab"
                  class="booth-press"
                  id="dj-fxsheet-tab-catalogo"
                  data-sheet-tab="catalogo"
                  aria-selected="false"
                  aria-controls="dj-fxsheet-catalogo"
                >
                  <.icon name="hero-book-open" class="size-3.5" /> Catálogo
                </button>
              </div>
              <span class="booth-fxsheet-note">
                Densidade
                <strong data-profile-active class="block text-body-sm text-ink-secondary"></strong>
              </span>
              <div
                class="booth-fxseg"
                role="group"
                aria-label="Densidade do perfil atual"
                data-sheet-levels
              >
                <button type="button" data-level="baixa" aria-pressed="false">Baixa</button>
                <button type="button" data-level="media" aria-pressed="true">Média</button>
                <button type="button" data-level="alta" aria-pressed="false">Alta</button>
              </div>
              <div class="booth-fxsave">
                <span data-sheet-status role="status" aria-atomic="true"></span>
                <button
                  type="button"
                  data-sheet-save
                  disabled
                  title="Guardar os ajustes dos perfis neste navegador"
                >
                  <.icon name="hero-check" class="size-4" /> Salvar
                </button>
              </div>
              <button
                type="button"
                data-sheet-close
                aria-label="Recolher a bandeja de efeitos"
                class="booth-fxsheet-close booth-press"
              >
                <.icon name="hero-chevron-down" class="size-3.5" />
              </button>
            </header>
            <div
              id="dj-fxsheet-perfis"
              role="tabpanel"
              aria-labelledby="dj-fxsheet-tab-perfis"
              data-sheet-panel="perfis"
              data-profile-desk
              class="fx-profile-desk"
            >
              <div
                class="fx-profile-choices"
                role="group"
                aria-label="Comparar com o perfil atual"
                data-profile-choices
              >
              </div>
              <section data-profile-current class="fx-profile-side" aria-label="Perfil atual">
              </section>
              <section
                data-profile-candidate
                class="fx-profile-side"
                aria-label="Perfil em comparação"
              >
              </section>
              <section data-score class="fx-score" aria-label="Simulação dos dois perfis" hidden>
              </section>
              <footer>
                <label title="Ao recarregar uma faixa, use a mesma sequência de sorteios para comparar os perfis">
                  <input type="checkbox" id="dj-fx-repeat" /> Fixar sorteio nas próximas cargas
                </label>
                <div data-profile-set hidden>
                  <button type="button" data-profile-save>Fixar perfil no set</button>
                  <button type="button" data-profile-recall hidden></button>
                  <button type="button" data-profile-clear hidden>Remover do set</button>
                  <span role="alert" data-profile-error></span>
                </div>
                <span data-profile-status role="status"></span>
                <button
                  type="button"
                  data-profile-handover
                  title="Voltar à comparação da troca"
                  hidden
                >
                  <span>Atual<strong data-profile-from></strong></span>
                  <.icon name="hero-arrow-right" class="size-4" />
                  <span>
                    <span data-profile-when>Próxima frase segura</span><strong data-profile-to></strong>
                  </span>
                </button>
                <button type="button" data-profile-cancel hidden>Cancelar troca</button>
                <button type="button" data-profile-apply></button>
              </footer>
            </div>
            <div
              hidden
              id="dj-fxsheet-efeitos"
              role="tabpanel"
              aria-labelledby="dj-fxsheet-tab-efeitos"
              data-sheet-panel="efeitos"
              class="booth-fxsheet-body"
            >
              <div class="booth-fxmix">
                <div class="booth-fxmix-heading">
                  <strong>Limites do Auto</strong>
                  <span class="booth-fxsheet-tuning" data-sheet-tuning hidden></span>
                </div>
                <div data-sheet-mix></div>
                <button type="button" class="booth-fxsheet-link" data-previous-medium hidden>
                  Voltar à Média anterior
                </button>
                <button type="button" class="booth-fxsheet-link" data-sheet-clear hidden>
                  Restaurar padrão do perfil
                </button>
              </div>
              <div class="booth-fxpedals">
                <div class="booth-fxpedal-row">
                  <span class="booth-fxsheet-label">Voz</span>
                  <div class="booth-fxpedal-grid" data-sheet-pedals="voz"></div>
                </div>
                <div class="booth-fxpedal-row">
                  <span class="booth-fxsheet-label">Banda</span>
                  <div class="booth-fxpedal-grid" data-sheet-pedals="banda"></div>
                </div>
                <div class="booth-fxsheet-rule">
                  <span data-sheet-hint></span>
                  <strong data-sheet-totals></strong>
                </div>
              </div>
            </div>
            <div
              id="dj-fxsheet-catalogo"
              role="tabpanel"
              aria-labelledby="dj-fxsheet-tab-catalogo"
              data-sheet-panel="catalogo"
              hidden
              class="booth-fxsheet-body booth-fxcatalog"
              tabindex="0"
            >
              <table class="booth-fxcatalog-table">
                <caption class="sr-only">
                  Catálogo de efeitos: o que cada um faz, onde o Auto o põe e de onde ele vem no código
                </caption>
                <thead>
                  <tr>
                    <th scope="col">Efeito</th>
                    <th scope="col">Camada</th>
                    <th scope="col">O que faz</th>
                    <th scope="col">Onde o Auto põe</th>
                    <th scope="col">Teto</th>
                    <th scope="col">Código</th>
                  </tr>
                </thead>
                <tbody data-sheet-catalog></tbody>
              </table>
            </div>
            <div
              id="dj-fxsheet-detail"
              role="dialog"
              aria-label="Detalhes do efeito"
              data-sheet-detail
              tabindex="-1"
              hidden
              class="booth-fxdetail"
            >
            </div>
          </section>
          <%!-- Modo Viagem: overlay em tela cheia com o essencial GIGANTE,
          dirigido pelo mesmo engine (o hook pinta; o servidor nunca toca). --%>
          <dialog
            id="dj-trip"
            aria-label="Modo viagem"
            phx-update="ignore"
            class="booth-sheet booth-trip"
          >
            <header class="booth-trip-header">
              <h2 class="text-heading font-semibold text-ink-secondary">Modo viagem</h2>
              <div class="booth-trip-feedback">
                <div
                  id="trip-toast"
                  role="status"
                  aria-live="polite"
                  aria-atomic="true"
                  data-show="false"
                  class="pointer-events-none rounded-lg border border-white/10 bg-surface px-4 py-2 text-lg font-semibold text-ink data-[show=false]:opacity-0"
                >
                </div>
              </div>
              <div class="booth-trip-utilities">
                <button
                  type="button"
                  data-trip="auto"
                  id="trip-auto"
                  class="booth-feedback booth-press min-h-11 rounded-lg border border-white/10 px-4 py-2 text-lg font-semibold text-ink-secondary hover:bg-white/5 hover:text-ink"
                >
                  AUTO
                </button>
                <button
                  type="button"
                  data-trip="off"
                  autofocus
                  class="booth-feedback booth-press min-h-11 rounded-lg border border-white/10 px-4 py-2 text-lg font-semibold text-ink-secondary hover:bg-white/5 hover:text-ink"
                >
                  Sair do modo viagem
                </button>
              </div>
            </header>

            <div class="booth-trip-content">
              <section class="booth-trip-now">
                <div
                  id="trip-now-live"
                  tabindex="0"
                  role="status"
                  aria-live="polite"
                  aria-atomic="true"
                  aria-label="Faixa atual"
                >
                  <p id="trip-transport-label" class="text-lg font-semibold text-ink-muted">
                    Sem reprodução
                  </p>
                  <p
                    id="trip-title"
                    class="mt-3 text-5xl leading-tight font-bold tracking-tight [overflow-wrap:anywhere] 2xl:text-6xl"
                  >
                    —
                  </p>
                  <p
                    id="trip-artist"
                    class="mt-2 text-2xl text-ink-secondary [overflow-wrap:anywhere] empty:hidden 2xl:text-3xl"
                  >
                  </p>
                  <p
                    id="trip-version"
                    class="mt-2 font-mono text-base text-ink-muted [overflow-wrap:anywhere] empty:hidden"
                  >
                  </p>
                </div>
                <p
                  id="trip-pos"
                  class="mt-4 font-mono text-2xl tabular-nums text-ink-secondary empty:hidden"
                >
                </p>
              </section>

              <section class="booth-trip-upcoming">
                <div
                  class="booth-trip-next"
                  role="region"
                  aria-label="Identidade da próxima faixa"
                  tabindex="0"
                >
                  <p class="text-lg font-semibold text-ink-muted">Próxima faixa</p>
                  <div
                    id="trip-next-live"
                    role="status"
                    aria-live="polite"
                    aria-atomic="true"
                    aria-label="Próxima faixa"
                  >
                    <p
                      id="trip-next"
                      class="mt-3 text-3xl leading-tight font-semibold text-ink [overflow-wrap:anywhere] 2xl:text-4xl"
                    >
                      —
                    </p>
                    <p
                      id="trip-next-artist"
                      class="mt-2 text-xl text-ink-secondary [overflow-wrap:anywhere] empty:hidden"
                    >
                    </p>
                    <p
                      id="trip-next-version"
                      class="mt-2 font-mono text-base text-ink-muted [overflow-wrap:anywhere] empty:hidden"
                    >
                    </p>
                    <p
                      id="trip-next-transition"
                      class="mt-4 text-lg font-semibold text-ink-secondary empty:hidden"
                    >
                    </p>
                  </div>
                </div>
                <div class="booth-trip-clock">
                  <p class="text-lg font-semibold text-ink-muted">Passagem</p>
                  <p
                    id="trip-countdown"
                    class="mt-2 font-mono text-4xl leading-tight font-semibold tabular-nums text-ink [overflow-wrap:anywhere] 2xl:text-5xl"
                  >
                    —
                  </p>
                </div>
              </section>
            </div>

            <footer class="booth-trip-actions">
              <button
                type="button"
                data-trip="postpone"
                class="booth-feedback booth-press min-h-16 rounded-xl border border-white/10 px-4 py-3 text-lg font-bold text-ink hover:bg-white/5"
              >
                Adiar 15 s
              </button>
              <button
                type="button"
                data-trip="fire"
                class="booth-feedback booth-press min-h-16 rounded-xl bg-primary-deep px-4 py-3 text-lg font-bold text-white hover:bg-primary-deep/90"
              >
                Disparar <kbd class="font-mono text-lg">(T)</kbd>
              </button>
              <button
                type="button"
                data-trip="cancel"
                class="booth-feedback booth-press min-h-16 rounded-xl border border-coral/40 px-4 py-3 text-lg font-bold text-coral hover:bg-coral/10"
              >
                Cancelar <kbd class="font-mono text-lg">(X)</kbd>
              </button>
            </footer>
          </dialog>

          <%!-- Resposta visual dos atalhos: pílula temporária sobre o console
          (o hook escreve e esconde sozinho — o servidor nunca toca aqui). --%>
          <div
            id="dj-toast"
            phx-update="ignore"
            role="status"
            aria-live="polite"
            aria-atomic="true"
            data-show="false"
            class="pointer-events-none fixed left-1/2 top-14 z-50 -translate-x-1/2 rounded-full border border-white/10 bg-input/95 px-4 py-2 text-[12px] font-semibold text-ink shadow-lg shadow-black/50 backdrop-blur data-[show=false]:opacity-0"
          >
          </div>
          <div
            id="dj-waves"
            phx-update="ignore"
            class="dj-wave-bank"
          >
            <div :for={d <- ["a", "b"]} class="dj-wave-lane" data-deck={d}>
              <div class="dj-wave-key">
                <span class="dj-wave-letter">
                  <span class="sr-only">Deck </span>{String.upcase(d)}
                </span>
                <span
                  id={"dj-media-status-#{d}"}
                  role="status"
                  aria-label={"Estado do deck #{String.upcase(d)}"}
                  data-state="empty"
                  class="dj-wave-status relative text-caption font-medium text-ink-muted data-[state=loading]:text-amber data-[state=error]:text-coral data-[state=playing]:text-ink"
                >
                  Vazio
                </span>
              </div>
              <canvas
                id={"dj-wave-#{d}"}
                aria-label={"Forma de onda do deck #{String.upcase(d)}"}
                class="dj-wave-canvas"
              ></canvas>
              <div
                id={"dj-strip-#{d}"}
                class="dj-record-map"
                title={"Posição na faixa inteira do deck #{String.upcase(d)}. Arraste e solte para ir ao trecho. Esc cancela."}
              >
                <div class="dj-record-caption" aria-hidden="true">
                  <span>Faixa inteira</span><span data-map-time>—</span>
                </div>
                <div class="dj-record-envelope" aria-hidden="true">
                  <canvas></canvas>
                  <div id={"dj-fill-#{d}"} data-map-fill></div>
                  <div id={"dj-loopregion-#{d}"} class="dj-record-loop"></div>
                  <div id={"dj-marks-#{d}"} class="pointer-events-none absolute inset-0"></div>
                  <div data-map-target hidden></div>
                </div>
                <input
                  type="range"
                  min="0"
                  max="1"
                  step="any"
                  value="0"
                  disabled
                  aria-label={"Posição na faixa inteira do deck #{String.upcase(d)}"}
                  aria-valuetext="Indisponível"
                />
              </div>
            </div>
            <.show_timeline />
          </div>

          <div id="dj-instruments" class="dj-booth-stage">
            <.deck_panel
              d="a"
              track={@deck_a}
              lyrics={@lyrics_a}
              set_id={@set && @set.id}
              active={@playing? and @active_deck == "a"}
              accent="#8b7bf0"
            />
            <.mixer />
            <.deck_panel
              d="b"
              track={@deck_b}
              lyrics={@lyrics_b}
              set_id={@set && @set.id}
              active={@playing? and @active_deck == "b"}
              accent="#2d9cff"
            />
            <.deck_pads d="a" accent="#8b7bf0" />
            <div class="dj-passage-col">
              <.next_card
                hint={@hint}
                hint_deck={@hint_deck}
                hint_position={@hint_position}
                empty_hint_label={@empty_hint_label}
              />
              <section
                id="dj-tools"
                phx-hook=".BoothTools"
                class="dj-passage"
                aria-label="Passagem: transições entre os decks"
              >
                <h2 class="dj-bench-label">Passagem</h2>
                <details
                  id="dj-details-trans"
                  name="dj-tools"
                  phx-mounted={JS.ignore_attributes("open")}
                  open
                >
                  <.tool_summary icon="hero-arrows-right-left" label="Transições">
                    <span id="dj-passage-glance" phx-update="ignore" class="dj-passage-glance" hidden></span>
                  </.tool_summary>
                  <div class="booth-panel dj-tool-body" data-auto={to_string(@auto?)}>
                    <div class="dj-transition-controls">
                      <span id="dj-tdir-wrap" phx-update="ignore" title="Deck no ar e deck de destino">
                        <span class="dj-tool-caption">Direção</span>
                        <strong id="dj-tdir" class="font-mono text-body text-ink-muted">—</strong>
                      </span>
                      <div id="dj-tlen-wrap" phx-update="ignore" class="dj-length">
                        <label for="dj-tlen" class="dj-tool-caption">Duração</label>
                        <input
                          id="dj-tlen"
                          type="range"
                          min="1.5"
                          max="20"
                          step="0.1"
                          value="8"
                          aria-label="Comprimento das transições"
                        />
                        <span class="dj-length-value">
                          <input
                            id="dj-tlen-num"
                            type="number"
                            min="1.5"
                            max="20"
                            step="0.1"
                            value="8"
                            aria-label="Comprimento em segundos"
                          /> s
                        </span>
                      </div>
                    </div>
                    <div id="dj-transitions" phx-update="ignore" class="dj-fire-banks">
                      <fieldset>
                        <legend class="dj-tool-caption dj-fire-legend">
                          <span class="shrink-0">Troca de faixa</span>
                          <span
                            class="dj-fire-legend-note"
                            title="Com AUTO ligado, o disparo manual antecipa a próxima troca."
                          >
                            o clique adianta o AUTO
                          </span>
                        </legend>
                        <div class="dj-fire-keys">
                          <.fire_chip
                            :for={{key, label, desc, color} <- transition_buttons(:classicas)}
                            key={key}
                            label={label}
                            desc={desc}
                            color={color}
                          />
                        </div>
                      </fieldset>
                      <fieldset>
                        <legend class="dj-tool-caption">Troca com scratch</legend>
                        <div class="dj-fire-keys dj-fire-scratch">
                          <.fire_chip
                            :for={{key, label, desc, color} <- transition_buttons(:scratch)}
                            key={key}
                            label={label}
                            desc={desc}
                            color={color}
                          />
                        </div>
                      </fieldset>
                    </div>
                    <div class="dj-program-report">
                      <BeatgridWeb.PassageScore.result
                        id="dj-program-score"
                        title="Última troca medida na pista"
                        identify
                      />
                    </div>
                    <div class="dj-rehearsal-slot">
                      <.rehearsal_panel />
                    </div>
                  </div>
                </details>
                <details
                  id="dj-details-scratch"
                  name="dj-tools"
                  phx-mounted={JS.ignore_attributes("open")}
                >
                  <.tool_summary icon="hero-cursor-arrow-ripple" label="Scratch" />
                  <div class="booth-panel dj-tool-body">
                    <div class="dj-scratch-heading">
                      <span class="dj-tool-caption">Deck alvo</span>
                      <strong
                        id="dj-scratch-target"
                        phx-update="ignore"
                        class="font-mono text-body text-ink-muted"
                        title="Disco fora do ar que recebe o scratch"
                      >—</strong>
                    </div>
                    <div id="dj-scratch" phx-update="ignore" class="dj-scratch-bench">
                      <fieldset class="dj-scratch-patterns">
                        <legend class="dj-tool-caption">Padrão</legend>
                        <div class="grid grid-cols-3 gap-1">
                          <button
                            :for={
                              {key, label} <- [
                                {"baby", "Baby"},
                                {"transform", "Transform"},
                                {"chop", "Chop"}
                              ]
                            }
                            type="button"
                            data-dj-scratch-pat={key}
                            data-on={to_string(key == "baby")}
                            class="dj-scratch-pat booth-feedback"
                          >{label}</button>
                        </div>
                      </fieldset>
                      <button
                        id="dj-scratch-pad"
                        type="button"
                        data-on="false"
                        title="Segure para arranhar o disco e solte para voltar"
                        class="booth-feedback"
                      >
                        <.icon name="hero-cursor-arrow-ripple" class="size-5" /> Segurar para scratch
                      </button>
                      <label class="dj-scratch-range">
                        <span class="dj-tool-caption">
                          Ciclos/batida
                          <output id="dj-scratch-division" for="dj-scratch-rate">1</output>
                        </span>
                        <input
                          id="dj-scratch-rate"
                          type="range"
                          min="1"
                          max="4"
                          step="1"
                          value="2"
                          aria-label="Ciclos de scratch por batida"
                          aria-valuetext="1 ciclo por batida"
                        />
                      </label>
                      <label class="dj-scratch-range">
                        <span class="dj-tool-caption">Crossfader</span>
                        <span class="flex items-center gap-2 font-mono text-body-sm">
                          <span class="text-primary">A</span>
                          <input
                            id="dj-scratch-xfader"
                            type="range"
                            min="0"
                            max="100"
                            value="50"
                            aria-label="Crossfader do scratch"
                          />
                          <span class="text-info">B</span>
                        </span>
                      </label>
                    </div>
                  </div>
                </details>
                <details
                  id="dj-details-midi"
                  name="dj-tools"
                  phx-mounted={JS.ignore_attributes("open")}
                >
                  <.tool_summary icon="hero-adjustments-horizontal" label="MIDI e fone">
                    <span
                      class={["dj-midi-lamp", (@midi.connected && "bg-green") || "bg-ink-faint"]}
                      aria-label={
                        if @midi.connected,
                          do: "Controladora conectada",
                          else: "Controladora desconectada"
                      }
                    ></span>
                  </.tool_summary>
                  <div class="booth-panel dj-tool-body">
                    <.midi_panel midi={@midi} />
                    <div class="dj-event-log">
                      <h3 class="dj-tool-caption">Eventos da cabine</h3>
                      <div
                        id="dj-log"
                        phx-update="ignore"
                        class="mt-1 flex max-h-28 flex-col gap-0.5 overflow-auto font-mono text-body-sm text-ink-muted"
                      >
                        <p>Mesa pronta</p>
                      </div>
                    </div>
                  </div>
                </details>
                <div class="dj-tool-shortcuts" aria-label="Atalhos da cabine">
                  <span><kbd>T</kbd> Próxima</span><span><kbd>X</kbd> Cancelar</span>
                  <span title="Linha cantada anterior e seguinte no deck parado">
                    <kbd>,</kbd><kbd>.</kbd> Letra
                  </span>
                </div>
                <script :type={Phoenix.LiveView.ColocatedHook} name=".BoothTools">
                  import {mountBoothTools} from "@/js/dj/booth_tools.js"
                  export default {
                    mounted() { this.releaseTools = mountBoothTools(this.el) },
                    destroyed() { this.releaseTools() }
                  }
                </script>
              </section>
            </div>
            <.deck_pads d="b" accent="#2d9cff" />
          </div>
          <div id="dj-workspace-dock" class="dj-source-dock">
            <button
              id="dj-workspace-collapse"
              type="button"
              phx-click={
                JS.set_attribute({"aria-expanded", "false"}, to: "#dj-workspace-expand")
                |> JS.focus(to: "#dj-workspace-expand")
              }
              class="booth-feedback booth-press hidden h-8 shrink-0 items-center gap-1.5 self-end rounded-md border border-white/10 px-2 text-body-sm font-semibold text-ink-secondary hover:text-ink"
            >
              <.icon name="hero-x-mark" class="size-4" /> Voltar à cabine
            </button>
            <div
              id="dj-workspaces"
              class="dj-source-layout"
              data-empty-queue={to_string(@entries == [])}
            >
              <.queue_panel
                set={@set}
                entries={@entries}
                pointer_id={@active_deck && @pointer_id}
                playing={@playing?}
                hint={@hint}
                hint_position={@hint_position}
                hint_deck={@hint_deck}
                ambiguous_ids={@ambiguous_ids}
                deck_ids={@deck_ids}
                announce={@queue_announce}
                undo={@queue_undo}
                rail_tab={@browse_target}
                played={@played}
                health={@health}
                swap={@swap}
              />
              <.library_panel
                set_id={@set && @set.id}
                rail_tab={@browse_target}
                crate={@crate}
                folders={@library_folders}
                lyric_pick={@lyric_pick}
                lyric_announce={@lyric_announce}
                ambiguous_ids={@ambiguous_ids}
                deck_ids={Enum.map(@deck_ids, fn {deck, id} -> {deck, Session.recording_id(id)} end)}
                played={MapSet.new(@played, &Session.recording_id/1)}
                health={@health}
                swap={@swap}
                queue_positions={
                  Enum.group_by(
                    @entries,
                    & &1.track.id,
                    &{&1.position, playback_id(&1.track)}
                  )
                }
              />
            </div>
          </div>

          <div id="dj-audio-rack" phx-update="ignore">
            <audio id="dj-audio-a" preload="auto" class="hidden"></audio>
            <audio id="dj-audio-b" preload="auto" class="hidden"></audio>
          </div>
        </div>
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".DjConsole">
        import {createEngine} from "@/js/dj/engine.js"
        import {activateHeadphones, headphoneOutput, separateOutputs, unlockOutputNames, watchRoomOutput} from "@/js/dj/outputs.js"
        import {mountCrossfader} from "@/js/dj/crossfader.js"
        import {paintDeckStatus, paintLoopRegion, paintPitchWait, paintTempoTarget, syncFeedback} from "@/js/dj/deck_status.js"
        import {paintFilter, paintTransitionEcho} from "@/js/dj/effect_feedback.js"
        import {tripVersionPath, tripTransportLabel, tripTransitionLabel} from "@/js/dj/trip_identity.js"
        import {cueChorus} from "@/js/dj/chorus_entry.js"
        import {HOT_CUE_PADS, hotCues} from "@/js/dj/hot_cues.js"
        import {loopLength, mountLoopControls} from "@/js/dj/loop_controls.js"
        import {mountPadModes} from "@/js/dj/pad_modes.js"
        import {mountRehearsal} from "@/js/dj/rehearsal_panel.js"
        import {libraryReady, mountSourceWorkspace} from "@/js/dj/source_workspace.js"
        import {mountQueueEdit} from "@/js/dj/queue_edit.js"
        import {mountBoothKeyboard} from "@/js/dj/booth_keyboard.js"
        import {markPlanned, mountHandoff} from "@/js/dj/booth_tools.js"
        import {lyricStepDeck, needleMs, stepLine} from "@/js/dj/lyric_step.js"
        import {wireJogDrag} from "@/js/dj/jog_drag.js"
        import {mountPassageScore} from "@/js/dj/passage_score_view.js"
        import {scorePassage} from "@/js/dj/passage_score.js"
        import {countdownTime, listeningMs, passageClock} from "@/js/dj/passage_clock.js"
        import {mountShowTimeline, mountShowHistory} from "@/js/dj/show_timeline.js"
        import {createPlacar, effectScorer, passageLance} from "@/js/dj/placar.js"
        import {mountPlacar} from "@/js/dj/placar_view.js"
        import {mountPauta} from "@/js/dj/pauta_view.js"
        import {mountRecordMap} from "@/js/dj/record_map.js"
        import {loadPeaks, mountDeckWave} from "@/js/dj/waveform.js"
        import {mountProfileDraw} from "@/js/dj/fx_profile_panel.js"
        import {gridPhase, mountFxBooth} from "@/js/dj/fx_booth.js"
        import {lineSpans} from "@/js/dj/lyrics_lane.js"
        import {foldLyrics, followLyricRow, markLyricsToggle} from "@/js/dj/lyrics_motion.js"

        const ACCENTS = {a: "#8b7bf0", b: "#2d9cff"}
        const WAVE_WINDOW_S = 16
        const waveWindow = (deck) => WAVE_WINDOW_S * deck.playbackRate
        const FIRE_ERRORS = {
          no_audible: "nada no ar — dê play primeiro",
          empty_target: "o outro deck está vazio",
          target_loading: "o outro deck ainda está carregando",
          room_unavailable: "escolha a saída da pista para retomar",
          passage_reserved: "confirme ou desarme a passagem ensaiada",
          deck_held: "solte o CUE ou o jog antes da transição",
          target_error: "a faixa do outro deck falhou — carregue outra",
          too_fast: "calma — uma transição acabou de disparar",
        }
        // Cada knob de FX é o modelo (range escondido) de um knob giratório no
        // deck: set() aplica no engine, min/max/reset são o alcance. O painel de
        // knobs físicos os dirige por baixo (ver applyFxKnob / initKnobs).
        const FX_KNOBS = {
          "dj-filter-a": {label: "Filtro A", min: -100, max: 100, reset: 0, set: (h, v) => h.engine.setFilter("a", v / 100)},
          "dj-echofx-a": {label: "Eco A", min: 0, max: 100, reset: 0, set: (h, v) => h.engine.setEchoSend("a", v / 100)},
          "dj-tom-a": {label: "Tom A", min: -100, max: 100, reset: 0, set: (h, v) => h.engine.setTone("a", v / 100)},
          "dj-filter-b": {label: "Filtro B", min: -100, max: 100, reset: 0, set: (h, v) => h.engine.setFilter("b", v / 100)},
          "dj-echofx-b": {label: "Eco B", min: 0, max: 100, reset: 0, set: (h, v) => h.engine.setEchoSend("b", v / 100)},
          "dj-tom-b": {label: "Tom B", min: -100, max: 100, reset: 0, set: (h, v) => h.engine.setTone("b", v / 100)},
          "dj-punch": {label: "Punch", min: 0, max: 100, reset: 0, set: (h, v) => h.engine.setPunch(v / 100)},
        }
        // Foco Efeitos (pad 3 do Sampler): o browse escolhe o DECK (esquerda A,
        // direita B) e os três knobs FÍSICOS de level viram Filtro/Eco/Tom desse
        // deck — level A → Filtro, level B → Eco, cue gain → Tom. O volume saiu
        // dos knobs de level (fica no talo; a mixagem é no crossfader).
        const FX_DECK = {
          a: {filtro: "dj-filter-a", eco: "dj-echofx-a", tom: "dj-tom-a"},
          b: {filtro: "dj-filter-b", eco: "dj-echofx-b", tom: "dj-tom-b"},
        }
        const byId = (id) => document.getElementById(id)
        const paintText = (element, value) => {
          if (element && element.textContent !== value) element.textContent = value
        }
        const fmt = (ms) => {
          if (ms == null || !isFinite(ms)) return "0:00"
          const t = Math.max(Math.floor(ms / 1000), 0)
          return `${Math.floor(t / 60)}:${String(t % 60).padStart(2, "0")}`
        }

        const SET_LOOP_KEY = "beatgrid:set-loop"

        export default {
          mounted() {
            this.setId = this.el.dataset.setId || null
            this.tracks = {a: null, b: null}
            this.waves = {a: null, b: null}
            this.jogDrags = []
            this.reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)")
            this.paintCrossfader = mountCrossfader(
              byId("dj-mixer"), pos => this.engine.setCrossfader(pos)
            )
            this.mediaReadouts = {a: byId("dj-media-status-a"), b: byId("dj-media-status-b")}
            this.pitchWaitLabels = {a: byId("dj-pitch-wait-a"), b: byId("dj-pitch-wait-b")}
            this.hint = null
            this.pendingHint = null
            this.cueAudio = byId("dj-cue-audio")
            this.cueRouteVersion = 0
            this.audioOutputs = []
            this.cursorTrackId = null
            this.railTab = this.el.dataset.railTab
            // Foco de seção da controladora: pads MANUAL escolhem ONDE o browse
            // navega e o cue level ajusta. "lista" = comportamento clássico;
            // "efeitos" carrega o DECK focado (a/b) que o browse alterna.
            this.focus = {section: "lista", index: 0, deck: "a"}
            // Scratch: padrão escolhido no painel + deck que está sendo arranhado.
            this.scratchPattern = "baby"
            this.scratchDeck = null

            this.showHistory = mountShowHistory(byId("dj-show-history"), byId("dj-show-history-count"), fmt)
            let placarStorage = null
            try {
              placarStorage = window.sessionStorage
            } catch { /* a private window may refuse storage: the Placar lives for this page */ }
            this.placar = mountPlacar({root: byId("dj-placar"), saldoBadge: byId("dj-placar-badge"), toggle: byId("dj-placar-toggle"),
              placar: createPlacar({storage: placarStorage}),
              onAir: () => this.engine?.programDeck() != null})
            this.scoreEffect = effectScorer()
            const masterPeak = byId("dj-master-peak")
            this.engine = createEngine({
              deckElA: byId("dj-audio-a"),
              deckElB: byId("dj-audio-b"),
              callbacks: {
                deckStarted: ({deck, trackId}) => {
                  this.lastPlayedId = trackId
                  this.placar?.start()
                  this.pushEvent("deck_started", {deck, track_id: trackId})
                  window.dispatchEvent(new CustomEvent("beatgrid:playing", {detail: {source: "dj-console"}}))
                },
                showSettled: event => this.showHistory.gesture(event),
                transitionStarted: event => {
                  const {fromTrackId, toTrackId, setId, type, deck, mode, origin, atMs} = event
                  this.rehearsal?.stop()
                  this.hint = null
                  this.lastPlayedId = toTrackId
                  this.pushEvent("transition_started", {
                    from_track_id: fromTrackId, to_track_id: toTrackId, type, deck,
                    origin, at_ms: atMs, set_id: setId,
                  })
                  const tag = origin === "rehearsal" ? " (ensaio)" : mode === "manual" ? " (manual)" : ""
                  const name = origin === "rehearsal" ? this.rehearsal.name(type, true) : type.toUpperCase()
                  const button = this.fireBtns?.find(btn => btn.dataset.djFire === type)
                  this.handoff.start(event)
                  this.showHistory.transition(event, origin === "rehearsal" ? name : button?.textContent.trim() || name)
                  this.log(`transição ${name}${tag} → deck ${deck.toUpperCase()}`)
                  if (origin === "rehearsal") {
                    const arrival = `${name} na pista · deck ${deck.toUpperCase()}`
                    byId("dj-passage-arrival").textContent = arrival
                    this.toast(arrival)
                  } else this.toast(`${mode === "auto" ? "AUTO: " : "▶ "}${name} → deck ${deck.toUpperCase()}`)
                  window.dispatchEvent(new CustomEvent("beatgrid:playing", {detail: {source: "dj-console"}}))
                },
                programPeak: db => {
                  if (db === null) {
                    masterPeak.textContent = ""
                  } else {
                    const reading = db === 0 ? "> 0" : `+${db.toLocaleString("pt-BR", {minimumFractionDigits: 1})}`
                    masterPeak.textContent = `Pico na pista ${reading} dBTP`
                  }
                },
                programScore: ({data, kind, mode, names}) => {
                  const button = this.fireBtns.find(btn => btn.dataset.djFire === kind)
                  const type = kind === "blend" ? "Crossfade" : (button?.textContent.trim() || "Troca")
                  const from = names.from || "Deck " + names.fromDeck.toUpperCase()
                  const into = names.into || "Deck " + names.toDeck.toUpperCase()
                  const pair = type + (mode === "auto" ? " em AUTO" : " manual") + " · " + from + " → " + into
                  const descriptive = kind !== "cut" && kind !== "blend"
                  const result = data ? scorePassage({...data, descriptive}) :
                    {score: null, descriptive, metrics: [], summary: "O trecho da pista não foi medido por inteiro."}
                  this.programScore.show(result, {reference: {pair}, effect: type})
                  const lance = this.placar?.add(passageLance(result, {name: type, from, to: into}))
                  if (lance) this.log(`placar ${lance.points > 0 ? "+" : ""}${lance.points} · ${lance.reason}`)
                },
                roomScore: ({data, reference}) => this.roomScore.show(data ? scorePassage(data) :
                  {score: null, metrics: [], summary: "O trecho da pista não foi medido por inteiro."}, {reference}),
                dropUnavailable: () => this.notice("O efeito não ficou pronto. A faixa entrou em corte."),
                entryRefused: ({deck}) => this.notice(`O deck ${deck.toUpperCase()} não começou a tocar. Tente a passagem de novo.`),
                transitionCancelled: ({trackId, deck}) => {
                  this.handoff.clear()
                  this.showHistory.cancelled(trackId)
                  this.lastPlayedId = trackId
                  this.pushEvent("transition_cancelled", {track_id: trackId, deck})
                  this.notice(`✕ transição cancelada — deck ${deck.toUpperCase()} de volta ao ar`)
                },
                transitionSqueezed: ({type, factor}) => {
                  this.toast(`${type.toUpperCase()} encurtada pra caber no fim da faixa (${Math.round(factor * 100)}%)`)
                },
                planDowngraded: ({planned}) => {
                  this.notice(`⚠ ${planned.toUpperCase()} não coube — a faixa acabou antes: corte seco`)
                },
                trackEnded: ({trackId}) => {
                  this.hint = null
                  this.lastPlayedId = null
                  this.pushEvent("track_ended", {track_id: trackId})
                  this.log("fim do set")
                },
                deckError: ({deck, trackId, wasPlaying}) => {
                  this.pushEvent("deck_error", {deck, track_id: trackId, was_playing: wasPlaying})
                  this.log(`⚠ erro no deck ${deck.toUpperCase()} — pulando a faixa`)
                },
                xfadePos: ({pos}) => {
                  const v = Math.round(pos * 100)
                  this.paintCrossfader(pos)
                  // The scratch panel mirrors the same crossfader (patterns chop it).
                  const sx = byId("dj-scratch-xfader")
                  if (sx && Number(sx.value) !== v) sx.value = v
                },
                scratchPulseUnavailable: () => this.log("Scratch sem pulso confirmado · entrada por corte"),
                scratchReference: ({measured, bpm}) => this.log(measured
                  ? `Scratch no pulso do áudio · ${Math.round(bpm)} BPM`
                  : bpm ? `Scratch no toque · ${Math.round(bpm)} BPM da faixa` : "Scratch no toque · andamento de referência"),
                scratchEnded: ({deck}) => {
                  // The engine tore the scratch down (load/transition took over)
                  // — un-light the pad so it never lies about being held.
                  if (this.scratchDeck === deck) {
                    const pad = byId("dj-scratch-pad")
                    if (pad) pad.dataset.on = "false"
                    this.scratchDeck = null
                  }
                },
                echoState: event => {
                  paintTransitionEcho(byId("dj-echo-light"), event)
                  if (event.on) this.log(`eco ligado — delay ${event.delayMs}ms`)
                },
                // Um deck acabou de silenciar: é a hora de armar a dica que estava
                // esperando (dirigido a evento — funciona com a aba em segundo plano),
                // reprocessar uma carga recusada, e avisar o servidor se a sala
                // ficou em silêncio (o quiet mode não pode ficar preso ligado).
                deckFreed: () => {
                  if (this.pendingHint) this.armHint(this.pendingHint)
                  if (this.pendingLoad) this.retryPendingLoad()
                  if (!this.engine.sessionDeck()) {
                    this.pushEvent("console_idle", {})
                  }
                },
                durationChanged: ({deck}) => {
                  if (this.tracks[deck]) this.renderMarkers(deck, this.tracks[deck])
                  paintLoopRegion(byId(`dj-loopregion-${deck}`), this.engine.decks[deck])
                },
                loopTooLong: ({deck, beats}) => {
                  const length = beats === 1 ? "1 tempo" : `${beats} tempos`
                  this.notice(`O loop de ${length} passa do fim da faixa no deck ${deck.toUpperCase()}.`)
                },
                loopState: ({deck, on}) => {
                  this.loopControls?.[deck]?.sync()
                  const player = this.engine.decks[deck]
                  paintLoopRegion(byId(`dj-loopregion-${deck}`), player)
                  if (on) this.log(`loop ${loopLength(player.loop).label} no deck ${deck.toUpperCase()}`)
                },
                punchApplied: ({level}) => {
                  byId("dj-punch").value = Math.round(level * 100)
                  this.renderKnobById("dj-punch")
                },
                mixApplied: ({deck, mix}) => {
                  byId(`dj-level-${deck}`).value = Math.round(mix.level * 100)
                  byId(`dj-vinil-${deck}`).dataset.on = String(mix.vinyl)
                  byId(`dj-pitch-${deck}`).value = (mix.rate - 0.8) * 250
                  for (const [key, value] of [["filter", mix.filter], ["tom", mix.tone], ["echofx", mix.echo ?? 0]]) {
                    const id = `dj-${key}-${deck}`
                    byId(id).value = Math.round(value * 100)
                    this.renderKnobById(id)
                  }
                },
                oneClickFx: (event) => {
                  this.fxBooth?.event(event)
                  // fxBooth.event marked the button with who armed it (Auto or a hand).
                  const origin = event.origin ?? byId(`dj-throw-${event.deck}-${event.kind}`)?.dataset.origin
                  const title = this.tracks[event.deck]?.title || "Deck " + event.deck.toUpperCase()
                  // Only a hand throw that rang to its end is a lance (placar.js effectScorer).
                  const lance = this.placar?.add(this.scoreEffect({...event, origin}, {title, positionMs: event.startMs}))
                  if (lance) this.log(`placar +${lance.points} · ${lance.reason}`)
                },
                fxReset: ({deck}) => {
                  // Filtro/Eco/Tom voltam ao centro (0) e redesenham.
                  for (const id of [`dj-filter-${deck}`, `dj-echofx-${deck}`, `dj-tom-${deck}`]) {
                    const el = byId(id)
                    if (el) el.value = 0
                    this.renderKnobById(id)
                  }
                  const vinil = byId(`dj-vinil-${deck}`)
                  if (vinil) vinil.dataset.on = "false"
                  // resetChain devolve o fader do deck para 1 — o slider tem
                  // que acompanhar, senão o próximo play "estoura" sem aviso.
                  const level = byId(`dj-level-${deck}`)
                  if (level) level.value = 100
                },
                pflState: ({a, b}) => {
                  byId("dj-pfl-a")?.setAttribute("aria-pressed", String(a))
                  byId("dj-pfl-b")?.setAttribute("aria-pressed", String(b))
                  window.dispatchEvent(new CustomEvent("dj:pfl-led", {detail: {a, b}}))
                  this.log(`fone: deck A ${a ? "ligado" : "desligado"} · deck B ${b ? "ligado" : "desligado"}`)
                },
                roomOutputSuspended: () => this.notice("Áudio da pista suspenso. Confira a saída principal da mesa."),
                cueMode: ({mode, maxChannels}) => {
                  this.cueModeNow = mode
                  const el = byId("dj-cue-mode")
                  if (el) {
                    el.textContent =
                      mode === "quad"
                        ? `saída com ${maxChannels} canais — som na 1/2, fone na 3/4 (a saída de fone da controladora)`
                        : `saída estéreo — em “Listar saídas”, mova a mesa para a controladora ou ligue um fone avulso`
                  }
                  // Em quad o cue JÁ sai nos canais 3/4 — o fone avulso é
                  // desligado e escondido para nunca dobrar (nem vazar o cue
                  // nos canais principais de algum dispositivo).
                  const quad = mode === "quad"
                  const cueSel = byId("dj-cue-device")
                  const cueLab = byId("dj-cue-device-label")
                  if (cueSel) {
                    if (quad) {
                      cueSel.classList.add("hidden")
                      if (cueLab) cueLab.classList.add("hidden")
                      this.disconnectHeadphones()
                      cueSel.value = ""
                    } else if (this.audioOutputs.length) {
                      cueSel.classList.remove("hidden")
                      if (cueLab) cueLab.classList.remove("hidden")
                    }
                  }
                },
              },
            })

            // O engine nasce com AUTO desligado; o servidor renderizou a verdade
            // no atributo — sem isso, montar com AUTO "ligado" seria mentira.
            this.engine.setAuto(this.el.dataset.auto === "true")

            // Comprimento das transições: slider + número (segundos, quebrado ok),
            // guardado no navegador. stopPropagation evita fechar o <details>.
            const tlen = byId("dj-tlen")
            const tnum = byId("dj-tlen-num")
            // Exposto como método: o cue level (foco em Transições) também ajusta.
            this.applyLen = (v) => {
              const s = this.engine.setTransitionLength(Number(v))
              if (isFinite(s)) {
                if (tlen) tlen.value = s
                if (tnum) tnum.value = s.toFixed(1)
                try {
                  localStorage.setItem("dj-tlen", s)
                } catch (_e) {
                  // modo privado / storage cheio — segue sem persistir
                }
              }
            }
            if (tlen && tnum) {
              let saved = 8
              try {
                const raw = parseFloat(localStorage.getItem("dj-tlen"))
                if (isFinite(raw)) saved = raw
              } catch (_e) {
                // idem
              }
              this.applyLen(saved)
              tlen.addEventListener("input", (e) => this.applyLen(e.target.value))
              tnum.addEventListener("change", (e) => this.applyLen(e.target.value))
              for (const el of [tlen, tnum]) {
                el.addEventListener("click", (e) => e.stopPropagation())
                el.addEventListener("pointerdown", (e) => e.stopPropagation())
                el.addEventListener("keydown", (e) => e.stopPropagation())
              }
            }

            // Depuração no console do navegador (e testes sem controladora).
            const passageGlance = byId("dj-passage-glance")
            this.showTimeline = mountShowTimeline(byId("dj-show-timeline"), this.engine, fmt)
            this.programScore = mountPassageScore(byId("dj-program-score"), passageGlance)
            this.roomScore = mountPassageScore(byId("dj-room-score"), passageGlance)
            this.rehearsal = mountRehearsal({
              root: byId("dj-rehearsal"), engine: this.engine, tracks: this.tracks, waves: this.waves,
              hint: () => this.hint,
              waitingForNext: () => !!this.pendingHint || (!!this.setId && this.engine.awaitingNextLoad()),
              hasPhones: () => {
                if (this.movingOutput || this.roomOutput?.missing) return false
                if (this.engine.cueMode().mode === "quad") return true
                const device = byId("dj-cue-device").value
                return !!device && this.cueAudio.sinkId === device && !this.cueAudio.paused &&
                  this.cueAudio.srcObject === this.engine.cueStream() &&
                  separateOutputs(this.engine.ctx.sinkId, device, this.audioOutputs)
              },
            })
            window.__djEngine = this.engine

            this.handleEvent("dj_load", (payload) => {
              if (payload.autoplay && payload.set_id !== this.setId) return
              if (!this.applyLoad(payload)) {
                // Deck ainda audível (ex.: soltando a rampa de uma transição
                // quando o entrante deu erro): a carga fica na fila e entra
                // assim que o deck liberar — nunca "recusada" com silêncio.
                if (payload.autoplay) {
                  this.pendingLoad = payload
                  this.log(`deck ${payload.deck.toUpperCase()} ainda no ar — carga na fila`)
                } else {
                  this.notice(`Deck ${payload.deck.toUpperCase()} ocupado. Pause a faixa ou solte o controle antes de carregar.`)
                }
              }
            })
            this.handleEvent("dj_set", ({id}) => {
              if (id !== this.setId) {
                this.showHistory.clear()
                this.engine.disarmPassage()
                this.engine.clearPassageReadings()
                this.programScore.clear()
                this.roomScore.clear()
              }
              this.setId = id
              if (this.pendingLoad?.autoplay && this.pendingLoad.set_id !== id) {
                this.pendingLoad = null
              }
            })
            this.handleEvent("dj_markers", ({track_id, markers, opening}) => {
              this.engine.updateShowMarkers(track_id, markers)
              for (const request of [this.pendingLoad, this.pendingHint, this.hint]) {
                if (request?.track.id === track_id) Object.assign(request.track, {markers, opening})
              }
              for (const d of ["a", "b"]) {
                const track = this.tracks[d]
                if (track?.id !== track_id) continue
                // A refreshed decision describes the next load, never seek the live platter.
                Object.assign(track, {markers, opening})
                this.renderMarkers(d, track)
              }
            })
            this.handleEvent("dj_grid", ({recording_id, bpm, beats}) => {
              const pending = [this.pendingLoad, this.pendingHint, this.hint].map(request => request?.track)
              for (const track of [...pending, this.tracks.a, this.tracks.b]) {
                if (!track || (track.recording_id || track.id) !== recording_id) continue
                if (!(track.bpm > 0) && bpm > 0) track.bpm = bpm
                if (!track.beats?.length && beats?.length) track.beats = beats
                this.engine.supplyTempo(track.id, track.bpm)
              }
            })
            this.handleEvent("dj_lyrics", ({track_id, lyrics, transcribed}) => {
              for (const request of [this.pendingLoad, this.pendingHint, this.hint]) {
                if (request?.track.id === track_id) Object.assign(request.track, {lyrics, transcribed})
              }
              for (const d of ["a", "b"]) {
                const track = this.tracks[d]
                if (track?.id !== track_id) continue
                Object.assign(track, {lyrics, transcribed})
                this.renderMarkers(d, track)
                markLyricsToggle(byId(`dj-lyrics-${d}`))
              }
            })
            this.handleEvent("dj_eject", ({deck}) => {
              if (!this.engine.eject(deck)) {
                this.log(`deck ${deck.toUpperCase()} está no ar — não dá para ejetar`)
                return
              }
              if (this.engine.snapshot().activeDeck === deck && !this.engine.sessionDeck()) this.lastPlayedId = null
              this.tracks[deck] = null
              this.waves[deck] = null
              if (this.pendingLoad && this.pendingLoad.deck === deck) this.pendingLoad = null
              this.clearDeckStatics(deck)
              this.pushEvent("deck_ejected", {deck})
              this.log(`deck ${deck.toUpperCase()} ejetado`)
            })
            this.handleEvent("dj_hint", (hint) => this.armHint(hint))
            this.handleEvent("dj_hint_clear", () => {
              this.hint = null
              this.pendingHint = null
              this.engine.clearHint()
            })
            this.handleEvent("dj_auto", ({on}) => {
              this.engine.setAuto(on)
              this.log(on ? "AUTO ligado" : "AUTO desligado")
              // O toast confirma o estado REAL só quando foi a tecla A que
              // pediu — o dj_auto do mount/resync não vira aviso fantasma.
              if (this._autoKeyAt && performance.now() - this._autoKeyAt < 2500) {
                this._autoKeyAt = null
                this.toast(on ? "AUTO ligado" : "AUTO desligado")
              }
            })
            this.handleEvent("dj_loop", ({on}) => {
              try {
                this.loopStorage?.setItem(SET_LOOP_KEY, on ? "on" : "off")
              } catch { /* refused storage: the choice lasts this page */ }
              this.log(on ? "repetir set ligado" : "repetir set desligado")
            })
            this.handleEvent("dj_stop", () => {
              this.engine.stopAll()
              this.programScore.clear()
              this.roomScore.clear()
              this.lastPlayedId = null
              this.hint = null
              this.pendingHint = null
              this.pendingLoad = null
            })

            this.recordMaps = {}
            this.waveViews = {}
            for (const d of ["a", "b"]) {
              const deck = this.engine.decks[d]
              const seekTo = ms => this.engine.cueTo(d, ms)
              this.waveViews[d] = mountDeckWave(byId(`dj-wave-${d}`), deck, seekTo)
              this.recordMaps[d] = mountRecordMap(byId(`dj-strip-${d}`), deck, seekTo, ACCENTS[d])
            }
            this.sizeWaves = () => {
              const dpr = window.devicePixelRatio || 1
              for (const d of ["a", "b"]) {
                this.waveViews[d].resize(dpr)
                this.recordMaps[d].resize(dpr)
              }
            }
            this.sizeWaves()
            this.waveResize = new ResizeObserver(this.sizeWaves)
            for (const d of ["a", "b"]) {
              this.waveResize.observe(byId(`dj-wave-${d}`))
              this.waveResize.observe(byId(`dj-strip-${d}`).querySelector("canvas"))
            }
            window.addEventListener("resize", this.sizeWaves)
            for (const d of ["a", "b"]) {
              byId(`dj-play-${d}`).addEventListener("click", () => this.engine.playPause(d))
              byId(`dj-pfl-${d}`).addEventListener("click", () => this.engine.togglePfl(d))
              this.wireCue(d)
              byId(`dj-sync-${d}`).addEventListener("click", () => this.applySync(d))
              byId(`dj-pitch-${d}`).addEventListener("input", (e) =>
                this.applyPitch(d, Number(e.target.value) / 100)
              )
              byId(`dj-level-${d}`).addEventListener("input", (e) =>
                this.engine.setDeckLevel(d, Number(e.target.value) / 100)
              )
              // Lyric lines are server-rendered inside the deck face; a click cues a stopped deck.
              byId(`dj-deck-${d}`).addEventListener("click", (e) => {
                const toggle = e.target.closest(".booth-deck-lyrics > summary")
                if (toggle?.parentElement.open) {
                  e.preventDefault()
                  foldLyrics(toggle.parentElement)
                }
                const line = e.target.closest("[data-lyric-ms]")
                if (!line) return
                if (this.engine.decks[d].audible()) {
                  this.notice(`Deck ${d.toUpperCase()} no ar: a letra só posiciona um deck parado.`)
                  return
                }
                this.engine.cueTo(d, Number(line.dataset.lyricMs))
              })
              // Escape folds the open list and hands focus back to its toggle.
              byId(`dj-deck-${d}`).addEventListener("keydown", (e) => {
                const list = e.key === "Escape" && e.target.closest?.(".booth-deck-lyrics[open]")
                if (!list) return
                e.preventDefault()
                list.open = false
                list.querySelector("summary").focus({preventScroll: true})
              })
              for (let n = 1; n <= HOT_CUE_PADS; n++) {
                byId(`dj-pad-${d}-${n}`).addEventListener("click", (e) => {
                  const ms = e.currentTarget.dataset.ms
                  if (ms != null && ms !== "") this.engine.cueTo(d, Number(ms))
                })
              }
              // Marcar: a new cue where the needle stands, saved on the track (and on its pads).
              byId(`dj-markcue-${d}`).addEventListener("click", () => {
                const deck = this.engine.decks[d]
                if (!this.tracks[d] || deck.trackId == null) return
                const ms = Math.round((this.engine.scratchPosSec(d) ?? deck.platterTime()) * 1000)
                this.pushEvent("mark_cue", {deck: d, ms})
              })
              // Filtro/eco: o <input> é o modelo do knob (initKnobs). Só o listener
              // de "input" (engine) fica aqui; o duplo-clique de reset é do knob.
              byId(`dj-filter-${d}`).addEventListener("input", (e) =>
                this.engine.setFilter(d, Number(e.target.value) / 100)
              )
              byId(`dj-echofx-${d}`).addEventListener("input", (e) =>
                this.engine.setEchoSend(d, Number(e.target.value) / 100)
              )
              byId(`dj-tom-${d}`).addEventListener("input", (e) =>
                this.engine.setTone(d, Number(e.target.value) / 100)
              )
              byId(`dj-vinil-${d}`).addEventListener("click", (e) => {
                const on = e.currentTarget.dataset.on !== "true"
                e.currentTarget.dataset.on = on ? "true" : "false"
                this.engine.setVinylMode(d, on)
                this.log(on ? `vinil ligado no deck ${d.toUpperCase()}` : `vinil desligado no deck ${d.toUpperCase()}`)
              })
              this.jogDrags.push(wireJogDrag(byId(`dj-jog-${d}`), this.engine, d))
            }
            // Eco voz / Salão / Rádio, the jog ring and Auto: fx_booth.js.
            let padStorage = null
            try {
              padStorage = window.localStorage
            } catch { /* a private window may refuse storage */ }
            const seeds = mountProfileDraw(byId("dj-fx-repeat"), padStorage, window.__djFxSeed)
            const profileSet = {
              read: () => ({id: this.el.dataset.fxSetId, profile: this.el.dataset.fxSetProfile}),
              save: async (id, profile) => (await this.pushEvent("save_fx_profile", {set_id: id, profile})).ok
            }
            this.fxBooth = mountFxBooth({engine: this.engine, doc: document, track: d => this.tracks[d],
              accents: ACCENTS, log: msg => this.log(msg), notice: msg => this.notice(msg), seeds, profileSet})
            this.pautas = Object.fromEntries(["a", "b"].map(d =>
              [d, mountPauta({root: byId(`dj-pauta-${d}`), d, fx: this.fxBooth})]))
            this.loopControls = Object.fromEntries(["a", "b"].map(d =>
              [d, mountLoopControls({doc: document, engine: this.engine, d, notice: msg => this.notice(msg)})]))
            this.padModes = mountPadModes({doc: document, storage: padStorage})
            // Repetir set: ligado salvo se o DJ desligou neste navegador. O servidor
            // decide a próxima faixa, então a escolha guardada vai a ele no mount.
            this.loopStorage = padStorage
            this.pushEvent("set_loop", {on: this.storedLoop()})
            byId("dj-punch").addEventListener("input", (e) =>
              this.engine.setPunch(Number(e.target.value) / 100)
            )
            // Curva do crossfader: Suave (equal-power, pra mixar) ↔ Seco (corte
            // pra scratch — o deck cortado silencia rápido ao sair da beira). Só
            // afeta o crossfader manual; as transições disparadas seguem suaves.
            // Persistida no localStorage; reaplica no mount.
            const curveBtn = byId("dj-xfader-curve")
            if (curveBtn) {
              const applyCurve = (sharp) => {
                curveBtn.dataset.on = sharp ? "true" : "false"
                curveBtn.textContent = sharp ? "Seca" : "Suave"
                curveBtn.setAttribute("aria-label", sharp ? "Curva do crossfader: seca" : "Curva do crossfader: suave")
                this.engine.setCrossfaderCurve(sharp ? "sharp" : "smooth")
              }
              applyCurve(localStorage.getItem("dj-xfader-curve") === "sharp")
              curveBtn.addEventListener("click", () => {
                const sharp = curveBtn.dataset.on !== "true"
                localStorage.setItem("dj-xfader-curve", sharp ? "sharp" : "smooth")
                applyCurve(sharp)
                this.log(sharp ? "crossfader: corte seco (scratch)" : "crossfader: curva suave")
              })
            }

            // The transitions palette: fire NOW, from the crossfader's deck
            // into the other one. Same protocol as AUTO — the server just
            // hears transition_started and advances the pointer.
            this.fireBtns = Array.from(document.querySelectorAll("#dj-transitions [data-dj-fire]"))
            this.handoff = mountHandoff(this.fireBtns,
              document.querySelector('label[for="dj-xfader"]'), byId("dj-tdir-wrap").firstElementChild)
            for (const btn of this.fireBtns) {
              btn.addEventListener("click", () => {
                const res = this.engine.fireManual(btn.dataset.djFire)
                if (!res.ok) this.notice(FIRE_ERRORS[res.reason] || "transição indisponível")
              })
            }

            // Filtro/eco/punch agora são knobs giratórios; o <input type=range>
            // por baixo continua o modelo (engine, foco, reset no load intactos).
            this.initKnobs()
            this.wireScratchPanel()

            // Saídas de áudio: "principal" move a mesa inteira (ctx.setSinkId —
            // na controladora de 4 canais o fone passa a sair na 3/4); o "fone
            // avulso" toca o stream do cue em outro dispositivo (só em estéreo).
            const mainSink = () => {
              const id = this.engine.ctx.sinkId
              return id === "default" ? "" : id || ""
            }
            const fillDevices = (sel, devs, placeholder) => {
              const selected = sel.value
              sel.innerHTML = ""
              const none = document.createElement("option")
              none.value = ""
              none.textContent = placeholder
              sel.appendChild(none)
              for (const d of devs) {
                const o = document.createElement("option")
                o.value = d.deviceId
                o.textContent = d.label || `Saída ${sel.children.length}`
                sel.appendChild(o)
              }
              if (devs.some(d => d.deviceId === selected)) sel.value = selected
              else if (selected && sel.id === "dj-cue-device") this.disconnectHeadphones()
            }
            this.outputEvents = new AbortController()
            const {signal} = this.outputEvents
            this.roomOutput = watchRoomOutput(this.engine.ctx, available => {
              this.pushEvent("room_output", {available})
              this.engine.setRoomOutputAvailable(available)
              if (!available) {
                this.disconnectHeadphones(true)
                this.notice("Saída da pista interrompida. Escolha onde retomar em Controladora & fone.")
              } else this.retryPendingLoad()
            })
            signal.addEventListener("abort", () => this.roomOutput.choice(), {once: true})
            const paintRoom = (main, devs) => {
              fillDevices(main, devs.filter(d => d.deviceId !== "default"), "Padrão do sistema")
              const lost = this.roomOutput.missing
              const feedback = byId("dj-out-recovery")
              let message = ""
              if (lost) {
                const name = lost.label || "A saída anterior"
                message = devs.some(d => d.deviceId === lost.deviceId)
                  ? name + " está na lista. Escolha a saída da pista para retomar."
                  : name + " está indisponível. Escolha a saída da pista para retomar."
                const prompt = document.createElement("option")
                prompt.textContent = "Escolha a saída da pista"
                prompt.disabled = true
                main.appendChild(prompt)
                main.selectedIndex = main.children.length - 1
              } else main.value = mainSink()
              if (feedback.textContent !== message) feedback.textContent = message
            }
            let listVersion = 0
            const refreshDevices = async (announce) => {
              const version = ++listVersion
              let devs = [], listed = false
              try {
                devs = (await navigator.mediaDevices.enumerateDevices()).filter(
                  (d) => d.kind === "audiooutput" && d.deviceId
                )
                listed = true
              } catch (_e) {
                // fica vazio e avisamos abaixo
              }
              if (version !== listVersion || signal.aborted) return
              this.audioOutputs = devs
              const phones = byId("dj-cue-device")
              if (listed && !this.movingOutput) this.roomOutput.observe(devs)
              const lost = this.roomOutput.missing
              const previous = this.confirmedHeadphone
              if (!lost && previous && !separateOutputs(this.engine.ctx.sinkId, previous, devs)) this.confirmedHeadphone = null
              if (!lost && this.confirmedHeadphone && phones.value && !devs.some(d => d.deviceId === phones.value)) {
                phones.value = previous
                this.notice("A nova saída ficou indisponível. Tentando o fone anterior.")
              }
              if (!lost) this.checkHeadphoneOutput(this.engine.ctx.sinkId)
              const main = byId("dj-out-device")
              paintRoom(main, devs)
              main.disabled = typeof this.engine.ctx.setSinkId !== "function" || this.movingOutput
              if (main.disabled && !this.movingOutput && this.cueModeNow !== "quad") {
                byId("dj-cue-mode").textContent = "Para usar a controladora, escolha a saída principal nos ajustes de som do sistema."
              }
              if (!lost || listed) fillDevices(phones, devs, "— saída do fone —")
              phones.disabled = Boolean(lost || this.movingOutput)
              if (!phones.disabled && phones.value && !this.cueAudio.srcObject) this.routeHeadphones(phones)
              for (const id of ["dj-out-device", "dj-out-device-label"]) {
                byId(id).classList.toggle("hidden", !devs.length && !lost)
              }
              for (const id of ["dj-cue-device", "dj-cue-device-label"]) {
                byId(id).classList.toggle("hidden", !devs.length || this.cueModeNow === "quad")
              }
              if (announce) {
                if (!devs.length) this.log("nenhuma saída listável — permita o microfone para liberar a lista")
                else this.log(devs.length === 1 ? "1 saída de áudio encontrada" : `${devs.length} saídas de áudio encontradas`)
              }
            }
            byId("dj-cue-pick").addEventListener("click", async () => {
              if (!navigator.mediaDevices || !navigator.mediaDevices.enumerateDevices) {
                this.log("este navegador não expõe as saídas de áudio")
                return
              }
              await unlockOutputNames(navigator.mediaDevices)
              if (!signal.aborted) await refreshDevices(true)
            })
            const devicesChanged = event => {
              this.rehearsal.stop()
              if (!listVersion || (event.type === "sinkchange" && this.movingOutput)) return
              const state = this.engine.ctx.state
              if (event.type === "devicechange" && ["suspended", "interrupted"].includes(state) && this.engine.sessionDeck()) {
                this.roomOutput.interrupt()
              }
              // Mute now and revalidate the previous sink against the next inventory.
              this.disconnectHeadphones(true)
              this.audioOutputs = []
              refreshDevices(false)
            }
            navigator.mediaDevices?.addEventListener("devicechange", devicesChanged, {signal})
            this.engine.ctx.addEventListener("sinkchange", devicesChanged, {signal})
            this.engine.ctx.addEventListener("error", event => {
              if (this.movingOutput) return
              this.roomOutput.interrupt()
              if (this.roomOutput.missing) devicesChanged(event)
            }, {signal})
            byId("dj-out-device").addEventListener("change", async (e) => {
              const select = e.currentTarget
              if (select.disabled) return
              const phones = byId("dj-cue-device")
              const destination = select.value, request = this.roomOutput.choice()
              this.rehearsal.stop()
              this.movingOutput = true
              select.disabled = true
              phones.disabled = true
              // Keep the proven selection until the browser accepts the move.
              if (phones.value && (phones.value !== this.confirmedHeadphone ||
                  !separateOutputs(select.value, phones.value, this.audioOutputs))) {
                this.disconnectHeadphones(true)
              }
              let moved
              try {
                moved = await this.engine.setOutputDevice(destination)
              } catch (_err) {
                this.notice("Não foi possível mover a mesa para essa saída.")
              } finally {
                this.movingOutput = false
                select.disabled = false
                phones.disabled = Boolean(this.roomOutput.missing)
              }
              if (signal.aborted) return
              if (this.roomOutput.missing) paintRoom(select, this.audioOutputs)
              if (moved) {
                const restored = await this.roomOutput.selected(destination, request)
                if (signal.aborted) return
                if (restored) this.log(moved.mode === "quad" ? "mesa na nova saída — fone pelos canais 3/4" : "mesa na nova saída (estéreo)")
                else if (this.roomOutput.missing && !this.movingOutput && mainSink() === destination) {
                  this.notice("A pista continua interrompida. Tente de novo ou escolha outra saída.")
                }
              }
              if (!this.movingOutput) await refreshDevices(false)
            })
            byId("dj-cue-device").addEventListener("change", (e) => this.routeHeadphones(e.target))

            this.onMidi = (e) => this.applyMidi(e.detail)
            window.addEventListener("dj:midi", this.onMidi)

            // A controladora conectou (talvez no meio da sessão): manda o
            // estado real do PFL para os LEDs não mentirem.
            this.onPflSync = () =>
              window.dispatchEvent(
                new CustomEvent("dj:pfl-led", {detail: this.engine.pflState()})
              )
            window.addEventListener("dj:pfl-sync", this.onPflSync)

            // Exclusão mútua com o player global: uma única fonte audível.
            this.onForeignPlay = (e) => {
              if (e.detail.source !== "dj-console") {
                this.rehearsal.stop()
                this.engine.pauseAll()
              }
            }
            window.addEventListener("beatgrid:playing", this.onForeignPlay)

            this.sourceWorkspace = mountSourceWorkspace(this.el.closest("#dj-booth"))
            this.queueEdit = mountQueueEdit(this.el.closest("#dj-booth"), (event, payload, reply) =>
              this.pushEvent(event, payload, reply)
            )
            this.onChorusCue = e => {
              const button = e.target.closest("[data-chorus-cue]")
              if (!button) return
              const id = button.closest("[data-chorus-recording]").dataset.chorusRecording
              const value = button.dataset.chorusCue
              const hint = this.pendingHint || this.pendingLoad ? null : this.hint
              const result = cueChorus(this.engine, hint, id, value === "reset" ? null : Number(value))
              if (result.error) return this.notice(result.error)
              this.toast(`Deck ${result.deck.toUpperCase()} posicionado em ${fmt(result.ms)}`)
            }
            this.el.closest("#dj-booth").addEventListener("click", this.onChorusCue)
            this.releaseKeyboard = mountBoothKeyboard(this, byId("dj-rehearse-dialog"))

            // Modo Viagem: mesmo engine, tela limpa — os botões gigantes chamam
            // as MESMAS ações do teclado (o botão de adiar salta 15s; a tecla W
            // continua fina, +1s). Delegado no document: o toggle vive em DOM
            // do LiveView e um patch derrubaria um listener direto.
            this.onTripClick = (e) => {
              const trip = byId("dj-trip")
              if (!trip) return
              if (e.target.closest("#dj-trip-toggle")) {
                if (!trip.open) {
                  this.clearToast("dj-toast")
                  trip.showModal()
                }
                return
              }
              const btn = e.target.closest("[data-trip]")
              if (!btn) return
              const act = btn.dataset.trip
              if (act === "off") trip.close()
              else if (act === "fire") this.actFire()
              else if (act === "postpone") this.actPostpone(15_000)
              else if (act === "cancel") this.actCancel()
              else if (act === "auto") this.actAuto()
            }
            document.addEventListener("click", this.onTripClick)
            this.tripDialog = byId("dj-trip")
            this.onTripClose = () => this.clearToast("trip-toast")
            this.tripDialog.addEventListener("close", this.onTripClose)

            // Loop de pintura: SÓ espelha a UI — o áudio nunca depende dele.
            const masterRms = byId("dj-master-rms")
            let nextReading = 0
            const tick = now => {
              this.raf = requestAnimationFrame(tick)
              const levels = this.engine.levels()
              this.setMeter("dj-meter-a", levels.a)
              this.setMeter("dj-meter-m", levels.master)
              this.setMeter("dj-meter-b", levels.b)
              if (now >= nextReading) {
                let db = "—"
                if (this.engine.ctx.state === "running") {
                  db = levels.master > 0 ? String(Math.round(20 * Math.log10(levels.master))) : "−∞"
                }
                if (masterRms.textContent !== db) masterRms.textContent = db
                nextReading = now + 250
              }
              this.paintDeck("a")
              this.paintDeck("b")
              this.paintWaves()
              this.rehearsal.update()
              const handoff = this.handoff.active ? this.engine.snapshot() : null
              if (handoff && !handoff.transitioning) this.handoff.clear()
              this.paintCountdown(handoff)
              this.paintTrip()
              this.paintTransitions()
              this.paintScratchTarget()
              if (this.pendingHint) this.armHint(this.pendingHint)
            }
            this.raf = requestAnimationFrame(tick)
          },

          reconnected() {
            // Report the surviving transport and the last queue acknowledged by this tab.
            const snap = this.engine.snapshot()
            const deck = this.engine.sessionDeck()
            const paused = snap.activeDeck
            const pausedSource = !deck && this.lastPlayedId && snap[paused]?.trackId === this.lastPlayedId
            const armed = this.hint
            const manualHint = (deck || pausedSource) && armed?.planned_track_id &&
              armed.track.id !== armed.planned_track_id && snap[armed.deck]?.trackId === armed.track.id
              ? {deck: armed.deck, track_id: armed.track.id, planned_track_id: armed.planned_track_id,
                 source_track_id: armed.source_track_id, set_id: armed.set_id}
              : null
            this.pushEvent("console_resync", {
              room_available: !this.roomOutput?.missing,
              deck,
              decks: {a: snap.a.trackId, b: snap.b.trackId},
              paused_deck: pausedSource ? paused : null,
              manual_hint: manualHint,
              has_hint: !!(this.hint || this.pendingHint),
              playing_track_id: snap.breather?.fromTrackId ?? (deck ? snap[deck].trackId : null),
              auto: snap.auto,
              loop: this.storedLoop(),
              set_id: this.setId || null,
            })
          },

          destroyed() {
            cancelAnimationFrame(this.raf)
            this.fxBooth?.destroy()
            this.placar?.destroy()
            for (const pauta of Object.values(this.pautas || {})) pauta.destroy()
            this.padModes?.destroy()
            for (const strip of Object.values(this.loopControls || {})) strip.destroy()
            this.showTimeline.destroy()
            this.programScore.destroy()
            this.roomScore.destroy()
            this.rehearsal.destroy()
            this.outputEvents.abort()
            this.disconnectHeadphones()
            this.waveResize.disconnect()
            window.removeEventListener("resize", this.sizeWaves)
            this.waveViews.a.destroy()
            this.waveViews.b.destroy()
            this.recordMaps.a.destroy()
            this.recordMaps.b.destroy()
            window.removeEventListener("dj:midi", this.onMidi)
            window.removeEventListener("dj:pfl-sync", this.onPflSync)
            window.removeEventListener("beatgrid:playing", this.onForeignPlay)
            this.releaseKeyboard()
            this.sourceWorkspace.destroy()
            this.queueEdit.destroy()
            this.el.closest("#dj-booth")?.removeEventListener("click", this.onChorusCue)
            document.removeEventListener("click", this.onTripClick)
            this.tripDialog.removeEventListener("close", this.onTripClose)
            clearTimeout(this._toastTimer)
            // End a scratch drag in flight and drop the pad's global listener so
            // neither leaks across a LiveView reconnect.
            for (const release of this.jogDrags) release()
            if (this._padWinUp) window.removeEventListener("mouseup", this._padWinUp)
            if (window.__djEngine === this.engine) window.__djEngine = null
            this.engine.destroy()
          },

          // Ações compartilhadas entre o teclado e os botões do modo viagem.
          // Sucesso de fire/cancel vira toast nos callbacks do engine — aqui
          // só as recusas avisam.
          actFire() {
            const res = this.engine.fireHint()
            if (!res.ok) this.notice(res.reason === "no_hint" ? "sem próxima armada para disparar" : FIRE_ERRORS[res.reason] || "transição indisponível")
          },

          actPostpone(ms) {
            if (this.engine.passage()) return this.toast("A passagem segue o ponto ensaiado.")
            // No silêncio do respiro, W estende o agradecimento da pista.
            const state = this.engine.snapshot()
            if (state.breather || state.breatherTail) {
              const seconds = Math.ceil(this.engine.postponeFire(ms) / 1000)
              this.toast(state.breatherTail
                ? `Respiro de ${seconds}s ao fim da faixa`
                : `Respiro esticado — próxima em ${seconds}s`)
              return
            }
            const fp = this.engine.postponeFire(ms)
            if (fp == null) {
              this.toast("sem próxima armada para adiar")
              return
            }
            // Só toast (sem log): o repeat do teclado inundaria o histórico.
            const snap = this.engine.snapshot()
            const rem = snap.activeDeck ? fp - snap[snap.activeDeck].posMs : 0
            const total = Math.round(snap.postponeMs / 1000)
            this.toast(`⏳ adiada +${total}s${rem > 0 ? ` — dispara em ${fmt(rem)}` : ""}`)
          },

          actCancel() {
            if (this.engine.passage()) {
              this.engine.disarmPassage()
              this.toast("Passagem desarmada.")
              return
            }
            if (!this.engine.cancelTransition().ok) this.notice("nada para cancelar")
          },

          storedLoop() {
            try {
              return this.loopStorage?.getItem(SET_LOOP_KEY) !== "off"
            } catch {
              return true
            }
          },

          actAuto() {
            this._autoKeyAt = performance.now()
            this.pushEvent("toggle_auto", {})
          },

          // , and . walk a stopped deck's needle through its sung lines: the same cue
          // path as clicking a line, and the same refusal on air.
          actLyricStep(dir) {
            const target = lyricStepDeck(["a", "b"].map(d => ({
              id: d,
              lines: this.tracks[d]?.lyrics,
              audible: this.engine.decks[d].audible(),
              open: !!byId(`dj-lyrics-${d}`)?.open,
            })))
            const d = target.deck
            if (target.refusal === "none") return this.notice("Nenhum deck com letra para percorrer.")
            if (target.refusal === "on_air")
              return this.notice(`Deck ${d.toUpperCase()} no ar: a letra só posiciona um deck parado.`)
            if (target.refusal) return this.notice("Dois decks parados: abra a letra do deck que quer posicionar.")
            const line = stepLine(this.tracks[d].lyrics, needleMs(this.engine.decks[d]), dir)
            if (!line)
              return this.notice(`Deck ${d.toUpperCase()}: não há linha cantada ${dir > 0 ? "depois" : "antes"} da agulha.`)
            this.engine.cueTo(d, line.ms)
          },

          // A pílula de notificação sobre o console: um aviso por vez, some
          // sozinha — a resposta imediata dos atalhos (o log guarda a história).
          toast(msg) {
            const inTrip = byId("dj-trip")?.open
            const el = byId(inTrip ? "trip-toast" : "dj-toast")
            if (!el) return
            // A native modal is a separate top layer. Publish to its status
            // region OR the console's, never to both.
            this.clearToast(inTrip ? "dj-toast" : "trip-toast")
            el.textContent = msg
            el.dataset.show = "true"
            clearTimeout(this._toastTimer)
            this._toastTimer = setTimeout(() => {
              el.dataset.show = "false"
            }, 2800)
          },

          clearToast(id) {
            const el = byId(id)
            if (!el) return
            el.dataset.show = "false"
            if (el.textContent) el.textContent = ""
          },

          notice(msg) {
            this.log(msg)
            this.toast(msg)
          },

          log(msg) {
            const log = byId("dj-log")
            if (!log) return
            const at = new Date()
            const line = document.createElement("p")
            line.textContent =
              `${String(at.getHours()).padStart(2, "0")}:${String(at.getMinutes()).padStart(2, "0")} · ${msg}`
            log.prepend(line)
            while (log.children.length > 14) log.lastChild.remove()
          },

          armHint(hint) {
            const deck = this.engine.armHint(hint)
            if (deck === null) {
              if (this.pendingHint === hint) this.pendingHint = null
              return
            }
            if (deck === false) {
              // O deck ocioso ainda solta a cauda da transição anterior — o loop
              // de pintura tenta de novo até ele liberar.
              this.pendingHint = hint
              return
            }
            this.pendingHint = null
            this.hint = {...hint, deck}
            hint.track.launchMs = Math.round(this.engine.decks[deck].platterTime() * 1000)
            this.tracks[deck] = hint.track
            this.renderDeckStatics(deck, hint.track)
            this.loadWave(deck, hint.track)
            this.pushEvent("hint_armed", {deck, track_id: hint.track.id})
            this.log(`próxima armada no deck ${deck.toUpperCase()}: ${hint.track.title}`)
          },

          // Executa uma carga vinda do servidor; false = deck ainda audível.
          applyLoad({deck, track, autoplay, at_ms}) {
            const loaded = this.engine.loadDeck(deck, track, {autoplay, atMs: at_ms || 0})
            if (loaded === "unchanged") return true
            if (!loaded) return false
            if (this.pendingLoad?.deck === deck) this.pendingLoad = null
            if (!autoplay) {
              if (this.engine.snapshot().activeDeck === deck && !this.engine.sessionDeck() && track.id !== this.lastPlayedId) this.lastPlayedId = null
              let replaced = null
              const idle = this.engine.snapshot().activeDeck === "a" ? "b" : "a"
              const hint = this.pendingHint && deck === idle ? this.pendingHint : this.hint
              if (hint && deck === idle && (hint === this.pendingHint || hint.deck === deck)) {
                replaced = hint.track.id
                const transition = hint.transition && {...hint.transition, to_ms: null}
                this.hint = {...hint, deck, track, transition}
                if (this.pendingHint) this.engine.armHint(this.hint)
                this.pendingHint = null
              }
              this.pushEvent("deck_loaded", {deck, track_id: track.id, replaced_hint_id: replaced})
            }
            track.launchMs = at_ms ?? 0
            this.tracks[deck] = track
            this.renderDeckStatics(deck, track)
            this.loadWave(deck, track)
            this.log(`deck ${deck.toUpperCase()} ← ${track.title}`)
            return true
          },

          retryPendingLoad() {
            const pending = this.pendingLoad
            if (!pending) return
            if (pending.autoplay && pending.set_id !== this.setId) {
              this.pendingLoad = null
              return
            }
            this.applyLoad(pending)
          },

          clearDeckStatics(d) {
            byId(`dj-opening-${d}`).hidden = true
            this.loopControls[d].loaded(false)
            byId(`dj-markcue-${d}`).disabled = true
            this.setVinyl(d, null)
            const marks = byId(`dj-marks-${d}`)
            if (marks) marks.innerHTML = ""
            for (let n = 1; n <= HOT_CUE_PADS; n++) {
              const pad = byId(`dj-pad-${d}-${n}`)
              const lab = byId(`dj-padlab-${d}-${n}`)
              if (pad) {
                pad.disabled = true
                delete pad.dataset.ms
                pad.title = `Hot cue ${n}`
                pad.style.borderColor = ""
                pad.style.color = ""
              }
              if (lab) lab.textContent = "—"
            }
            const bpmEl = byId(`dj-jogbpm-${d}`)
            if (bpmEl) bpmEl.textContent = ""
          },

          // Decodifica e guarda o envelope de picos; se o deck trocar de faixa
          // no meio, o resultado é descartado (o cache fica para a volta).
          loadWave(deck, track) {
            const source = this.engine.decks[deck]
            const load = source.loadToken
            const current = () => source.loadToken === load && this.tracks[deck]?.id === track.id
            this.waves[deck] = null
            loadPeaks(track.id, track.src, this.engine.ctx)
              .then((entry) => {
                if (current()) this.waves[deck] = entry
              })
              .catch(error => {
                if (error.name === "AbortError" || !current()) return
                this.waves[deck] = {failed: true}
                this.log(`sem forma de onda para ${track.title}`)
              })
          },

          paintWaves() {
            // O ponto de disparo do AUTO entra na onda do deck ATIVO — dá pra
            // VER o corte chegando, não só o countdown.
            const snap = this.engine.snapshot()
            this.showTimeline.paint(snap)
            // Only the scrolling canvas disappears. Keep the overview and lyric
            // navigation on the live platter even while the desk is covered.
            const showWave = !document.hidden && !this.tripDialog.open && !this.sourceWorkspace.inSources()
            const fireMs = showWave && snap.auto ? this.engine.firePointMs() : null
            const lyricsBand = showWave && ["a", "b"].some(d => this.tracks[d]?.lyrics?.length)
            for (const d of ["a", "b"]) {
              const deck = this.engine.decks[d]
              const track = this.tracks[d]
              const markers = track?.visibleMarkers ?? track?.markers
              const wave = this.waves[d]
              const failed = wave && wave.failed
              // Follow the scratch read-head so the wave scrolls WITH the scratch
              // (the media clock is frozen while scratching — the wave looked stuck).
              const scratchS = this.engine.scratchPosSec(d)
              const position = scratchS ?? deck.platterTime()
              this.recordMaps[d].paint(wave, position)
              if (showWave) this.waveViews[d].draw({
                entry: failed ? null : wave,
                posS: position,
                playing: deck.audible() || scratchS != null,
                accent: ACCENTS[d],
                windowS: waveWindow(deck),
                bpm: deck.bpm,
                gridPhaseMs: gridPhase(track),
                launchMs: track?.opening ? track.launchMs : null,
                reviewMs: track?.opening?.confidence === "review" ? track.opening.suggested_ms : null,
                markers,
                lyrics: track?.lyrics,
                lyricsBand,
                ...this.fxBooth?.wave(d, position * 1000, failed ? null : wave),
                loop: this.engine.loopState(d),
                fireMs: d === snap.activeDeck ? fireMs : null,
                label:
                  track && failed
                    ? `sem forma de onda para ${track.title}`
                    : track
                      ? `decodificando ${track.title}…`
                      : "",
              })
              // Holding Cue to audition a line is not going on air: keep the list open.
              this.followLyrics(d, position, deck.audible() && deck.cueState !== "preview")
            }
          },

          // The lyric list is a stopped-deck tool: it marks the line under the needle,
          // keeps it in view, and folds away when the deck goes on air so it never
          // covers the countdown. LiveView patches drop aria-current, so read the DOM.
          followLyrics(d, posS, audible) {
            const list = byId(`dj-lyrics-${d}`)
            this.wasAudible ||= {}
            const started = audible && !this.wasAudible[d]
            this.wasAudible[d] = audible
            if (!list) return
            if (started && list.open) {
              if (list.contains(document.activeElement)) list.querySelector("summary").focus({preventScroll: true})
              foldLyrics(list)
              markLyricsToggle(list)
              this.log(`Deck ${d.toUpperCase()} no ar: letra recolhida.`)
            }
            if (!list.open) return
            const ms = posS * 1000
            let current = null
            for (const line of list.querySelectorAll("[data-lyric-ms]")) {
              if (Number(line.dataset.lyricMs) > ms) break
              current = line
            }
            const marked = list.querySelector("[aria-current]")
            if (marked === current) return
            marked?.removeAttribute("aria-current")
            if (!current) return
            current.setAttribute("aria-current", "true")
            followLyricRow(current, marked)
          },

          // Keyboard E / S / R (booth_keyboard.js): one-click effects, Shift for the other deck.
          actThrow(kind, other) {
            this.fxBooth?.key(kind, other)
          },

          // Keyboard N: Auto's next effect on that deck leaves the roteiro, or comes back.
          actSkipFx(other) {
            if (this.fxBooth) this.pautas?.[this.fxBooth.keyDeck(other)].skipNext()
          },

          // The spinning vinyl label: album art if present, else initials on the
          // track's stable gradient (matching every other cover in the app).
          setVinyl(d, track) {
            const face = byId(`dj-vinyl-face-${d}`)
            const img = byId(`dj-vinyl-img-${d}`)
            if (!face || !img) return
            if (!track) {
              face.textContent = ""
              face.style.background = "linear-gradient(135deg,#1a1c24,#0e0f15)"
              img.removeAttribute("src")
              img.style.display = "none"
              return
            }
            face.textContent = track.initials || "♪"
            if (track.art_a && track.art_b) {
              face.style.background = `linear-gradient(135deg,${track.art_a},${track.art_b})`
            }
            if (track.cover) {
              img.onerror = () => (img.style.display = "none") // fall back to initials
              img.src = track.cover
              img.style.display = "block"
            } else {
              img.removeAttribute("src")
              img.style.display = "none"
            }
          },

          renderDeckStatics(d, track) {
            this.loopControls[d].loaded(true)
            byId(`dj-markcue-${d}`).disabled = false
            this.setVinyl(d, track)
            this.renderMarkers(d, track)
            const bpmEl = byId(`dj-jogbpm-${d}`)
            if (bpmEl) bpmEl.textContent = track.bpm ? `${Math.round(track.bpm)}` : ""
            const pitch = byId(`dj-pitch-${d}`)
            if (pitch) pitch.value = 50
            const plab = byId(`dj-pitchlab-${d}`)
            if (plab) plab.textContent = "0.0%"
          },

          renderMarkers(d, track) {
            const link = byId(`dj-opening-${d}`)
            const point = track.opening
            // Hide superseded analysis on both waveforms, keeping the actual cues intact.
            track.visibleMarkers = point
              ? (track.markers || []).filter(m => m.type !== "intro" || m.source !== "auto" ||
                  (point.confidence === "review" && m.ms === point.suggested_ms))
              : (track.markers || [])
            link.hidden = !point
            if (point) {
              const planned = track.launchMs !== point.start_ms
              const seconds = (track.launchMs / 1000).toLocaleString("pt-BR")
              link.textContent = planned ? `Entrada · ${seconds} s` : point.summary
              link.title = (planned ? "Ponto desta carga." : point.description) + " Ajustar entrada na ficha."
              link.href = `/track/${track.recording_id || track.id}#track-markers`
              link.dataset.review = String(!planned && point.confidence === "review")
            }
            const marks = byId(`dj-marks-${d}`)
            const duration = this.engine.decks[d].el.duration
            const dur = Number.isFinite(duration) ? duration * 1000 : 0
            const COLORS = {cue: "#ffb020", intro: "#5ad1a0", outro: "#ff5d6c", vocal: "#a594f5"}
            if (marks) {
              marks.innerHTML = ""
              if (point && dur && track.launchMs > 0 && track.launchMs < dur) {
                const head = document.createElement("div")
                head.className = "dj-opening-region"
                head.style.width = (track.launchMs / dur * 100) + "%"
                marks.appendChild(head)
              }
              track.visibleMarkers.forEach((m) => {
                if (!dur || m.ms < 0 || m.ms >= dur) return
                const tick = document.createElement("div")
                tick.style.cssText =
                  `position:absolute;top:0;bottom:0;left:${(m.ms / dur) * 100}%;` +
                  `width:2px;background:${COLORS[m.type] || COLORS.cue}`
                if (m.type === "intro" && point?.confidence === "review" && m.ms === point.suggested_ms) {
                  tick.style.background = "none"
                  tick.style.borderLeft = "2px dashed var(--amber)"
                }
                marks.appendChild(tick)
              })
              // Where the voice is: each sung span as a faint bar under the cue ticks.
              for (const {fromMs, toMs} of lineSpans(track.lyrics, dur)) {
                if (!dur || fromMs < 0 || fromMs >= dur) continue
                const tick = document.createElement("div")
                tick.style.cssText =
                  `position:absolute;bottom:0;height:3px;left:${(fromMs / dur) * 100}%;` +
                  `width:max(1px, ${((toMs - fromMs) / dur) * 100}%);background:var(--color-ink-faint)`
                marks.appendChild(tick)
              }
            }
            const pads = hotCues(track.markers, dur)
            for (let n = 1; n <= HOT_CUE_PADS; n++) {
              const pad = byId(`dj-pad-${d}-${n}`)
              const lab = byId(`dj-padlab-${d}-${n}`)
              if (!pad || !lab) continue
              const m = pads[n - 1]
              if (m) {
                pad.disabled = false
                pad.dataset.ms = m.ms
                pad.style.borderColor = "#ffb02055"
                pad.style.color = "#ffb020"
                lab.textContent = m.label || fmt(m.ms)
                pad.title = `Hot cue ${n} · ${lab.textContent}`
              } else {
                pad.disabled = true
                delete pad.dataset.ms
                pad.title = `Hot cue ${n}`
                pad.style.borderColor = ""
                pad.style.color = ""
                lab.textContent = "—"
              }
            }
          },

          disconnectHeadphones(keepChoice = false) {
            if (!keepChoice) this.confirmedHeadphone = null
            this.rehearsal?.stop()
            this.cueRouteVersion++
            this.cueAudio.pause()
            this.cueAudio.srcObject = null
          },

          checkHeadphoneOutput(mainId) {
            const select = byId("dj-cue-device")
            if (!select.value || separateOutputs(mainId, select.value, this.audioOutputs)) return true
            this.disconnectHeadphones()
            select.value = ""
            this.log("Fone avulso desligado. Escolha duas saídas de áudio distintas e identificadas.")
            return false
          },

          routeHeadphones(select) {
            if (this.roomOutput?.missing) return
            const main = this.engine.ctx.sinkId
            let device = headphoneOutput(main, select.value, this.audioOutputs)
            if (select.value && !device) {
              device = headphoneOutput(main, this.confirmedHeadphone, this.audioOutputs)
              select.value = device || ""
              this.notice("Escolha o fone pelo nome, em uma saída separada da pista.")
              if (device && !this.cueAudio.paused && this.cueAudio.srcObject && this.cueAudio.sinkId === device) return
            }
            this.disconnectHeadphones(Boolean(device))
            if (!device || this.movingOutput || this.cueModeNow === "quad") return
            select.value = device
            const version = this.cueRouteVersion
            // Drivers may finish a sink switch after a second selection. Switch
            // in order, with the cue bus muted until the latest sink is ready.
            this.cueRouting = (this.cueRouting || Promise.resolve()).then(async () => {
              if (version !== this.cueRouteVersion) return
              const allowed = id => version === this.cueRouteVersion && !this.movingOutput && !this.roomOutput?.missing &&
                this.cueModeNow !== "quad" && separateOutputs(this.engine.ctx.sinkId, id, this.audioOutputs)
              const actual = await activateHeadphones(
                this.cueAudio, this.engine.cueStream(), device, this.confirmedHeadphone, allowed
              )
              if (version !== this.cueRouteVersion) return
              this.confirmedHeadphone = actual
              select.value = actual || ""
              if (actual === device) this.log("fone ativo na saída escolhida")
              else if (actual) this.notice("A troca falhou. O fone voltou à saída anterior.")
              else this.notice("Não foi possível ativar a saída do fone.")
            })
          },

          wireCue(deck) {
            const button = byId(`dj-cue-${deck}`)
            let down = false
            const press = () => {
              if (!down) this.engine.cueButton(deck, true)
              down = true
            }
            const release = () => {
              if (down) this.engine.cueButton(deck, false)
              down = false
            }
            button.addEventListener("pointerdown", (e) => {
              if (e.button !== 0) return
              // WebKit blurs a keyboard-focused button on mouse down, releasing Cue immediately.
              if (document.activeElement === button) e.preventDefault()
              button.setPointerCapture(e.pointerId)
              press()
            })
            button.addEventListener("pointerup", release)
            button.addEventListener("pointercancel", release)
            button.addEventListener("lostpointercapture", release)
            button.addEventListener("keydown", (e) => {
              if (e.key !== " " && e.key !== "Enter") return
              e.preventDefault()
              if (!e.repeat) press()
            })
            button.addEventListener("keyup", (e) => {
              if (e.key !== " " && e.key !== "Enter") return
              e.preventDefault()
              release()
            })
            button.addEventListener("blur", release)
            button.addEventListener("click", (e) => {
              if (e.detail === 0) { press(); release() }
            })
          },

          applyPitch(d, v, midiStep = 0) {
            // v ∈ [0,1] → rate ∈ [0.80, 1.20] = ±20% (bem lento a bem rápido).
            const rate = 0.8 + v * 0.4
            this.engine.setRate(d, rate, midiStep * 0.4)
            const lab = byId(`dj-pitchlab-${d}`)
            if (lab) lab.textContent = `${((this.engine.decks[d].baseRate - 1) * 100).toFixed(1)}%`
          },

          applySync(d) {
            const deck = this.engine.decks[d]
            const other = this.engine.decks[d === "a" ? "b" : "a"]
            const matched = this.engine.sync(d)
            if (!(deck.bpm > 0 && other.bpm > 0)) {
              this.notice("O SYNC precisa de uma faixa com BPM em cada deck.")
              return
            }
            const message = syncFeedback(deck, other, matched)
            if (matched) this.log(message)
            else this.notice(message)
          },

          setMeter(id, level) {
            const el = byId(id)
            if (el) el.style.height = `${Math.min(Math.round(level * 140), 100)}%`
          },

          paintDeck(d) {
            const deck = this.engine.decks[d]
            const track = this.tracks[d]
            const dur = deck.el.duration
              ? deck.el.duration * 1000
              : (track && track.duration_ms) || 0
            const scratchPosition = this.engine.scratchPosSec(d)
            paintDeckStatus(this.mediaReadouts[d], deck, scratchPosition)
            paintPitchWait(this.pitchWaitLabels[d], deck)
            const posS = scratchPosition ?? deck.platterTime()
            const pos = posS * 1000
            const elapsed = byId(`dj-el-${d}`)
            const rem = byId(`dj-rem-${d}`)
            paintText(elapsed, fmt(pos))
            paintText(rem, `−${fmt(Math.max(dur - pos, 0))}`)
            // BPM efetivo AO VIVO (muda com pitch/sync/bend) + o alvo do outro
            // deck, para casar tempos na mão vendo os dois números.
            const bpmEl = byId(`dj-jogbpm-${d}`)
            if (bpmEl && track && track.bpm) {
              paintText(bpmEl, (track.bpm * deck.playbackRate).toFixed(1))
            }
            const target = byId(`dj-target-${d}`)
            if (target) paintTempoTarget(target, deck, this.engine.decks[d === "a" ? "b" : "a"])
            this.fxBooth?.paint(d, pos)
            this.loopControls?.[d].paint(pos)
            this.pautas?.[d].paint(pos)
            const ring = byId(`dj-jogring-${d}`)
            if (ring) {
              const deg = dur ? (pos / dur) * 360 : 0
              ring.style.background =
                `conic-gradient(${ACCENTS[d]} ${deg}deg, rgba(255,255,255,.06) 0deg)`
            }
            // The vinyl label spins with the audio: the media position when
            // playing, the scratch read-head when scratching (so the disquinho
            // turns back and forth WITH the scratch, as one thing). ~1.8 s/rev.
            const vinyl = byId(`dj-vinyl-${d}`)
            if (vinyl && !this.reducedMotion.matches) {
              const deg = ((posS / 1.8) * 360) % 360
              vinyl.style.transform = `translate(-50%,-50%) rotate(${deg}deg)`
            }
            const cue = byId(`dj-cue-${d}`)
            const held = String(!!deck.cueState)
            if (cue.ariaPressed !== held) cue.ariaPressed = held
            // Play latches a Cue preview. Pause only becomes available after that handoff.
            const play = byId(`dj-play-${d}`)
            const playing = deck.audible() && deck.cueState !== "preview"
            if (play.ariaPressed !== String(playing)) {
              play.ariaPressed = String(playing)
              const icon = byId(`dj-playicon-${d}`)
              icon.classList.toggle("hero-play-solid", !playing)
              icon.classList.toggle("hero-pause-solid", playing)
            }
            // O pitch na tela segue o baseRate real — SYNC (botão, MIDI ou o
            // auto-sync do xfade/grave) nunca mais deixa o fader mentindo.
            const pitchLab = byId(`dj-pitchlab-${d}`)
            paintText(pitchLab, `${((deck.baseRate - 1) * 100).toFixed(1)}%`)
            const pitchEl = byId(`dj-pitch-${d}`)
            const position = ((deck.baseRate - 0.8) / 0.4) * 100
            if (pitchEl && Math.abs(pitchEl.valueAsNumber - position) > 0.125) pitchEl.value = position
          },

          // UI mirror of the manual-fire palette: which direction a click would
          // take (crossfader decides "no ar"), and whether firing makes sense.
          paintTransitions() {
            const from = this.engine.audibleDeck()
            const to = from ? (from === "a" ? "b" : "a") : null
            const ready = !!(from && this.tracks[to])
            const chip = byId("dj-tdir")
            const label = ready ? `${from.toUpperCase()} ▸ ${to.toUpperCase()}`
              : from ? `Carregue ${to.toUpperCase()}` : "Dê play"
            if (chip && chip.textContent !== label) {
              chip.textContent = label
              chip.style.color = ready ? ACCENTS[from] : ""
              chip.previousElementSibling.hidden = !ready
            }
            const disabled = !ready || !!this.engine.passage()
            for (const btn of this.fireBtns || []) {
              if (btn.disabled !== disabled) btn.disabled = disabled
            }
            markPlanned(this.fireBtns || [], this.hint?.transition?.type)
          },

          // O mesmo texto vale pro card do mixer e pro overlay da viagem.
          paintCountdown(snapshot) {
            const {text, color, label, time} = this.countdownState(snapshot)
            const clock = byId("dj-passage-clock")
            if (clock.hidden !== !time) clock.hidden = !time
            if (time) {
              const arrival = byId("dj-passage-arrival")
              if (arrival.textContent) arrival.textContent = ""
              if (clock.firstElementChild.textContent !== label) clock.firstElementChild.textContent = label
              if (clock.lastElementChild.textContent !== time) clock.lastElementChild.textContent = time
            }
            for (const id of ["dj-countdown", "trip-countdown"]) {
              const el = byId(id)
              if (el) {
                if (el.textContent !== text) el.textContent = text
                el.style.color = color
              }
            }
          },

          countdownState(snapshot) {
            const hint = this.hint
            const passage = this.engine.passage()
            if (passage) {
              if (this.roomOutput?.missing) return {text: "Passagem guardada · escolha a saída da pista", color: ""}
              const clock = passageClock(passage, this.engine.decks[passage.pair.from], this.engine.ctx.state)
              return {...clock, color: ""}
            }
            const snap = snapshot || this.engine.snapshot()
            // O silêncio do agradecimento vem ANTES de tudo: não há hint nem
            // deck tocando aqui — e é exatamente isso que a tela deve dizer.
            if (snap.waitingForNext || (snap.breather?.remainingMs === 0 && !snap.hintReady)) {
              return {text: "Carregando a próxima faixa…", color: "#ffb020"}
            }
            if (snap.breatherTail) return {text: "Fim da faixa · respiro a seguir", color: "#ffb020"}
            if (snap.breather) {
              const s = Math.ceil(snap.breather.remainingMs / 1000)
              return {text: `Respiro · próxima em ${s}s`, color: "#ffb020"}
            }
            const active = snap.activeDeck
            if (!hint || !active || !snap[active].playing) return {text: "—", color: ""}
            if (!snap.auto) return {text: "manual", color: ""}
            // Entrada SEQ: não há blend planejado — a faixa toca até o fim e
            // corta. Dizer QUANDO, em vez de um "—" mudo.
            if (!hint.transition) {
              const left = listeningMs(this.engine.decks[active], snap[active].durMs - snap[active].posMs)
              return {
                text: left > 0 ? `Corte no fim em ${countdownTime(left)}` : "Corte no fim",
                color: left <= 10_000 ? "#ffb020" : "",
              }
            }
            // O deck da próxima ainda não está pronto: o AUTO não vai disparar
            // o blend — avisar em vez de prometer um countdown que não vale.
            if (!snap.hintReady) return {text: "Carregando o outro deck…", color: "#ffb020"}
            // A verdade do ENGINE (re-clamp + adiamentos), não o número do
            // servidor — os dois divergem em arquivos com duração VBR mentirosa.
            const fireMs = this.engine.firePointMs()
            if (!Number.isFinite(fireMs)) return {text: "Aguardando o fim", color: ""}
            const remaining = listeningMs(this.engine.decks[active], fireMs - snap[active].posMs)
            // Fronteira de respiro: a música vai até o FIM e a pista agradece —
            // o countdown avisa o caráter da chegada, não só o quando.
            if (hint.transition["breather"]) {
              return {
                text: remaining > 0 ? `Respiro em ${countdownTime(remaining)}` : "Respiro",
                color: "#ffb020",
              }
            }
            return {
              text: remaining > 0 ? `em ${countdownTime(remaining)}` : "agora",
              color: remaining <= 10_000 ? "#ff5d6c" : remaining <= 30_000 ? "#ffb020" : "",
            }
          },

          paintTrip() {
            const trip = byId("dj-trip")
            if (!trip?.open) return
            const snap = this.engine.snapshot()
            const active = snap.activeDeck
            const track = active && this.tracks[active]
            const next = this.hint && this.hint.track
            const candidates = [this.tracks.a, this.tracks.b, next]
            this.setTripText("trip-transport-label", tripTransportLabel(snap, active && this.engine.decks[active]))
            this.setTripText("trip-title", track ? track.title : "—")
            this.setTripText("trip-artist", (track && track.artist) || "")
            this.setTripText("trip-version", tripVersionPath(track, candidates))
            this.setTripText(
              "trip-pos",
              active && snap[active].durMs
                ? `${fmt(snap[active].posMs)} / ${fmt(snap[active].durMs)}`
                : ""
            )
            this.setTripText("trip-next", next ? next.title : "Sem próxima armada")
            this.setTripText("trip-next-artist", (next && next.artist) || "")
            this.setTripText("trip-next-version", tripVersionPath(next, candidates))
            this.setTripText("trip-next-transition", tripTransitionLabel(this.hint))
            const auto = byId("trip-auto")
            if (auto) {
              const text = snap.auto ? "AUTO: ligado" : "AUTO: desligado"
              if (auto.textContent !== text) auto.textContent = text
              auto.style.color = snap.auto ? "#ffb020" : ""
            }
          },

          // textContent num rAF: só escreve quando muda (evita relayout à toa).
          setTripText(id, text) {
            const el = byId(id)
            if (el && el.textContent !== text) el.textContent = text
          },

          applyMidi(a) {
            switch (a.type) {
              case "play":
                if (a.pressed) this.engine.playPause(a.deck)
                break
              case "cue":
                this.engine.cueButton(a.deck, a.pressed)
                break
              case "sync":
                if (a.pressed) this.applySync(a.deck)
                break
              case "pitch":
                this.applyPitch(a.deck, a.value, 1 / 126)
                break
              case "level": {
                // Volume saiu dos knobs de level (fica no talo; a mixagem é no
                // crossfader). No foco Efeitos eles viram FX do deck focado:
                // level A → Filtro, level B → Eco. Fora dele, inertes.
                if (this.focus.section === "efeitos") {
                  const map = FX_DECK[this.focus.deck]
                  this.applyFxKnob(a.deck === "a" ? map.filtro : map.eco, a.value)
                }
                break
              }
              case "crossfader":
                this.engine.setCrossfader(a.value, 1 / 127)
                break
              case "master_gain":
                this.engine.setMasterLevel(a.value * 1.2)
                break
              case "pfl":
                if (a.pressed) this.engine.togglePfl(a.deck)
                break
              case "cue_gain":
                this.applyCueKnob(a.value)
                break
              case "hotcue": {
                if (!a.pressed) break
                const pad = byId(`dj-pad-${a.deck}-${a.index}`)
                if (pad && pad.dataset.ms) this.engine.cueTo(a.deck, Number(pad.dataset.ms))
                break
              }
              case "autoloop":
                if (a.pressed) this.engine.beatLoop(a.deck, [1, 2, 4, 8][a.index - 1])
                break
              case "focus":
                // Pads SAMPLER: 1 Biblioteca · 2 Fila · 3 Efeitos · 4 Transições.
                if (a.pressed) {
                  const target = [
                    ["lista", "biblioteca"],
                    ["lista", "fila"],
                    ["efeitos", null],
                    ["transicoes", null],
                  ][a.index - 1]
                  if (target) this.setFocusSection(target[0], target[1])
                }
                break
              case "jog_touch":
                this.engine.jogTouch(a.deck, a.pressed, a.inputTime)
                break
              case "jog_turn":
                this.engine.jogTurn(a.deck, a.delta, a.inputTime)
                break
              case "browse":
                if (a.delta === 0) break
                this.revealControllerShelf(this.focus.section)
                if (this.focus.section === "lista") this.moveCursor(a.delta)
                else this.moveFocus(a.delta)
                break
              case "browse_press":
                // Ação do foco: na lista alterna Fila ↔ Biblioteca; nos efeitos
                // alterna/zera o item; nas transições DISPARA a focada.
                if (a.pressed) {
                  if (this.focus.section === "lista") this.revealControllerShelf("lista")
                  this.focusAction()
                }
                break
              case "load_a":
                if (a.pressed) this.loadCursor("a")
                break
              case "load_b":
                if (a.pressed) this.loadCursor("b")
                break
            }
          },

          // ── knobs giratórios (filtro/eco por deck + punch) ─────────────────
          // O range escondido é o modelo; arraste vertical / roda / duplo clique
          // mudam o .value e disparam "input" (o listener existente chama o
          // engine; o render redesenha). Mudanças programáticas (foco/cue/reset)
          // chamam renderKnobById para redesenhar sem re-disparar o engine.
          initKnobs() {
            for (const knob of this.el.querySelectorAll("[data-knob]")) {
              const input = knob.querySelector(".dj-knob-native")
              if (!input) continue
              const span = () => Number(input.max) - Number(input.min)
              const commit = (v) => {
                const nv = Math.max(Number(input.min), Math.min(Number(input.max), Math.round(v)))
                if (String(nv) !== input.value) {
                  input.value = nv
                  input.dispatchEvent(new Event("input", {bubbles: true}))
                }
              }
              input.addEventListener("input", () => this.renderKnob(knob, input))
              let pointer = null, startY = 0, startVal = 0
              input.addEventListener("pointerdown", (e) => {
                if (e.button !== 0 || pointer !== null) return
                input.setPointerCapture(e.pointerId)
                pointer = e.pointerId
                startY = e.clientY
                startVal = Number(input.value)
                e.preventDefault()
              })
              input.addEventListener("pointermove", (e) => {
                if (e.pointerId === pointer) commit(startVal + ((startY - e.clientY) / 150) * span())
              })
              const release = (e) => {
                if (e.pointerId === pointer) pointer = null
              }
              for (const type of ["pointerup", "pointercancel", "lostpointercapture"]) {
                input.addEventListener(type, release)
              }
              input.addEventListener(
                "wheel",
                (e) => {
                  e.preventDefault()
                  commit(Number(input.value) + (e.deltaY < 0 ? 1 : -1) * (span() / 40))
                },
                {passive: false}
              )
              input.addEventListener("dblclick", () => {
                const bip = knob.dataset.bipolar === "true"
                commit(bip ? (Number(input.min) + Number(input.max)) / 2 : Number(input.min))
              })
              if (input.getAttribute("aria-keyshortcuts") === "0") {
                input.addEventListener("keydown", e => {
                  if (e.key !== "0" || e.ctrlKey || e.altKey || e.metaKey || e.shiftKey) return
                  e.preventDefault()
                  e.stopPropagation()
                  commit(0)
                })
              }
              this.renderKnob(knob, input)
            }
          },

          renderKnob(knob, input) {
            input = input || knob.querySelector(".dj-knob-native")
            if (!input) return
            const min = Number(input.min), max = Number(input.max), val = Number(input.value)
            const t = max > min ? (val - min) / (max - min) : 0
            const sweep = 270
            const accent = knob.dataset.accent || "#8b7bf0"
            const track = "rgba(255,255,255,.08)"
            const face = knob.querySelector(".dj-knob-face")
            const rotor = knob.querySelector(".dj-knob-rotor")
            const num = knob.querySelector(".dj-knob-num")
            if (face && knob.dataset.bipolar === "true") {
              const c = sweep / 2, v = t * sweep
              const lo = Math.min(c, v), hi = Math.max(c, v)
              face.style.background = `conic-gradient(from -135deg, ${track} 0deg ${lo}deg, ${accent} ${lo}deg ${hi}deg, ${track} ${hi}deg ${sweep}deg, transparent ${sweep}deg)`
            } else if (face) {
              const v = t * sweep
              face.style.background = `conic-gradient(from -135deg, ${accent} 0deg ${v}deg, ${track} ${v}deg ${sweep}deg, transparent ${sweep}deg)`
            }
            if (rotor) rotor.style.transform = `rotate(${-135 + t * sweep}deg)`
            if (num) num.textContent = `${val}${knob.dataset.unit || ""}`
            const response = input.getAttribute("aria-controls")
            if (response) paintFilter(input, byId(response))
          },

          renderKnobById(id) {
            const input = byId(id)
            const knob = input && input.closest("[data-knob]")
            if (knob) this.renderKnob(knob, input)
          },

          // ── scratch: drag the on-screen platter (mouse = touch), or hold the
          // panel pad to auto-scratch the idle deck; speed bar + crossfader ride ──
          scratchTarget() {
            const air = this.engine.audibleDeck && this.engine.audibleDeck()
            if (air) return air === "a" ? "b" : "a"
            if (this.engine.decks.b.trackId != null) return "b"
            if (this.engine.decks.a.trackId != null) return "a"
            return "b"
          },

          wireScratchPanel() {
            for (const btn of document.querySelectorAll("[data-dj-scratch-pat]")) {
              btn.addEventListener("click", () => {
                this.scratchPattern = btn.dataset.djScratchPat
                for (const b of document.querySelectorAll("[data-dj-scratch-pat]")) {
                  b.dataset.on = b === btn ? "true" : "false"
                }
              })
            }
            const rate = byId("dj-scratch-rate")
            if (rate) {
              rate.addEventListener("input", (e) => {
                const r = Number(e.target.value)
                const cycles = ["½", "1", "2", "4"][r - 1]
                byId("dj-scratch-division").value = cycles
                rate.setAttribute("aria-valuetext", `${cycles} ${r <= 2 ? "ciclo" : "ciclos"} por batida`)
                this.engine.setAutoScratchRate("a", r)
                this.engine.setAutoScratchRate("b", r)
              })
            }
            const pad = byId("dj-scratch-pad")
            if (pad) {
              const start = (e) => {
                e.preventDefault()
                if (pad.dataset.on === "true") return
                this.engine.resume()
                const d = this.scratchTarget()
                const res = this.engine.startAutoScratch(d, this.scratchPattern)
                if (!res.ok) {
                  const why = {empty: "deck sem faixa", not_ready: "aguarde a faixa carregar", held: "solte o prato primeiro"}[res.reason]
                  this.log(`scratch: ${why || "indisponível"}`)
                  return
                }
                this.scratchDeck = d
                pad.dataset.on = "true"
              }
              const end = () => {
                if (pad.dataset.on !== "true") return
                pad.dataset.on = "false"
                if (this.scratchDeck) this.engine.stopAutoScratch(this.scratchDeck)
                this.scratchDeck = null
              }
              pad.addEventListener("mousedown", start)
              window.addEventListener("mouseup", end)
              this._padWinUp = end // removed in destroyed() so it doesn't pile up
            }
            const sx = byId("dj-scratch-xfader")
            if (sx) {
              sx.addEventListener("input", (e) => this.engine.setCrossfader(Number(e.target.value) / 100))
              sx.addEventListener("pointerup", (e) => e.target.blur())
            }
          },

          paintScratchTarget() {
            const el = byId("dj-scratch-target")
            if (!el) return
            const d = this.scratchTarget()
            paintText(el, this.engine.decks[d].trackId != null ? `Deck ${d.toUpperCase()}` : "—")
          },

          moveCursor(delta) {
            if (this.railTab === "biblioteca" && !libraryReady()) return this.clearCursor()
            const rows = this.entryRows()
            if (!rows.length || !delta) return
            const index = rows.findIndex(row => row.dataset.trackId === this.cursorTrackId)
            const next = Math.min(Math.max(index + delta, 0), rows.length - 1)
            const row = rows[next]
            if (index === next && this.railTab === "biblioteca") {
              const resume = () => {
                if (this.pendingBrowse !== resume) return
                this.pendingBrowse = null
                if (row.isConnected && row.dataset.trackId === this.cursorTrackId) this.moveCursor(delta)
              }
              if (row.parentElement.requestLibraryPage?.(delta > 0, resume)) {
                this.pendingBrowse = resume
                return
              }
            }
            this.pendingBrowse = null
            this.cursorTrackId = row.dataset.trackId
            this.applyCursorOutline(rows)
            row.scrollIntoView({block: "nearest"})
          },

          entryRows() {
            const library = this.railTab === "biblioteca"
            const scope = byId(library ? "dj-lib-list" : "dj-queue-list")
            // The old rows can still be mounted while a new search is debouncing.
            if (!scope || (library && scope.dataset.query !== byId("dj-lib-query")?.value)) return []
            return Array.from(scope.querySelectorAll("[data-dj-entry]"))
          },

          applyCursorOutline(rows) {
            for (const row of rows) {
              row.style.outline = row.dataset.trackId === this.cursorTrackId ? "1px solid #ffb020" : ""
            }
          },

          clearCursor() {
            this.pendingBrowse = null
            this.cursorTrackId = null
            for (const row of document.querySelectorAll("[data-dj-entry]")) row.style.outline = ""
          },

          selectRail(tab) {
            if (tab !== this.railTab) this.clearCursor()
            this.railTab = tab
            this.requestedRail = tab
            this.pushEvent("rail_tab", {tab})
          },

          updated() {
            this.fxBooth?.refreshSet()
            const tab = this.el.dataset.railTab
            if (this.requestedRail === tab) this.requestedRail = null
            if (!this.requestedRail && tab !== this.railTab) {
              this.railTab = tab
              this.clearCursor()
            }
            const rows = this.entryRows()
            if (!rows.some(row => row.dataset.trackId === this.cursorTrackId)) this.cursorTrackId = null
            this.applyCursorOutline(rows)
          },

          loadCursor(deck) {
            if (this.railTab === "biblioteca" && !libraryReady()) {
              return this.notice("Aguarde a biblioteca atualizar e escolha a faixa antes do LOAD.")
            }
            const row = this.entryRows().find(r => r.dataset.trackId === this.cursorTrackId)
            // A track found only by its lyrics loads parked on the verse its row shows;
            // one found by its title loads at the start, as the DJ asked for the song.
            if (!row || this.pendingBrowse || (this.railTab === "biblioteca" && !row.getClientRects().length)) {
              return this.notice("Gire o browse para escolher uma faixa antes do LOAD.")
            }
            this.pushEvent("load_deck", {deck, track_id: row.dataset.trackId, at_ms: row.dataset.lyricMs})
          },

          // ── foco de seção (controladora sem trackpad) ──────────────────────

          // Os elementos destacados pelo foco atual: no Efeitos são os três
          // knobs (Filtro/Eco/Tom) do deck focado; nas Transições, os botões.
          focusRing() {
            if (this.focus.section === "efeitos") {
              const map = FX_DECK[this.focus.deck]
              return [map.filtro, map.eco, map.tom].map(byId).filter(Boolean)
            }
            if (this.focus.section === "transicoes") return this.fireBtns || []
            return []
          },

          // On a short desktop the sources and tools move to a collapsed
          // shelf. Reveal it before controller navigation, without taking
          // the keyboard focus from the DJ or opening it on transport events.
          revealControllerShelf(section) {
            if (section === "efeitos" || section === "transicoes") this.sourceWorkspace.showDesk()
            if (section !== "lista" && section !== "transicoes") return
            const toggle = byId("dj-workspace-expand")
            if (!toggle?.getClientRects().length) return
            toggle.setAttribute("aria-expanded", "true")
            if (section === "transicoes") byId("dj-details-trans").open = true
          },

          setFocusSection(name, railTab) {
            this.revealControllerShelf(name)
            this.clearFocusOutline()
            // Saindo da lista para efeitos/transições não há rail_tab nem patch do
            // servidor para limpar o cursor — apaga a marca das linhas na mão.
            if (name !== "lista") {
              this.clearCursor()
            }
            this.focus = {section: name, index: 0, deck: this.focus.deck || "a"}
            if (railTab) this.selectRail(railTab)
            // Efeitos agora moram nos decks (knobs sempre visíveis); só as
            // transições ainda ficam num <details> que pode estar fechado.
            if (name === "transicoes") {
              const d = byId("dj-details-trans")
              if (d) d.open = true
            }
            this.applyFocusOutline()
            const how =
              name === "efeitos"
                ? `deck ${this.focus.deck.toUpperCase()} — browse troca A↔B, os knobs de level viram Filtro/Eco/Tom`
                : "browse navega, cue level ajusta"
            const label = {
              lista: railTab === "biblioteca" ? "Biblioteca" : "Fila do set",
              efeitos: "Efeitos",
              transicoes: "Transições",
            }[name]
            this.log(`foco: ${label} — ${how}`)
          },

          moveFocus(delta) {
            // Efeitos: o browse escolhe o DECK (esquerda A, direita B) em vez de
            // andar item a item.
            if (this.focus.section === "efeitos") {
              const deck = delta < 0 ? "a" : "b"
              if (deck !== this.focus.deck) {
                this.clearFocusOutline()
                this.focus.deck = deck
                this.applyFocusOutline()
                this.log(`Efeitos → deck ${deck.toUpperCase()}`)
              }
              return
            }
            const ring = this.focusRing()
            if (!ring.length) return
            this.focus.index = Math.min(
              Math.max(this.focus.index + Math.sign(delta), 0),
              ring.length - 1
            )
            this.applyFocusOutline()
          },

          // Os inputs dos knobs são invisíveis (opacity 0) — o contorno de foco vai
          // no invólucro [data-knob] para aparecer em volta do botão giratório.
          focusTarget(el) {
            return (el && el.closest("[data-knob]")) || el
          },

          applyFocusOutline() {
            const ring = this.focusRing()
            // Efeitos destaca o DECK inteiro (os três knobs); as Transições
            // destacam só o botão no índice.
            const all = this.focus.section === "efeitos"
            ring.forEach((el, i) => {
              const on = all || i === this.focus.index
              const t = this.focusTarget(el)
              t.style.outline = on ? "2px solid #ffb020" : ""
              t.style.outlineOffset = on ? "2px" : ""
            })
            const focused = this.focusTarget(ring[all ? 0 : this.focus.index])
            if (focused) focused.scrollIntoView({block: "nearest"})
          },

          clearFocusOutline() {
            for (const el of this.focusRing()) {
              const t = this.focusTarget(el)
              t.style.outline = ""
              t.style.outlineOffset = ""
            }
          },

          // Aplica um valor 0..1 num knob de FX pelo id: mexe no range (modelo),
          // chama o engine e redesenha o knob. Ponte comum de MIDI e cue.
          applyFxKnob(knobId, v) {
            const spec = FX_KNOBS[knobId]
            const el = knobId && byId(knobId)
            if (!spec || !el) return
            const value = Math.round(spec.min + v * (spec.max - spec.min))
            el.value = value
            spec.set(this, value)
            this.renderKnobById(knobId)
          },

          // Apertar o knob do browse = "ação" do foco.
          focusAction() {
            if (this.focus.section === "lista") {
              this.selectRail(this.railTab === "fila" ? "biblioteca" : "fila")
              return
            }
            if (this.focus.section === "transicoes") {
              const btn = (this.fireBtns || [])[this.focus.index]
              if (btn && !btn.disabled) btn.click()
              else this.log("transição indisponível — nada no ar ou deck vazio")
              return
            }
            // Efeitos: zera Filtro/Eco/Tom do deck focado.
            const map = FX_DECK[this.focus.deck]
            for (const id of [map.filtro, map.eco, map.tom]) {
              this.applyFxKnob(id, (0 - FX_KNOBS[id].min) / (FX_KNOBS[id].max - FX_KNOBS[id].min))
            }
            this.log(`Efeitos do deck ${this.focus.deck.toUpperCase()} zerados`)
          },

          // Cue level: volume do fone quando o foco está na lista; comprimento
          // nas transições; TOM do deck focado nos efeitos.
          applyCueKnob(v) {
            if (this.focus.section === "lista") {
              this.engine.setCueLevel(v * 1.2)
              return
            }
            if (this.focus.section === "transicoes") {
              this.applyLen(1.5 + v * (20 - 1.5))
              return
            }
            this.applyFxKnob(FX_DECK[this.focus.deck].tom, v)
          },
        }
      </script>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".DjMidi">
        import {decode, describe, isControllerPort, repeatedFader} from "@/js/dj/midi_map.js"

        export default {
          mounted() {
            this._ccAt = {}
            this.inputs = new Map()
            this.closed = false

            this.onPflLed = (e) => this.setLeds(e.detail)
            window.addEventListener("dj:pfl-led", this.onPflLed)

            if (!navigator.requestMIDIAccess) {
              this.pushEvent("midi_status", {connected: false, name: null})
              this.monitor("Web MIDI indisponível neste navegador")
              return
            }

            navigator
              .requestMIDIAccess()
              .then((access) => {
                if (this.closed) return
                this.access = access
                this._refresh = () => this.attachAll()
                access.addEventListener("statechange", this._refresh)
                this.attachAll()
              })
              .catch(() => {
                if (this.closed) return
                this.pushEvent("midi_status", {connected: false, name: null})
                this.monitor("acesso MIDI negado pelo navegador")
              })
          },

          destroyed() {
            this.closed = true
            window.removeEventListener("dj:pfl-led", this.onPflLed)
            if (!this.access) return
            this.access.removeEventListener("statechange", this._refresh)
            for (const input of this.inputs.keys()) this.detach(input)
            this.setLeds({a: false, b: false})
          },

          setLeds(pfl) {
            if (!this.access) return
            for (const port of this.access.outputs.values()) {
              if (port.state !== "connected" || !isControllerPort(port)) continue
              port.send([0x90, 0x1b, pfl.a ? 127 : 0])
              port.send([0x91, 0x1b, pfl.b ? 127 : 0])
            }
          },

          reconnected() {
            if (this.access) {
              this.active = undefined
              this.attachAll()
            }
          },

          detach(input) {
            const {listener, held} = this.inputs.get(input)
            input.removeEventListener("midimessage", listener)
            this.inputs.delete(input)
            for (const action of held.values()) {
              window.dispatchEvent(new CustomEvent("dj:midi", {detail: {...action, pressed: false}}))
            }
          },

          attachAll() {
            const inputs = Array.from(this.access.inputs.values()).filter(
              port => port.state === "connected" && isControllerPort(port)
            )
            for (const input of this.inputs.keys()) {
              if (!inputs.includes(input)) this.detach(input)
            }
            for (const input of inputs) {
              if (this.inputs.has(input)) continue
              const held = new Map()
              const faders = new Map()
              const listener = (msg) => this.handle(Array.from(msg.data), held, faders, msg.timeStamp)
              this.inputs.set(input, {listener, held})
              input.addEventListener("midimessage", listener)
            }
            const active = inputs[0] || null
            if (this.active !== active) {
              this.active = active
              this.pushEvent("midi_status", {connected: !!active, name: active?.name || null})
              if (active) this.monitor(`conectada: ${active.name}`, "#5ad1a0")
            }
            if (active) {
              // Sincroniza os LEDs de fone com o estado real do console.
              window.dispatchEvent(new CustomEvent("dj:pfl-sync"))
            }
          },

          handle(data, held, faders, inputTime) {
            if (data.length < 3) return
            const action = decode(data)
            if (!action) {
              this.throttled("raw", () =>
                this.monitor(`? ${data.map((b) => b.toString(16).padStart(2, "0")).join(" ")}`)
              )
              return
            }
            if (repeatedFader(action, faders)) return
            if (action.type === "jog_touch" || action.type === "jog_turn") action.inputTime = inputTime
            if (action.type === "cue" || action.type === "jog_touch") {
              const key = action.type + action.deck
              if (action.pressed) held.set(key, action)
              else held.delete(key)
            }
            window.dispatchEvent(new CustomEvent("dj:midi", {detail: action}))
            if (action.value != null || action.delta != null) {
              this.throttled(action.type + (action.deck || ""), () => this.monitor(describe(action)))
            } else {
              this.monitor(describe(action))
            }
          },

          // Faders/jog inundam de CC — o monitor mostra no máx. ~7 linhas/s por controle.
          throttled(key, fn) {
            const now = performance.now()
            if (this._ccAt[key] && now - this._ccAt[key] < 150) return
            this._ccAt[key] = now
            fn()
          },

          monitor(text, color) {
            const log = document.getElementById("dj-midi-log")
            if (!log) return
            const line = document.createElement("p")
            line.textContent = text
            if (color) line.style.color = color
            log.prepend(line)
            while (log.children.length > 20) log.lastChild.remove()
          },
        }
      </script>
    </.app_shell>
    """
  end

  # ── componentes ──────────────────────────────────────────────────────────────

  attr :midi, :map, required: true

  defp midi_panel(assigns) do
    ~H"""
    <section id="dj-midi" phx-hook=".DjMidi" class="min-w-0">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h2 class="text-body font-bold uppercase tracking-[0.14em] text-ink-secondary">
          Controladora MIDI
        </h2>
        <span class={[
          "rounded-full px-2 py-0.5 text-body-sm font-semibold",
          @midi.connected && "bg-green/15 text-green",
          !@midi.connected && "bg-white/5 text-ink-muted"
        ]}>
          {(@midi.connected && (@midi.name || "conectada")) || "desconectada"}
        </span>
      </div>
      <div id="dj-cue-panel" phx-update="ignore" class="mt-3 border-t border-white/6 pt-3">
        <div class="flex items-center justify-between gap-2">
          <h3 class="text-body-sm font-bold uppercase tracking-[0.14em] text-ink-secondary">
            Fone (cue)
          </h3>
          <button
            id="dj-cue-pick"
            type="button"
            class="min-h-8 rounded-md border border-white/10 bg-input px-2 py-0.5 text-body-sm font-semibold text-ink-muted transition-colors hover:border-primary/50 hover:text-primary"
          >
            Listar saídas
          </button>
        </div>
        <p id="dj-cue-mode" class="mt-1 text-body-sm leading-relaxed text-ink-muted">
          verificando a saída de áudio…
        </p>
        <label
          id="dj-out-device-label"
          for="dj-out-device"
          class="mt-1.5 hidden text-caption font-bold uppercase tracking-wider text-ink-faint"
        >
          Saída principal (a mesa toda)
        </label>
        <select
          id="dj-out-device"
          aria-describedby="dj-out-recovery"
          class="mt-0.5 hidden h-8 w-full rounded-md border border-white/10 bg-input px-2 text-body-sm text-ink"
        ></select>
        <p id="dj-out-recovery" role="status" class="mt-1 text-body text-amber empty:hidden"></p>
        <label
          id="dj-cue-device-label"
          for="dj-cue-device"
          class="mt-1.5 hidden text-caption font-bold uppercase tracking-wider text-ink-faint"
        >
          Fone avulso (quando a principal é estéreo)
        </label>
        <select
          id="dj-cue-device"
          class="mt-0.5 hidden h-8 w-full rounded-md border border-white/10 bg-input px-2 text-body-sm text-ink"
        ></select>
        <audio id="dj-cue-audio" class="hidden"></audio>
      </div>

      <details class="mt-3 border-t border-white/8 pt-1">
        <summary class="cursor-pointer py-2 text-body font-medium text-ink-secondary">
          Mapeamento da DJ2GO2 Touch
        </summary>
        <p class="text-body-sm leading-relaxed text-ink-muted">
          Conecte a controladora via USB. Use o topo do prato para scratch e a borda para ajustar o
          tempo. O encoder percorre a seção selecionada e os botões de carga enviam a faixa ao deck.
        </p>
        <dl class="mt-2 grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-body-sm text-ink-muted">
          <dt class="font-mono">CUES</dt><dd>Hot cues</dd>
          <dt class="font-mono">AUTO</dt><dd>Loops</dd>
          <dt class="font-mono">SAMPLER</dt><dd>1 Biblioteca · 2 Fila · 3 Efeitos · 4 Transições</dd>
        </dl>
      </details>
      <div
        id="dj-midi-log"
        phx-update="ignore"
        class="mt-2 flex max-h-28 flex-col gap-0.5 overflow-auto font-mono text-body-sm text-ink-faint"
      >
      </div>
    </section>
    """
  end
end
