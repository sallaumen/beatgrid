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
  alias Beatgrid.BoothQueue.Place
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
       # A faixa no ar e o lugar dela na fila. `loop`: ao fim da última faixa o set
       # recomeça pela primeira. O navegador guarda a escolha (localStorage) e a
       # reporta no mount e na reconexão.
       place: %Place{},
       room_available?: true,
       # Faixas que já foram ao ar nesta sessão do set (deck_started/transição).
       # Efêmero e por-set: zera ao trocar de set. Marca a Fila e a Biblioteca.
       played: MapSet.new(),
       hint: nil,
       hint_deck: nil,
       reserve: [],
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
           place: Place.open(socket.assigns.place, entries),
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
         |> arm_next(entries, first.track)}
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
        %{assigns: %{set: %{id: set_id} = set, place: %{on_air: on_air}}} = socket
      ) do
    case in_set_entry(socket, id) do
      %{track: _} when id == on_air ->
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
    key = BoothQueue.load_key(socket.assigns.entries, socket.assigns.place.on_air, id)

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
            {:noreply, socket |> assign(hint: hint, hint_deck: deck) |> plan_reserve()}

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
    loop = not socket.assigns.place.loop
    {:noreply, socket |> set_loop(loop) |> push_event("dj_loop", %{on: loop})}
  end

  def handle_event("set_loop", %{"on" => loop}, socket) when is_boolean(loop),
    do: {:noreply, set_loop(socket, loop)}

  def handle_event("stop_all", _params, socket) do
    Playback.release_now_playing()
    Playback.deactivate_quiet_mode()

    {:noreply,
     socket
     |> assign_silence()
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
    link = {:from, socket.assigns.place.on_air}
    socket = socket |> maybe_learn_fire_point(params) |> update(:place, &Place.passed/1)
    {socket, hint} = adopt_started_deck(socket, deck, to_id, link)

    # The browser spent the armed record on this passage. When the DJ doubled the record
    # on air, the next one has the same boundary and would pass for still armed.
    {:noreply,
     if(hint, do: socket |> assign(hint: nil) |> push_hint(hint), else: push_hint(socket, nil))}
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
    {socket, hint} =
      adopt_started_deck(socket, deck, id, {:back_from, socket.assigns.place.on_air})

    {:noreply, push_hint(socket, hint)}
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
  def handle_event(
        "track_ended",
        %{"track_id" => id},
        %{assigns: %{place: %{on_air: on_air}}} = socket
      )
      when not is_nil(on_air) and on_air != id,
      do: {:noreply, socket}

  def handle_event("track_ended", %{"track_id" => id}, socket) do
    Playback.set_now_playing(%{track_id: Session.recording_id(id), set_id: nil})
    Playback.deactivate_quiet_mode()

    {:noreply, assign_silence(socket)}
  end

  # Erro de mídia: a faixa é PULADA, nunca derruba o som (regra nunca-mais).
  def handle_event("deck_error", %{"deck" => deck, "track_id" => id} = params, socket)
      when deck in ["a", "b"] do
    socket = update(socket, :place, &Place.failed(&1, id))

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
      |> update(:place, &%{&1 | loop: Map.get(params, "loop", &1.loop) != false})
      |> assign(
        auto?: params["auto"] == true,
        played: params["played"] |> List.wrap() |> Enum.filter(&is_binary/1) |> MapSet.new(),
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

  @impl true
  def handle_async(:reserve, {:ok, {plan, hints}}, socket),
    do: {:noreply, socket |> assign(reserve: plan) |> push_event("dj_reserve", %{hints: hints})}

  # The plan is the same, or this one failed and the browser keeps the last.
  def handle_async(:reserve, _result, socket), do: {:noreply, socket}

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
       when id != socket.assigns.place.on_air,
       do: put_flash(socket, :error, "Erro ao carregar a faixa preparada.")

  defp failed_active_deck(socket, _deck, _id, false) do
    Playback.release_now_playing()
    Playback.deactivate_quiet_mode()

    socket
    |> put_flash(:error, "Erro na faixa pausada — escolha a próxima antes de tocar.")
    |> push_hint(nil)
    |> update(:place, &Place.vacate/1)
    |> assign_silence()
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

      assign_silence(socket)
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

  defp next_after_failed(socket, id),
    do: Place.instead_of(socket.assigns.place, id, queue_entries(socket), active_track(socket))

  defp restore_paused_session(socket, deck, decks, manual) do
    socket = restore_loaded_decks(socket, decks)
    track = if deck == "a", do: socket.assigns.deck_a, else: socket.assigns.deck_b

    if track do
      place = %{socket.assigns.place | on_air: playback_id(track)}
      hint = Place.next(%{place | predecessors: nil}, socket.assigns.entries, track)
      socket = assign(socket, active_deck: deck, place: place, playing?: false)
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
          played: MapSet.new(),
          preflight: nil,
          swapping: nil
        )
        |> refresh_health()
        |> push_event("dj_set", %{id: id})

      if track = active_track(socket) do
        Playback.update_now_playing_set(track.id, in_set_entry(socket, playback_id(track)) && id)
        predecessors = BoothQueue.handoff(set, entries, track)

        socket
        |> update(:place, &Place.choose(&1, entries, predecessors))
        |> arm_next(entries, track)
      else
        update(socket, :place, &Place.choose(&1, entries))
      end
    else
      _ ->
        socket |> clear_selected_set() |> put_flash(:error, "Set não encontrado.")
    end
  end

  defp release_replaced_pause(
         %{assigns: %{playing?: false, active_deck: deck, place: %{on_air: id}}} = socket,
         deck,
         replacement
       )
       when id != replacement do
    Playback.release_now_playing()
    socket |> push_hint(nil) |> update(:place, &Place.vacate/1) |> assign_silence()
  end

  defp release_replaced_pause(socket, _deck, _replacement), do: socket

  defp clear_selected_set(socket) do
    if on_air = socket.assigns.place.on_air,
      do: Playback.update_now_playing_set(Session.recording_id(on_air), nil)

    socket
    |> assign(
      set: nil,
      fx_set_profile: nil,
      recover_client_set?: false,
      queue_undo: nil,
      entries: [],
      place: Place.choose(socket.assigns.place, []),
      played: MapSet.new(),
      preflight: nil,
      swapping: nil
    )
    |> push_event("dj_set", %{id: nil})
    |> push_hint(nil)
  end

  # Nothing sounds: no deck is on air and nothing is armed.
  defp assign_silence(socket) do
    socket
    |> update(:place, &Place.silent/1)
    |> assign(playing?: false, active_deck: nil, hint: nil, hint_deck: nil)
  end

  defp queue_entries(%{assigns: %{set: nil}}), do: []
  defp queue_entries(%{assigns: %{set: set}}), do: BoothQueue.entries(set)

  defp arm_next(socket, entries, outgoing),
    do: push_hint(socket, Place.next(socket.assigns.place, entries, outgoing))

  # Re-reads the next record for the one on air: switching the loop at the last
  # record arms the opener or clears it, like any queue edit.
  defp set_loop(socket, loop) do
    socket |> update(:place, &%{&1 | loop: loop}) |> refresh_queue(queue_entries(socket))
  end

  defp refresh_queue(socket, entries, request_id \\ nil) do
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
      |> update(:place, &Place.edited(&1, entries, request_id))
      |> refresh_health()

    if outgoing = active_track(socket), do: arm_next(socket, entries, outgoing), else: socket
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
  defp swappable?(%{place: %{on_air: id}}, id), do: false

  defp swappable?(%{hint: hint, deck_a: deck_a, deck_b: deck_b}, id) do
    match?(%{delivery_id: ^id}, hint) or id not in [playback_id(deck_a), playback_id(deck_b)]
  end

  attr :entry, :map, required: true
  attr :issue, :map, required: true
  attr :set, :map, required: true
  attr :group?, :boolean, required: true
  attr :swappable?, :boolean, required: true

  # What to do about one pending record: a file that will not play gives its seat to
  # another recording; a missing exit or tempo is settled on the track's page.
  defp preflight_step(assigns) do
    assigns =
      assign(assigns,
        dead?: Enum.any?(assigns.issue.problems, &(&1 in [:arquivo_sumido, :fora_da_biblioteca]))
      )

    ~H"""
    <button
      :if={@dead? and @swappable?}
      type="button"
      data-preflight-swap
      phx-click={
        # Faixas opens with its search focused, and a focused field keeps its old text.
        JS.push("swap_start")
        |> JS.dispatch("click", to: "#dj-source-focus")
        |> JS.focus(to: "#dj-source-focus")
      }
      phx-value-set_id={@set.id}
      phx-value-track_id={playback_id(@entry.track)}
      aria-label={"Trocar a gravação do nº #{@issue.position}, #{@issue.title}, por outra da biblioteca"}
      class="booth-feedback booth-press min-h-7 shrink-0 rounded-md border border-white/10 bg-input px-2.5 text-body-sm font-semibold text-ink hover:border-primary/50"
    >
      Trocar
    </button>
    <.link
      :if={!@dead?}
      href={
        if @group?,
          do: ~p"/track/#{@entry.track.id}",
          else: ~p"/track/#{@entry.track.id}?#{%{set_id: @set.id}}"
      }
      target="_blank"
      rel="noopener"
      aria-label={"Abrir a ficha do nº #{@issue.position}, #{@issue.title} (nova aba)"}
      class="inline-flex min-h-7 shrink-0 items-center rounded-md px-2.5 text-body-sm font-semibold text-primary-soft hover:underline"
    >
      Abrir ficha ↗
    </.link>
    """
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
      entries = BoothQueue.entries(set)

      socket
      |> subscribe_once(set.id)
      |> assign(
        set: set,
        fx_set_profile: BoothQueue.profile(set),
        entries: entries,
        place: Place.edited(socket.assigns.place, entries)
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
      assigns.place.on_air,
      Place.predecessors(assigns.place, track.id),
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
  # avulso da paleta, sem par do set) não ensinam nada, nem a janela que ninguém
  # adiou: ali foi o AUTO que pulou um silêncio gravado ou esperou a próxima.
  defp maybe_learn_fire_point(%{assigns: %{set: %Session{}}} = socket, _), do: socket

  defp maybe_learn_fire_point(
         socket,
         %{
           "origin" => origin,
           "from_track_id" => from_id,
           "to_track_id" => to_id,
           "at_ms" => at,
           "set_id" => armed_set
         } = params
       )
       when origin in ["hint", "window"] and is_binary(from_id) and is_integer(at) do
    with true <- origin == "hint" or params["postponed"] == true,
         {:ok, set_id} <- Ecto.UUID.cast(armed_set),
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
    {socket, hint} = adopt_started_deck(socket, deck, id, {:from, socket.assigns.place.on_air})
    push_hint(socket, hint)
  end

  defp adopt_started_deck(socket, deck, id, link) do
    Playback.activate_quiet_mode()
    %{playing?: playing?, active_deck: active_deck, place: place, set: set} = socket.assigns
    resuming? = not playing? and active_deck == deck and place.on_air == id

    socket =
      socket
      |> assign(active_deck: deck, playing?: true, place: %{place | on_air: id})
      |> assign_deck_by_id(deck, id)
      |> mark_played(id)

    set_id = in_set_entry(socket, id) && set.id
    Playback.set_now_playing(%{track_id: Session.recording_id(id), set_id: set_id})

    entries = queue_entries(socket)
    outgoing = active_track(socket)
    place = if resuming?, do: place, else: Place.start(place, id, link, entries, outgoing)
    {assign(socket, place: place), Place.next(place, entries, outgoing)}
  end

  defp restore_playing_session(socket, deck, id, params) do
    {socket, armed} = recall_armed(socket, id, params["armed"])
    {socket, hint} = adopt_started_deck(socket, deck, id, {:back_from, armed})

    socket
    |> restore_loaded_decks(params["decks"])
    |> restore_resynced_hint(hint, params["manual_hint"], params["has_hint"] == true)
  end

  defp recall_armed(socket, id, %{"source_track_id" => id, "planned_track_id" => armed}) do
    case Place.recall(socket.assigns.place, id, armed) do
      {:ok, place} -> {assign(socket, place: place), armed}
      :unknown -> {socket, nil}
    end
  end

  defp recall_armed(socket, _id, _armed), do: {socket, nil}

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
             place: %{on_air: source},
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

  defp active_track(%{assigns: %{active_deck: deck, place: %{on_air: id}} = assigns})
       when deck in ["a", "b"] do
    # The deck keeps the record as it was loaded; its cues may have moved since.
    loaded = if deck == "a", do: assigns.deck_a, else: assigns.deck_b
    get_track(id) || if(playback_id(loaded) == id, do: loaded)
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

  # A deck keeps the file it was given, even if gain writes another one while it plays.
  defp audio_version(track) do
    case File.stat(Path.join(Library.library_root(), track.rel_path)) do
      {:ok, %{size: size}} -> %{size: size}
      _missing -> %{}
    end
  end

  defp track_payload(track) do
    transcript = transcript_payload(track.id)
    {art_a, art_b} = cover_gradient(track.tag_artist)

    %{
      id: playback_id(track),
      recording_id: track.id,
      src: ~p"/audio/#{track.id}?#{audio_version(track)}",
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
      |> push_event("dj_hint", hint_payload(hint))
    end
    |> plan_reserve()
  end

  defp hint_payload(hint) do
    %{
      track: track_payload(hint.track),
      transition: hint.transition,
      transition_label: transition_label(hint.transition && hint.transition["type"]),
      position: hint.position,
      planned_track_id: hint.planned_track_id,
      source_track_id: hint.source_track_id,
      set_id: hint.set_id
    }
  end

  # The passages the booth can play on its own if this process, the server or the
  # database goes away: about twenty minutes of forró. See assets/js/dj/reserve.js.
  @reserve 6

  # The next record is urgent and this plan is not: it must not keep the DJ's next command waiting.
  defp plan_reserve(socket) do
    assigns =
      Map.take(socket.assigns, [
        :hint,
        :place,
        :entries,
        :active_deck,
        :deck_a,
        :deck_b,
        :reserve
      ])

    start_async(socket, :reserve, fn ->
      hints = reserve(assigns)

      plan =
        Enum.map(hints, &{&1.source_track_id, &1.delivery_id, &1.transition, &1.track.updated_at})

      if plan != assigns.reserve, do: {plan, Enum.map(hints, &hint_payload/1)}
    end)
  end

  defp reserve(%{hint: nil}), do: []

  defp reserve(%{hint: %{delivery_id: key} = hint, place: place, entries: entries} = assigns) do
    # A record from outside the queue in the armed deck takes no turn: the planned one follows it.
    arrived =
      if key in place.order,
        do:
          Place.start(
            place,
            key,
            {:from, place.on_air},
            entries,
            active_track(%{assigns: assigns})
          ),
        else: %{place | on_air: key, predecessors: [place.on_air | place.predecessors || []]}

    following =
      for %{track: track} = next <- Place.ahead(arrived, entries, hint.track, @reserve - 1) do
        id = playback_id(track)
        Map.merge(next, %{planned_track_id: id, delivery_id: id, set_id: hint.set_id})
      end

    [hint | following]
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
    do:
      socket
      |> assign(hint: nil, hint_deck: nil)
      |> push_event("dj_hint_clear", %{})
      |> plan_reserve()

  defp identify_hint(socket, hint) do
    Map.merge(hint, %{
      planned_track_id: playback_id(hint.track),
      delivery_id: playback_id(hint.track),
      source_track_id: socket.assigns.place.on_air,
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
  defp active_block(%{set: %Session{}, entries: entries, place: %{on_air: pointer}}) do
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

  defp empty_hint_label(%{playing?: true, place: %{on_air: pointer}, entries: entries, set: set}) do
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
              <%!-- reserve.js: what the booth can still play if the server goes away. --%>
              <span
                id="dj-reserve"
                phx-update="ignore"
                title="Músicas da fila já guardadas neste navegador. Se o servidor cair, a cabine segue tocando por esse tempo."
                class="shrink-0 px-1 text-caption tabular-nums text-ink-muted empty:hidden data-[offline=true]:font-semibold data-[offline=true]:text-coral-soft"
              ></span>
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
                aria-keyshortcuts="A"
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
                aria-pressed={to_string(@place.loop)}
                title="Quando a última faixa termina, a fila recomeça pela primeira."
                class="booth-press inline-flex h-9 items-center gap-1.5 rounded-lg px-2 text-body-sm font-medium text-ink-muted hover:bg-white/5 hover:text-ink"
              >
                <span class={[
                  "size-1.5 rounded-full",
                  (@place.loop && "bg-amber") || "bg-ink-faint"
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
              <li
                :for={issue <- @preflight.issues}
                class="flex items-center justify-between gap-3 text-caption text-ink-secondary"
              >
                <% entry = Enum.at(@entries, issue.position - 1) %>
                <div class="min-w-0">
                  <span class="font-mono text-ink-faint">#{issue.position}</span>
                  <span class="font-medium">{issue.title}</span>
                  — {Enum.map_join(issue.problems, " · ", &preflight_label/1)}
                  <.version_path :if={entry} track={entry.track} />
                </div>
                <.preflight_step
                  :if={entry}
                  entry={entry}
                  issue={issue}
                  set={@set}
                  group?={!!@group_session}
                  swappable?={swappable?(assigns, playback_id(entry.track))}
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
              <h2 class="text-heading font-semibold text-ink-secondary">
                Modo viagem
                <span class="booth-trip-offline text-coral-soft">· Sem conexão, a música segue pela reserva</span>
              </h2>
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
              </section>
              <%!-- A faixa no ar inteira: o que já tocou, onde está e onde entra a próxima. --%>
              <div id="trip-wave" class="booth-trip-wave" aria-hidden="true">
                <canvas></canvas>
                <span data-trip-ahead></span>
                <span data-trip-head></span>
                <span data-trip-fire hidden></span>
              </div>
              <p id="trip-pos" class="font-mono text-2xl tabular-nums text-ink-secondary 2xl:text-3xl">
              </p>
              <div class="booth-trip-clock">
                <p class="text-lg font-semibold text-ink-muted">Passagem</p>
                <p id="trip-countdown" class="font-semibold text-ink">
                  <span>—</span><strong></strong>
                </p>
              </div>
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

          <%!-- As teclas da cabine sobre os controles; booth_keys.js desenha tudo aqui. --%>
          <div id="dj-keys" phx-update="ignore" role="region" aria-label="Teclas da cabine" hidden>
          </div>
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
                pointer_id={@active_deck && @place.on_air}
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
        import {DjConsole} from "@/js/dj/console.js"
        export default DjConsole
      </script>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".DjMidi">
        import {DjMidi} from "@/js/dj/midi_hook.js"
        export default DjMidi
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
