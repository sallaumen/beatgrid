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

  import BeatgridWeb.UI

  alias Beatgrid.Library
  alias Beatgrid.Library.TrackQuery
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Playback
  alias Beatgrid.Sets
  alias BeatgridWeb.TrackIdentity

  @library_page 50

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Playback.subscribe_markers()

    {:ok,
     socket
     |> assign(
       page_title: "Discotecagem",
       sets: Sets.list(),
       set_health: Sets.set_health(),
       set: nil,
       entries: [],
       subscribed: MapSet.new(),
       deck_a: nil,
       deck_b: nil,
       active_deck: nil,
       playing?: false,
       auto?: true,
       pointer_id: nil,
       predecessors: nil,
       room_available?: true,
       # Faixas que já foram ao ar nesta sessão do set (deck_started/transição).
       # Efêmero e por-set: zera ao trocar de set. Marca a Fila e a Biblioteca.
       played: MapSet.new(),
       hint: nil,
       hint_deck: nil,
       preflight: nil,
       rail_tab: "fila",
       lib_query: "",
       lib_tracks: [],
       midi: %{connected: false, name: nil}
     )
     |> ensure_library_loaded()}
  end

  # ── seleção e partida ────────────────────────────────────────────────────────

  @impl true
  def handle_params(params, _uri, socket) do
    id = params["set"]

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

  def handle_event("room_output", %{"available" => available}, socket) when is_boolean(available),
    do: {:noreply, assign(socket, room_available?: available)}

  def handle_event("play_set", _params, %{assigns: %{room_available?: false}} = socket),
    do: {:noreply, socket}

  def handle_event("play_set", _params, %{assigns: %{set: %{} = set}} = socket) do
    case Sets.entries(set) do
      [] ->
        {:noreply, put_flash(socket, :error, "Este set está vazio.")}

      [first | _] = entries ->
        Playback.set_now_playing(%{track_id: first.track.id, set_id: set.id})
        Playback.activate_quiet_mode()

        {:noreply,
         socket
         |> assign(
           entries: entries,
           deck_a: first.track,
           active_deck: "a",
           playing?: true,
           pointer_id: first.track.id,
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
           at_ms: 0
         })
         |> push_hint(Sets.entry_after(set.id, first.track.id))}
    end
  end

  def handle_event("play_set", _params, socket), do: {:noreply, socket}

  def handle_event("load_deck", %{"deck" => deck, "track_id" => id}, socket)
      when deck in ["a", "b"] do
    # The engine checks the platter when the LOAD arrives. A silent breather
    # still owns the set pointer while its outgoing platter is free.
    case get_track(id) do
      nil ->
        {:noreply, put_flash(socket, :error, "Faixa não encontrada — atualize a lista.")}

      track ->
        {:noreply,
         push_event(socket, "dj_load", %{
           deck: deck,
           track: track_payload(track),
           autoplay: false,
           at_ms: 0
         })}
    end
  end

  # Ejeta um deck parado (o cliente ainda recusa se estiver audível).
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
          %{track: %{id: ^previous}} = hint ->
            {:noreply, assign(socket, hint: replace_hint_track(hint, track), hint_deck: deck)}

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
    do: {:noreply, socket |> assign(rail_tab: tab) |> ensure_library_loaded()}

  def handle_event("toggle_rail_tab", _params, socket) do
    tab = if socket.assigns.rail_tab == "fila", do: "biblioteca", else: "fila"
    {:noreply, socket |> assign(rail_tab: tab) |> ensure_library_loaded()}
  end

  def handle_event("search_library", %{"q" => q}, socket),
    do: {:noreply, assign(socket, lib_query: q, lib_tracks: search_library(q))}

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

  def handle_event("stop_all", _params, socket) do
    Playback.release_now_playing()
    Playback.deactivate_quiet_mode()

    {:noreply,
     socket
     |> assign(playing?: false, active_deck: nil, pointer_id: nil, hint: nil, hint_deck: nil)
     |> push_event("dj_stop", %{})}
  end

  # ── protocolo do console (o cliente reporta, o servidor adota a realidade) ──

  def handle_event("deck_started", %{"deck" => deck, "track_id" => id}, socket) do
    {socket, hint} = adopt_started_deck(socket, deck, id)
    {:noreply, push_hint(socket, hint)}
  end

  def handle_event(
        "transition_started",
        %{"to_track_id" => to_id, "deck" => deck} = params,
        socket
      ) do
    socket =
      socket
      |> assign(active_deck: deck, playing?: true)
      |> assign_deck_by_id(deck, to_id)
      |> mark_played(to_id)
      |> maybe_learn_fire_point(params)

    # Só faixa que PERTENCE ao set vira ponteiro do set — transicionar para uma
    # faixa avulsa da Biblioteca não pode carimbar o set no now-playing.
    case in_set_entry(socket, to_id) do
      nil ->
        Playback.set_now_playing(%{track_id: to_id, set_id: nil})
        {:noreply, socket |> assign(pointer_id: to_id, predecessors: nil) |> push_hint(nil)}

      _entry ->
        set = socket.assigns.set
        Playback.set_now_playing(%{track_id: to_id, set_id: set.id})
        Playback.activate_quiet_mode()

        {:noreply,
         socket
         |> assign(pointer_id: to_id, predecessors: nil)
         |> push_hint(Sets.entry_after(set.id, to_id))}
    end
  end

  # Checagem pré-viagem: o que quebraria o set no meio da estrada, ANTES de sair.
  def handle_event("preflight", _params, socket) do
    case socket.assigns.set do
      nil -> {:noreply, put_flash(socket, :error, "Escolha um set primeiro.")}
      set -> {:noreply, assign(socket, preflight: Sets.preflight(set))}
    end
  end

  def handle_event("close_preflight", _params, socket),
    do: {:noreply, assign(socket, preflight: nil)}

  # O DJ cancelou a transição que acabou de disparar (tecla X): a faixa
  # resgatada volta a ser o ponteiro do set e a dica seguinte é re-armada — o
  # deck derrubado acabou de silenciar, então o preload o reencontra livre.
  def handle_event("transition_cancelled", %{"track_id" => id, "deck" => deck}, socket) do
    socket = socket |> assign(active_deck: deck, playing?: true) |> assign_deck_by_id(deck, id)

    case in_set_entry(socket, id) do
      nil ->
        Playback.set_now_playing(%{track_id: id, set_id: nil})
        {:noreply, socket |> assign(pointer_id: id, predecessors: nil) |> push_hint(nil)}

      _entry ->
        set = socket.assigns.set
        Playback.set_now_playing(%{track_id: id, set_id: set.id})

        {:noreply,
         socket
         |> assign(pointer_id: id, predecessors: nil)
         |> push_hint(Sets.entry_after(set.id, id))}
    end
  end

  # O cliente armou a dica num deck concreto — cabeçalho do deck + card Próxima.
  def handle_event(
        "hint_armed",
        %{"deck" => deck, "track_id" => id},
        %{assigns: %{hint: %{track: %{id: id}}}} = socket
      )
      when deck in ["a", "b"],
      do: {:noreply, socket |> assign(hint_deck: deck) |> assign_deck_by_id(deck, id)}

  def handle_event("hint_armed", _superseded, socket), do: {:noreply, socket}

  def handle_event("track_ended", %{"track_id" => id}, socket) do
    Playback.set_now_playing(%{track_id: id, set_id: nil})
    Playback.deactivate_quiet_mode()

    {:noreply,
     assign(socket, playing?: false, active_deck: nil, pointer_id: nil, hint: nil, hint_deck: nil)}
  end

  # Erro de mídia: a faixa é PULADA, nunca derruba o som (regra nunca-mais).
  def handle_event("deck_error", %{"deck" => deck, "track_id" => id} = params, socket) do
    socket = put_flash(socket, :error, "Erro ao tocar uma faixa — pulada.")

    socket =
      if deck == socket.assigns.active_deck do
        failed_active_deck(socket, deck, id, error_was_playing(params, socket))
      else
        failed_preload(socket, id)
      end

    {:noreply, socket}
  end

  # Reconexão de socket: o servidor remonta com assigns zerados, então o
  # CLIENTE é a fonte da verdade — adota set, AUTO e a faixa que segue tocando
  # (sem isso, o remount forçava AUTO ligado e o reabastecimento de dicas parava).
  def handle_event("console_resync", params, socket) do
    socket =
      socket
      |> adopt_resync_set(params["set_id"])
      |> assign(
        auto?: params["auto"] == true,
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
    entries = Sets.entries(set)

    if entries == [] and is_nil(Sets.get(set_id)) do
      {:noreply,
       socket |> assign(sets: Sets.list()) |> push_patch(to: ~p"/discotecagem", replace: true)}
    else
      {:noreply, refresh_queue(socket, entries)}
    end
  end

  # The browser also holds unacknowledged loads and deferred hints. Send the
  # marker delta by track ID so it reaches those as well as either platter.
  def handle_info({:markers_changed, id}, socket) do
    {:noreply, push_markers(socket, Tracks.get(id))}
  end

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
    if next = next_after_failed(socket, id) do
      # The client queues the load if the other deck is still releasing a ramp.
      push_event(socket, "dj_load", %{
        deck: other_deck(deck),
        track: track_payload(next.track),
        autoplay: true,
        set_id: socket.assigns.set.id,
        at_ms: transition_to_ms(next.transition)
      })
    else
      Playback.set_now_playing(%{track_id: id, set_id: nil})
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

  defp failed_preload(%{assigns: %{set: nil}} = socket, _id), do: socket
  defp failed_preload(socket, id), do: push_hint(socket, next_after_failed(socket, id))

  defp next_after_failed(socket, id) do
    set = socket.assigns.set
    set && Sets.entry_after(set.id, id, active_track(socket))
  end

  defp restore_paused_session(socket, deck, decks, manual) do
    socket = restore_loaded_decks(socket, decks)
    track = if deck == "a", do: socket.assigns.deck_a, else: socket.assigns.deck_b

    if track do
      hint = Sets.live_hint(socket.assigns.entries, track, nil)
      socket = assign(socket, active_deck: deck, pointer_id: track.id, playing?: false)
      restore_resynced_hint(socket, hint, manual, true)
    else
      socket
    end
  end

  defp select_set(socket, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %{} = set <- Sets.get(id) do
      entries = Sets.entries(set)

      socket =
        socket
        |> subscribe_once(id)
        |> assign(
          set: set,
          entries: entries,
          predecessors: nil,
          played: MapSet.new(),
          preflight: nil
        )
        |> push_event("dj_set", %{id: id})

      if track = active_track(socket) do
        Playback.update_now_playing_set(track.id, in_set_entry(socket, track.id) && id)
        push_hint(socket, Sets.live_hint(entries, track, nil))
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
      do: Playback.update_now_playing_set(socket.assigns.pointer_id, nil)

    socket
    |> assign(set: nil, entries: [], predecessors: nil, played: MapSet.new(), preflight: nil)
    |> push_event("dj_set", %{id: nil})
    |> push_hint(nil)
  end

  defp refresh_queue(socket, entries) do
    old_entries = socket.assigns.entries
    report = socket.assigns.preflight && Sets.preflight(entries)
    socket = assign(socket, entries: entries, preflight: report)

    outgoing = active_track(socket)

    if outgoing && outgoing.id == socket.assigns.pointer_id do
      predecessors =
        case Enum.split_while(old_entries, &(&1.track.id != outgoing.id)) do
          {_, []} -> socket.assigns.predecessors
          {before, _} -> Enum.map(Enum.reverse(before), & &1.track.id)
        end

      hint = Sets.live_hint(entries, outgoing, predecessors)
      socket |> assign(predecessors: predecessors) |> push_hint(hint)
    else
      socket
    end
  end

  # A Biblioteca fica sempre visível — carrega assim que estiver vazia (mount,
  # troca de lista ativa), não só quando a aba estava aberta.
  defp ensure_library_loaded(%{assigns: %{lib_tracks: []}} = socket),
    do: assign(socket, lib_tracks: search_library(socket.assigns.lib_query))

  defp ensure_library_loaded(socket), do: socket

  # O limite vai NA QUERY — sem ele, cada tecla materializava a biblioteca
  # inteira (com preloads) para ficar com 50.
  defp search_library(q) do
    filters =
      if q in [nil, ""], do: %{limit: @library_page}, else: %{search: q, limit: @library_page}

    TrackQuery.library(filters)
  end

  # Ids vêm do cliente: um id malformado não pode derrubar a LiveView (o
  # remount destruiria o áudio), e um id sumido vira nil, não crash.
  defp get_track(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, _} -> Tracks.get_with_song(id)
      :error -> nil
    end
  end

  defp get_track(_id), do: nil

  defp adopt_resync_set(socket, set_id) when is_binary(set_id) do
    with {:ok, id} <- Ecto.UUID.cast(set_id),
         %{} = set <- Sets.get(id) do
      socket |> subscribe_once(set.id) |> assign(set: set, entries: Sets.entries(set))
    else
      _ -> socket
    end
  end

  defp adopt_resync_set(socket, _set_id), do: socket

  defp subscribe_once(socket, set_id) do
    if MapSet.member?(socket.assigns.subscribed, set_id) do
      socket
    else
      if connected?(socket), do: Sets.subscribe_set(set_id)
      assign(socket, subscribed: MapSet.put(socket.assigns.subscribed, set_id))
    end
  end

  defp in_set_entry(%{assigns: %{set: nil}}, _id), do: nil

  defp in_set_entry(%{assigns: %{entries: entries}}, id),
    do: Enum.find(entries, &(&1.track.id == id))

  # Records a track as "played this set session" — a track goes here the moment
  # it hits a deck (load or transition), marking it in the Fila and Biblioteca.
  defp mark_played(socket, id) when is_binary(id),
    do: assign(socket, played: MapSet.put(socket.assigns.played, id))

  defp mark_played(socket, _id), do: socket

  # O DJ disparou a dica com a própria mão (tecla T / botão da viagem) ou deixou
  # a janela AUTO disparar depois de adiar — os dois são decisões humanas sobre
  # O PONTO, então o par aprende. "ended" (a faixa morreu) e "palette" (disparo
  # avulso da paleta, sem par do set) não ensinam nada.
  defp maybe_learn_fire_point(
         socket,
         %{"origin" => origin, "from_track_id" => from_id, "to_track_id" => to_id, "at_ms" => at}
       )
       when origin in ["hint", "window"] and is_binary(from_id) and is_integer(at) do
    with %{id: set_id} <- socket.assigns.set,
         {:ok, ms} <- Sets.learn_fire_point(set_id, to_id, from_id, at) do
      put_flash(socket, :info, "📌 Ponto aprendido — este par agora sai em #{format_ms(ms)}.")
    else
      _nothing_learned -> socket
    end
  end

  defp maybe_learn_fire_point(socket, _params), do: socket

  defp assign_deck(socket, "a", track), do: assign(socket, deck_a: track)
  defp assign_deck(socket, "b", track), do: assign(socket, deck_b: track)

  defp adopt_started_deck(socket, deck, id) do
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
        Playback.set_now_playing(%{track_id: id, set_id: nil})
        Playback.activate_quiet_mode()
        hint = resumed_removed_source_hint(socket, resuming?)

        {assign(socket,
           pointer_id: id,
           predecessors: if(resuming?, do: socket.assigns.predecessors)
         ), hint}

      _entry ->
        set = socket.assigns.set
        Playback.set_now_playing(%{track_id: id, set_id: set.id})
        Playback.activate_quiet_mode()

        {assign(socket, pointer_id: id, predecessors: nil), Sets.entry_after(set.id, id)}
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

  defp push_markers(socket, nil), do: socket

  defp push_markers(socket, track),
    do: push_event(socket, "dj_markers", %{track_id: track.id, markers: track.cue_points || []})

  defp assign_deck_by_id(socket, deck, id) do
    current = if deck == "a", do: socket.assigns.deck_a, else: socket.assigns.deck_b

    cond do
      current && current.id == id -> socket
      track = get_track(id) -> assign_deck(socket, deck, track)
      true -> socket
    end
  end

  defp active_track(%{assigns: %{active_deck: deck, pointer_id: id} = assigns})
       when deck in ["a", "b"] do
    case if(deck == "a", do: assigns.deck_a, else: assigns.deck_b) do
      %{id: ^id} = track -> track
      _prepared -> get_track(id)
    end
  end

  defp active_track(_socket), do: nil

  defp other_deck("a"), do: "b"
  defp other_deck("b"), do: "a"

  defp preflight_label(:arquivo_sumido), do: "arquivo sumido do disco"
  defp preflight_label(:fora_da_biblioteca), do: "fora da biblioteca"
  defp preflight_label(:sem_saida), do: "sem marcador de saída"
  defp preflight_label(:sem_bpm), do: "sem BPM"

  defp transition_to_ms(%{"to_ms" => ms}) when is_integer(ms) and ms > 0, do: ms
  defp transition_to_ms(_transition), do: 0

  defp track_payload(track) do
    {art_a, art_b} = cover_gradient(track.tag_artist)

    %{
      id: track.id,
      src: ~p"/audio/#{track.id}",
      title: track.tag_title || track.filename,
      artist: track.tag_artist,
      rel_path: track.rel_path,
      identity_key: Tuple.to_list(TrackIdentity.display_key(track)),
      bpm: Library.effective(track).bpm,
      duration_ms: track.duration_ms,
      markers: track.cue_points || [],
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

  defp clear_client_hint(socket),
    do: socket |> assign(hint: nil, hint_deck: nil) |> push_event("dj_hint_clear", %{})

  defp identify_hint(socket, hint) do
    Map.merge(hint, %{
      planned_track_id: hint.track.id,
      source_track_id: socket.assigns.pointer_id,
      set_id: socket.assigns.set && socket.assigns.set.id
    })
  end

  defp preserve_manual_hint(
         %{track: %{id: actual} = track, planned_track_id: planned} = current,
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
        transition: hint.transition && Map.put(hint.transition, "to_ms", nil)
    }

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

    if deck == other_deck(socket.assigns.active_deck) and match?(%{id: ^actual}, loaded),
      do: replace_hint_track(hint, loaded),
      else: hint
  end

  defp restore_manual_hint(_socket, hint, _manual), do: hint

  defp hint_boundary(hint), do: Map.take(hint, [:planned_track_id, :source_track_id, :set_id])

  defp same_hint?(
         %{track: %{id: id}, transition: transition} = current,
         %{track: %{id: id}, transition: transition} = new
       ),
       do: hint_boundary(current) == hint_boundary(new)

  defp same_hint?(_current, _new), do: false

  defp resumed_removed_source_hint(%{assigns: %{set: %{}}} = socket, true) do
    if track = active_track(socket),
      do: Sets.live_hint(Sets.entries(socket.assigns.set), track, socket.assigns.predecessors)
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

  attr :key, :string, required: true
  attr :label, :string, required: true
  attr :desc, :string, required: true
  attr :color, :string, required: true
  attr :compact, :boolean, default: false

  defp fire_chip(assigns) do
    ~H"""
    <button
      type="button"
      data-dj-fire={@key}
      title={@desc}
      disabled
      class={[
        "booth-feedback min-h-6 rounded-lg border border-white/8 bg-[#101218] font-bold uppercase disabled:opacity-35",
        (@compact && "px-1 py-1 text-[8px] tracking-normal") || "px-2 py-1 text-[9px] tracking-wider"
      ]}
      style={"--tc:#{@color};color:#{@color}"}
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
    <div id="dj-rehearsal" phx-update="ignore" class="px-3 pb-2">
      <span id="dj-passage-arrival" role="status" class="sr-only"></span>
      <button
        type="button"
        aria-haspopup="dialog"
        aria-controls="dj-rehearse-dialog"
        class="booth-feedback booth-press flex min-h-9 w-full items-center justify-center gap-1.5 rounded-md border border-white/10 px-3 text-body font-semibold text-ink-secondary hover:border-primary/50 hover:text-ink @min-[44rem]:w-auto @min-[60rem]:w-full"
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
        <button
          type="button"
          data-replay-final
          hidden
          disabled
          aria-describedby="dj-rehearse-status"
          class="mt-4 min-h-9 rounded-md border border-white/10 px-3 text-body font-semibold text-ink-secondary hover:border-primary/50 hover:text-ink disabled:opacity-40"
        >Ouvir do início no fone</button>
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

  defp bpm_text(bpm) when is_number(bpm), do: bpm |> round() |> Integer.to_string()
  defp bpm_text(_bpm), do: "—"

  defp recording_identity(assigns) do
    deck_tracks =
      Enum.reject([assigns.deck_a, assigns.deck_b, assigns.hint && assigns.hint.track], &is_nil/1)

    tracks = Enum.map(assigns.entries, & &1.track) ++ assigns.lib_tracks ++ deck_tracks
    TrackIdentity.ambiguous_ids(tracks)
  end

  defp empty_hint_label(%{set: nil}), do: "Sem próxima armada"
  defp empty_hint_label(%{entries: []}), do: "Set sem faixas"

  defp empty_hint_label(%{playing?: true, pointer_id: pointer, entries: entries}) do
    cond do
      List.last(entries).track.id == pointer -> "Última faixa do set"
      Enum.any?(entries, &(&1.track.id == pointer)) -> "Sem próxima armada"
      true -> "Faixa fora do set — sem próxima armada"
    end
  end

  defp empty_hint_label(_), do: "Sem próxima armada"

  defp hint_position(%{hint: nil}), do: nil

  defp hint_position(%{hint: %{track: track}, entries: entries}),
    do: Enum.find_value(entries, &(&1.track.id == track.id && &1.position))

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        ambiguous_ids: recording_identity(assigns),
        deck_ids: [
          {"a", assigns.deck_a && assigns.deck_a.id},
          {"b", assigns.deck_b && assigns.deck_b.id}
        ],
        hint_position: hint_position(assigns),
        empty_hint_label: empty_hint_label(assigns)
      )

    ~H"""
    <.app_shell flash={@flash} active={:discotecagem} socket={@socket} viewport>
      <div class="@container mx-auto max-w-[1600px] px-4 py-3 desk:flex desk:min-h-0 desk:w-full desk:flex-1 desk:flex-col desk:overflow-hidden desk:py-2">
        <div class="relative shrink-0">
          <header
            id="dj-preparation"
            class="grid items-center gap-x-4 gap-y-2 border-b border-white/8 pb-3 desk:pb-2 @min-[44rem]:grid-cols-[auto_minmax(0,1fr)] @min-[60rem]:grid-cols-[auto_minmax(0,1fr)_auto]"
          >
            <h1 class="text-[22px] font-semibold tracking-tight">Discotecagem</h1>
            <div
              role="group"
              aria-label="Preparação do set"
              class="flex min-w-0 items-center gap-1.5"
            >
              <form id="dj-set-picker" phx-change="select_set" class="min-w-0 flex-1 sm:max-w-64">
                <select
                  name="set_id"
                  aria-label="Escolher set"
                  title={@set && @set.name}
                  class="h-9 w-full min-w-0 truncate rounded-lg border border-white/10 bg-input px-2 text-body text-ink"
                >
                  <option value="">Escolher set…</option>
                  <option :for={s <- @sets} value={s.id} selected={@set && @set.id == s.id}>
                    {s.name}{if @set_health[s.id], do: " ⚠"}
                  </option>
                </select>
              </form>
              <button
                :if={@set}
                type="button"
                phx-click={if @preflight, do: "close_preflight", else: "preflight"}
                aria-expanded={to_string(!is_nil(@preflight))}
                aria-controls={@preflight && "dj-preflight"}
                title="Conferir arquivos, marcadores e BPM do set"
                class="booth-feedback booth-press inline-flex h-9 shrink-0 items-center gap-1.5 rounded-lg px-2 text-body-sm font-medium text-ink-secondary hover:bg-white/5 hover:text-ink aria-expanded:bg-primary/10 aria-expanded:text-primary"
              >
                <.icon name="hero-clipboard-document-check" class="dj-preflight-icon size-4" />
                Conferir
              </button>
            </div>
            <div
              role="group"
              aria-label="Transporte"
              class="flex flex-wrap items-center gap-1.5 @min-[44rem]:col-span-full @min-[60rem]:col-span-1 @min-[60rem]:justify-end"
            >
              <button
                :if={@set}
                type="button"
                phx-click="play_set"
                aria-label="Tocar set do início"
                title="Tocar set do início"
                disabled={@entries == [] or !@room_available?}
                aria-describedby={!@room_available? && "dj-out-recovery"}
                class="inline-flex h-9 items-center gap-1.5 rounded-lg bg-primary-deep px-3 text-body font-semibold text-white hover:bg-primary-deep/90 disabled:cursor-not-allowed disabled:opacity-40"
              >
                <.icon name="hero-play-solid" class="size-3.5" />
                <span class="dj-play-full-label">Tocar set do início</span>
                <span class="dj-play-short-label hidden">Do início</span>
              </button>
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
                title="Abrir fila, biblioteca e ferramentas"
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
            aria-label="Conferência do set"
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
                  @preflight.total == 0 -> "O set está vazio."
                  @preflight.issues == [] -> "#{@preflight.total} faixas conferidas. Tudo pronto."
                  true -> "#{length(@preflight.issues)} de #{@preflight.total} faixas com pendência"
                end}
              </p>
              <button
                type="button"
                phx-click="close_preflight"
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
          phx-hook=".DjConsole"
          data-auto={to_string(@auto?)}
          data-rail-tab={@rail_tab}
          class="mt-3 desk:relative desk:mt-2 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col"
        >
          <%!-- Modo Viagem: overlay em tela cheia com o essencial GIGANTE,
          dirigido pelo mesmo engine (o hook pinta; o servidor nunca toca). --%>
          <dialog
            id="dj-trip"
            aria-label="Modo viagem"
            phx-update="ignore"
            class="booth-sheet fixed inset-0 m-0 hidden h-dvh max-h-none w-screen max-w-none flex-col items-center justify-start gap-4 overflow-y-auto border-0 bg-base p-4 text-ink open:flex sm:justify-center-safe sm:gap-6 sm:p-8"
          >
            <div class="w-full min-w-0 max-w-4xl shrink-0 text-center">
              <div
                id="trip-now-live"
                role="status"
                aria-live="polite"
                aria-atomic="true"
                aria-label="Faixa atual"
              >
                <p
                  id="trip-transport-label"
                  class="text-caption uppercase tracking-[0.2em] text-ink-faint"
                >
                  Sem reprodução
                </p>
                <p
                  id="trip-title"
                  class="mt-2 break-words text-3xl font-bold leading-tight [overflow-wrap:anywhere] sm:text-5xl"
                >
                  —
                </p>
                <p
                  id="trip-artist"
                  class="mt-1 break-words text-xl text-ink-muted [overflow-wrap:anywhere] empty:hidden sm:text-2xl"
                >
                </p>
                <p
                  id="trip-version"
                  class="mt-1 break-words font-mono text-body-lg text-ink-secondary [overflow-wrap:anywhere] empty:hidden sm:text-lg"
                >
                </p>
              </div>
              <p id="trip-pos" class="mt-2 font-mono text-lg tabular-nums text-ink-faint empty:hidden">
              </p>
            </div>
            <div class="w-full min-w-0 max-w-3xl shrink-0 text-center">
              <p class="text-caption uppercase tracking-[0.2em] text-ink-faint">próxima</p>
              <div
                id="trip-next-live"
                role="status"
                aria-live="polite"
                aria-atomic="true"
                aria-label="Próxima faixa"
              >
                <p
                  id="trip-next"
                  class="mt-1 break-words text-xl font-semibold text-ink-secondary [overflow-wrap:anywhere] sm:text-2xl"
                >
                  —
                </p>
                <p
                  id="trip-next-artist"
                  class="mt-1 break-words text-body-lg text-ink-muted [overflow-wrap:anywhere] empty:hidden sm:text-lg"
                >
                </p>
                <p
                  id="trip-next-version"
                  class="mt-1 break-words font-mono text-body-lg text-ink-secondary [overflow-wrap:anywhere] empty:hidden sm:text-lg"
                >
                </p>
                <p
                  id="trip-next-transition"
                  class="mt-1 text-body-sm text-ink-muted empty:hidden sm:text-base"
                >
                </p>
              </div>
              <p id="trip-countdown" class="mt-1 font-mono text-3xl tabular-nums text-amber">—</p>
            </div>
            <div class="flex w-full max-w-3xl shrink-0 flex-col gap-3 sm:flex-row">
              <button
                type="button"
                data-trip="postpone"
                class="h-16 shrink-0 rounded-xl border border-white/15 text-lg font-bold text-ink hover:border-primary/50 sm:flex-1"
              >
                Adiar 15 s
              </button>
              <button
                type="button"
                data-trip="fire"
                class="h-16 shrink-0 rounded-xl bg-primary-deep text-lg font-bold text-white hover:bg-primary-deep/90 sm:flex-1"
              >
                Disparar <kbd class="font-mono text-body">(T)</kbd>
              </button>
              <button
                type="button"
                data-trip="cancel"
                class="h-16 shrink-0 rounded-xl border border-coral/40 text-lg font-bold text-coral hover:bg-coral/10 sm:flex-1"
              >
                Cancelar <kbd class="font-mono text-body">(X)</kbd>
              </button>
            </div>
            <div class="flex shrink-0 flex-wrap items-center justify-center gap-4">
              <button
                type="button"
                data-trip="auto"
                id="trip-auto"
                class="min-h-11 rounded-lg border border-white/15 px-4 py-2 text-body-sm font-semibold text-ink-secondary hover:text-ink"
              >
                AUTO
              </button>
              <button
                type="button"
                data-trip="off"
                autofocus
                class="booth-feedback booth-press min-h-11 rounded-lg border border-white/15 px-4 py-2 text-body-sm font-semibold text-ink-secondary hover:text-ink"
              >
                Sair do modo viagem
              </button>
            </div>
          </dialog>

          <%!-- Resposta visual dos atalhos: pílula temporária sobre o console
          (o hook escreve e esconde sozinho — o servidor nunca toca aqui). --%>
          <div
            id="dj-toast"
            phx-update="ignore"
            data-show="false"
            class="pointer-events-none fixed left-1/2 top-14 z-50 -translate-x-1/2 rounded-full border border-white/10 bg-input/95 px-4 py-2 text-[12px] font-semibold text-ink shadow-lg shadow-black/50 backdrop-blur data-[show=false]:opacity-0"
          >
          </div>
          <div
            id="dj-waves"
            phx-update="ignore"
            class="mb-2 divide-y divide-white/8 overflow-hidden rounded-xl border border-white/8 bg-deep desk:shrink-0"
          >
            <div :for={d <- ["a", "b"]} class="grid grid-cols-[5rem_minmax(0,1fr)] items-stretch">
              <div class="flex min-w-0 flex-col justify-center border-r border-white/8 bg-surface px-2">
                <span class={[
                  "text-[9px] font-bold uppercase tracking-wider",
                  if(d == "a", do: "text-primary", else: "text-info")
                ]}>
                  Deck {String.upcase(d)}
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
                class="block h-11 w-full cursor-crosshair desk:h-8"
              ></canvas>
            </div>
          </div>

          <div class="grid gap-x-3 gap-y-2 @min-[48rem]:grid-cols-[minmax(0,1fr)_200px_minmax(0,1fr)] desk:shrink-0 desk:grid-cols-[minmax(0,1fr)_200px_minmax(0,1fr)]">
            <.deck_panel
              d="a"
              track={@deck_a}
              set_id={@set && @set.id}
              active={@playing? and @active_deck == "a"}
              accent="#8b7bf0"
            />
            <.mixer
              hint={@hint}
              hint_deck={@hint_deck}
              hint_position={@hint_position}
              empty_hint_label={@empty_hint_label}
            />
            <.deck_panel
              d="b"
              track={@deck_b}
              set_id={@set && @set.id}
              active={@playing? and @active_deck == "b"}
              accent="#2d9cff"
            />
          </div>
          <div id="dj-workspace-dock" class="desk:flex desk:min-h-0 desk:flex-1 desk:flex-col">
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
              class="mt-3 grid items-start gap-3 @min-[44rem]:grid-cols-2 desk:mt-2 desk:min-h-0 desk:flex-1 desk:grid-cols-[minmax(13rem,1fr)_minmax(0,1.5fr)_minmax(0,1.5fr)] desk:grid-rows-[minmax(0,1fr)] desk:items-stretch"
            >
              <section
                id="dj-tools"
                aria-label="Ferramentas da cabine"
                class="min-w-0 space-y-2 @min-[44rem]:col-span-2 desk:@container desk:relative desk:col-span-1 desk:flex desk:min-h-0 desk:items-start desk:gap-0 desk:space-y-0 desk:rounded-xl desk:border desk:border-white/8 desk:bg-surface"
              >
                <details
                  id="dj-details-trans"
                  name="dj-tools"
                  phx-mounted={JS.ignore_attributes("open")}
                  open
                  class="group/transitions rounded-xl border border-white/8 bg-surface desk:min-w-0 desk:flex-1 desk:rounded-none desk:border-0 desk:bg-transparent"
                >
                  <summary class="booth-feedback flex cursor-pointer list-none items-center justify-between gap-2 rounded-md px-3 py-2 desk:h-9 desk:justify-center desk:px-1 desk:py-0 desk:group-open/transitions:bg-primary/10">
                    <h2
                      class="text-[10px] font-bold uppercase tracking-wider text-ink-secondary group-open/transitions:text-primary"
                      title="Teclado: T dispara a próxima · W adia +1s (segure) · X cancela · A auto · ←→ crossfader"
                    >
                      Transições
                    </h2>
                    <span
                      class="hero-chevron-down size-3.5 text-ink-muted group-open/transitions:rotate-180 desk:hidden"
                      aria-hidden="true"
                    />
                  </summary>
                  <div class="booth-panel dj-tool-body desk:absolute desk:inset-x-0 desk:top-9 desk:bottom-0 desk:min-w-0 desk:overflow-y-auto desk:overscroll-contain desk:border-t desk:border-white/8 desk:pt-2">
                    <div class="flex flex-wrap items-center justify-between gap-2 px-3 pb-2">
                      <span
                        id="dj-tdir-wrap"
                        phx-update="ignore"
                        class="rounded-md bg-white/5 px-2 py-0.5 font-mono text-[11px]"
                        title="Deck no ar (lado do crossfader) ▸ deck de destino"
                      >
                        <span id="dj-tdir" class="text-ink-muted">—</span>
                      </span>

                      <span
                        id="dj-tlen-wrap"
                        phx-update="ignore"
                        class="flex min-w-0 items-center gap-1"
                        title="Comprimento das transições (segundos, aceita quebrado)"
                      >
                        <input
                          id="dj-tlen"
                          type="range"
                          min="1.5"
                          max="20"
                          step="0.1"
                          value="8"
                          aria-label="Comprimento das transições"
                          class="h-6 w-14 cursor-pointer"
                          style="accent-color:#8b7bf0"
                        />
                        <input
                          id="dj-tlen-num"
                          type="number"
                          min="1.5"
                          max="20"
                          step="0.1"
                          value="8"
                          aria-label="Comprimento em segundos"
                          class="w-8 border-0 bg-transparent p-0 text-right font-mono text-[10px] text-ink-secondary [appearance:textfield] [&::-webkit-inner-spin-button]:appearance-none"
                        />
                        <span class="text-[9px] text-ink-faint">s</span>
                      </span>
                      <span class="whitespace-nowrap text-[9px] text-ink-faint">
                        {if @auto?, do: "AUTO fura a fila", else: "clique dispara"}
                      </span>
                    </div>
                    <.rehearsal_panel />
                    <div
                      id="dj-transitions"
                      phx-update="ignore"
                      class="grid gap-2 px-3 pb-2 @min-[44rem]:grid-cols-2 @min-[60rem]:grid-cols-1 desk:grid-cols-1"
                    >
                      <div class="grid grid-cols-2 gap-1 @min-[44rem]:grid-cols-4 @min-[60rem]:grid-cols-2 desk:grid-cols-2 desk:@min-[14rem]:grid-cols-4">
                        <.fire_chip
                          :for={{key, label, desc, color} <- transition_buttons(:classicas)}
                          key={key}
                          label={label}
                          desc={desc}
                          color={color}
                        />
                      </div>
                      <div class="border-t border-white/8 pt-1 @min-[44rem]:border-l @min-[44rem]:border-t-0 @min-[44rem]:pt-0 @min-[44rem]:pl-2 @min-[60rem]:border-l-0 @min-[60rem]:border-t @min-[60rem]:pt-1 @min-[60rem]:pl-0 desk:border-l-0 desk:border-t desk:pt-1 desk:pl-0">
                        <p class="mb-1 text-[8px] font-bold uppercase tracking-[0.18em] text-ink-faint">
                          Scratch
                        </p>
                        <div class="grid grid-cols-5 gap-1">
                          <.fire_chip
                            :for={{key, label, desc, color} <- transition_buttons(:scratch)}
                            key={key}
                            label={label}
                            desc={desc}
                            color={color}
                            compact
                          />
                        </div>
                      </div>
                    </div>
                    <div class="px-3">
                      <BeatgridWeb.PassageScore.result
                        id="dj-program-score"
                        title="Última troca medida na pista"
                        identify
                      />
                    </div>
                  </div>
                </details>
                <details
                  id="dj-details-scratch"
                  name="dj-tools"
                  phx-mounted={JS.ignore_attributes("open")}
                  class="group/scratch rounded-xl border border-white/8 bg-surface desk:min-w-0 desk:flex-1 desk:rounded-none desk:border-0 desk:bg-transparent"
                >
                  <summary class="booth-feedback flex cursor-pointer list-none items-center justify-between gap-2 rounded-md px-3 py-2 desk:h-9 desk:justify-center desk:px-1 desk:py-0 desk:group-open/scratch:bg-primary/10">
                    <h2 class="text-[10px] font-bold uppercase tracking-wider text-ink-secondary group-open/scratch:text-primary">
                      Scratch
                    </h2>
                    <span
                      class="hero-chevron-down size-3.5 text-ink-muted group-open/scratch:rotate-180 desk:hidden"
                      aria-hidden="true"
                    />
                  </summary>
                  <div class="booth-panel dj-tool-body desk:absolute desk:inset-x-0 desk:top-9 desk:bottom-0 desk:min-w-0 desk:overflow-y-auto desk:overscroll-contain desk:border-t desk:border-white/8 desk:pt-2">
                    <div class="flex items-center justify-between px-3 pb-2">
                      <span class="text-caption text-ink-muted">Deck alvo</span>
                      <span
                        id="dj-scratch-target"
                        phx-update="ignore"
                        class="rounded bg-white/5 px-1.5 py-0.5 font-mono text-[10px] text-ink-muted"
                        title="Disco que vai ser arranhado (o que não está no ar)"
                      >
                        —
                      </span>
                    </div>
                    <div id="dj-scratch" phx-update="ignore" class="flex flex-col gap-2 px-3 pb-3">
                      <div class="grid grid-cols-3 gap-1">
                        <button
                          :for={
                            {k, lab} <- [{"baby", "Baby"}, {"transform", "Trans"}, {"chop", "Chop"}]
                          }
                          type="button"
                          data-dj-scratch-pat={k}
                          data-on={to_string(k == "baby")}
                          title={"Padrão " <> lab}
                          class="dj-scratch-pat min-h-6 rounded-md border border-white/8 bg-[#101218] px-1 py-1 text-[9px] font-bold uppercase tracking-wider text-ink-faint transition-colors"
                        >
                          {lab}
                        </button>
                      </div>
                      <button
                        id="dj-scratch-pad"
                        type="button"
                        data-on="false"
                        title="Segure para arranhar o disco parado — solte para voltar"
                        class="flex h-11 select-none items-center justify-center rounded-lg border border-primary/40 bg-primary/10 text-[10px] font-bold uppercase tracking-[0.14em] text-primary"
                      >
                        Segurar p/ scratch
                      </button>
                      <div class="flex items-center gap-2">
                        <span class="w-6 text-[8px] font-bold uppercase tracking-wider text-ink-faint">
                          Vel
                        </span>
                        <input
                          id="dj-scratch-rate"
                          type="range"
                          min="1"
                          max="8"
                          step="0.1"
                          value="3"
                          aria-label="Velocidade do scratch"
                          class="h-1 flex-1 cursor-pointer"
                          style="accent-color:#8b7bf0"
                        />
                      </div>
                      <div>
                        <div class="flex justify-between text-[8px] font-bold">
                          <span style="color:#8b7bf0">A</span>
                          <span class="uppercase tracking-[0.16em] text-ink-faint">Crossfader</span>
                          <span style="color:#2d9cff">B</span>
                        </div>
                        <input
                          id="dj-scratch-xfader"
                          type="range"
                          min="0"
                          max="100"
                          value="50"
                          aria-label="Crossfader do scratch"
                          class="mt-0.5 w-full cursor-pointer"
                          style="accent-color:#e6e9f2"
                        />
                      </div>
                    </div>
                  </div>
                </details>
                <details
                  id="dj-details-midi"
                  name="dj-tools"
                  phx-mounted={JS.ignore_attributes("open")}
                  class="group/midi rounded-xl border border-white/8 bg-surface desk:min-w-0 desk:flex-1 desk:rounded-none desk:border-0 desk:bg-transparent"
                >
                  <summary
                    class="booth-feedback flex cursor-pointer list-none items-center gap-2 rounded-md px-3 py-2 desk:h-9 desk:justify-center desk:gap-1 desk:px-1 desk:py-0 desk:group-open/midi:bg-primary/10"
                    title="Controladora & fone · Eventos — clique para abrir"
                  >
                    <span
                      class="hero-adjustments-vertical size-4 shrink-0 text-ink-muted desk:hidden"
                      aria-hidden="true"
                    />
                    <span class="flex-1 text-[9px] font-bold uppercase tracking-wider text-ink-secondary group-open/midi:text-primary desk:flex-none"><span class="desk:hidden">Controladora · Eventos</span><span class="hidden desk:inline">MIDI · Fone</span></span>
                    <span class={[
                      "size-2 rounded-full",
                      @midi.connected && "bg-green",
                      !@midi.connected && "bg-white/20"
                    ]}></span>
                  </summary>
                  <div class="booth-panel dj-tool-body max-h-[220px] overflow-auto border-t border-white/6 desk:absolute desk:inset-x-0 desk:top-9 desk:bottom-0 desk:min-w-0 desk:max-h-none desk:overflow-y-auto desk:overscroll-contain">
                    <.midi_panel midi={@midi} />
                    <div class="border-t border-white/6 px-3 py-3">
                      <h3 class="text-[10px] font-bold uppercase tracking-[0.14em] text-ink-secondary">
                        Eventos
                      </h3>
                      <div
                        id="dj-log"
                        phx-update="ignore"
                        class="mt-1 flex max-h-24 flex-col gap-0.5 overflow-auto font-mono text-[10px] leading-relaxed text-ink-muted"
                      >
                        <p class="text-ink-faint">— mesa pronta —</p>
                      </div>
                    </div>
                  </div>
                </details>
              </section>
              <.queue_panel
                set={@set}
                entries={@entries}
                pointer_id={@active_deck && @pointer_id}
                playing={@playing?}
                hint={@hint}
                ambiguous_ids={@ambiguous_ids}
                deck_ids={@deck_ids}
                rail_tab={@rail_tab}
                played={@played}
              />
              <.library_panel
                set_id={@set && @set.id}
                rail_tab={@rail_tab}
                lib_query={@lib_query}
                lib_tracks={@lib_tracks}
                ambiguous_ids={@ambiguous_ids}
                deck_ids={@deck_ids}
                played={@played}
                member_ids={@entries |> MapSet.new(& &1.track.id)}
              />
            </div>
          </div>

          <div id="dj-audio-rack" phx-update="ignore">
            <audio id="dj-audio-a" preload="auto" class="hidden"></audio>
            <audio id="dj-audio-b" preload="auto" class="hidden"></audio>
          </div>
        </div>
      </div>

      <style>
        #dj-tools > details:not([open]) > .dj-tool-body {
          display: none;
        }
        /* Shorter desktop windows keep the same transport and waveform targets:
           split the waveform lanes horizontally and use one preparation row. */
        @media (min-width: 64rem) and (min-height: 36rem) and (max-height: 40rem) {
          #dj-preparation {
            grid-template-columns: auto minmax(0, 1fr) auto;
          }
          #dj-preparation [aria-label="Transporte"] {
            grid-column: auto;
            justify-content: flex-end;
          }
          #dj-waves {
            display: grid;
            grid-template-columns: repeat(2, minmax(0, 1fr));
          }
          #dj-waves > div {
            border-block-end-width: 0;
            border-block-start-width: 0;
          }
          #dj-waves > div + div {
            border-left: 1px solid rgba(255, 255, 255, 0.08);
          }
          /* Long loaded metadata or the sticky player can consume the list
             viewport at this height. Keep the booth visible and expose its
             mounted dock explicitly, consistently in every short window. */
          #dj-preparation .dj-play-full-label,
          #dj-preparation .dj-preflight-icon {
            display: none;
          }
          #dj-preparation .dj-play-short-label {
            display: inline;
          }
          #dj-workspace-expand {
            display: inline-flex;
          }
          #dj-workspace-dock {
            display: none;
          }
          #dj-workspace-expand[aria-expanded="true"] .dj-workspace-open-label {
            display: none;
          }
          #dj-workspace-expand[aria-expanded="true"] .dj-workspace-close-label {
            display: flex;
          }
          #workspace-content:has(#dj-workspace-expand[aria-expanded="true"]) #dj-workspace-dock {
            position: absolute;
            inset-inline: 0;
            bottom: 0;
            z-index: 10;
            display: flex;
            height: min(18rem, 100%);
            flex-direction: column;
            gap: 0.25rem;
            padding: 0.5rem;
            border: 1px solid var(--border-strong);
            border-radius: var(--radius-xl);
            background: var(--surface);
            box-shadow: var(--shadow-elevated);
          }
          #workspace-content:has(#dj-workspace-expand[aria-expanded="true"]) #dj-workspace-collapse {
            display: inline-flex;
          }
          #workspace-content:has(#dj-workspace-expand[aria-expanded="true"]) #dj-workspaces {
            margin-top: 0;
          }
        }
        @media (min-width: 64rem) and (min-height: 36rem) and (max-height: 40rem) and (prefers-reduced-motion: no-preference) {
          #workspace-content:has(#dj-workspace-expand[aria-expanded="true"]) #dj-workspace-dock {
            animation: booth-sheet-in var(--motion-sheet) var(--motion-out) both;
          }
        }
        @media (prefers-reduced-motion: no-preference) {
          #dj-preflight {
            animation: booth-sheet-in var(--motion-disclosure) var(--motion-out) both;
          }
          #dj-toast {
            transition: opacity var(--motion-disclosure) var(--motion-out);
          }
          #dj-toast[data-show="false"] {
            transition-duration: var(--motion-feedback);
          }
          .dj-wave-status[data-state="loading"]::after {
            content: "";
            position: absolute;
            bottom: -2px;
            left: 0;
            width: 0.75rem;
            height: 2px;
            background: currentColor;
            animation: dj-buffer-activity 750ms cubic-bezier(0.45, 0, 0.55, 1) alternate infinite;
          }
          @keyframes dj-buffer-activity {
            to {
              transform: translateX(1.5rem);
            }
          }
        }
        #dj-echo-light[data-on="true"] {
          background: #ffb020;
          box-shadow: 0 0 12px #ffb020, 0 0 3px #ffb020;
        }
        #dj-transitions button:not(:disabled) {
          cursor: pointer;
        }
        #dj-transitions button:not(:disabled):hover {
          border-color: var(--tc);
          background: color-mix(in srgb, var(--tc) 10%, #101218);
          box-shadow: 0 0 14px color-mix(in srgb, var(--tc) 25%, transparent);
        }
        summary::-webkit-details-marker {
          display: none;
        }
        #dj-console details > summary:hover {
          background: rgba(255, 255, 255, 0.03);
        }
        #dj-pfl-a[aria-pressed="true"],
        #dj-pfl-b[aria-pressed="true"] {
          border-color: #ffb020;
          color: #ffb020;
          background: rgba(255, 176, 32, 0.12);
          box-shadow: 0 0 10px rgba(255, 176, 32, 0.35);
        }
        [id^="dj-loop-"][aria-pressed="true"] {
          border-color: #5ad1a0;
          color: #5ad1a0;
          background: rgba(90, 209, 160, 0.12);
          box-shadow: 0 0 8px rgba(90, 209, 160, 0.3);
        }
        [id^="dj-vinil-"][data-on="true"] {
          border-color: #8b7bf0;
          color: #8b7bf0;
          background: rgba(139, 123, 240, 0.12);
        }
        #dj-xfader-curve[data-on="true"] {
          border-color: #ff5d6c;
          color: #ff5d6c;
          background: rgba(255, 93, 108, 0.12);
        }
        .dj-scratch-pat[data-on="true"] {
          border-color: #8b7bf0;
          color: #8b7bf0;
          background: rgba(139, 123, 240, 0.16);
        }
        #dj-scratch-pad[data-on="true"] {
          border-color: #8b7bf0;
          background: rgba(139, 123, 240, 0.35);
          color: #fff;
          box-shadow: 0 0 18px rgba(139, 123, 240, 0.5);
        }
        [id^="dj-jog-"].dj-scratching {
          box-shadow: 0 0 0 2px #8b7bf0, 0 0 20px rgba(139, 123, 240, 0.6);
          border-radius: 9999px;
        }
        .dj-knob-face {
          box-shadow:
            inset 0 0 0 1px rgba(255, 255, 255, 0.05),
            0 2px 6px rgba(0, 0, 0, 0.5);
        }
        .dj-knob-hub {
          box-shadow: inset 0 1px 2px rgba(0, 0, 0, 0.7);
        }
        .dj-knob-native {
          -webkit-appearance: none;
          appearance: none;
          margin: 0;
          touch-action: none;
        }
        .dj-knob-native::-webkit-slider-thumb {
          -webkit-appearance: none;
          appearance: none;
        }
        .dj-knob-dial:has(.dj-knob-native:focus-visible) {
          border-radius: 9999px;
          outline: 2px solid var(--focus-ring);
          outline-offset: 2px;
        }
      </style>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".DjConsole">
        import {createEngine} from "@/js/dj/engine.js"
        import {activateHeadphones, headphoneOutput, separateOutputs, unlockOutputNames, watchRoomOutput} from "@/js/dj/outputs.js"
        import {paintDeckStatus, paintLoopRegion, paintPitchWait, syncFeedback} from "@/js/dj/deck_status.js"
        import {tripVersionPath, tripTransportLabel, tripTransitionLabel} from "@/js/dj/trip_identity.js"
        import {hotCues} from "@/js/dj/hot_cues.js"
        import {mountRehearsal} from "@/js/dj/rehearsal_panel.js"
        import {mountBoothKeyboard} from "@/js/dj/booth_keyboard.js"
        import {wireJogDrag} from "@/js/dj/jog_drag.js"
        import {mountPassageScore} from "@/js/dj/passage_score_view.js"
        import {scorePassage} from "@/js/dj/passage_score.js"
        import {passageClock} from "@/js/dj/passage_clock.js"
        import {loadPeaks, mountDeckWave} from "@/js/dj/waveform.js"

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
        const fmt = (ms) => {
          if (ms == null || !isFinite(ms)) return "0:00"
          const t = Math.max(Math.floor(ms / 1000), 0)
          return `${Math.floor(t / 60)}:${String(t % 60).padStart(2, "0")}`
        }

        export default {
          mounted() {
            this.setId = this.el.dataset.setId || null
            this.tracks = {a: null, b: null}
            this.waves = {a: null, b: null}
            this.jogDrags = []
            this.reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)")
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

            // ── formas de onda (estilo Serato: playhead fixo, a onda corre) ──
            this.waveViews = {a: mountDeckWave(byId("dj-wave-a")), b: mountDeckWave(byId("dj-wave-b"))}
            this.sizeWaves = () => {
              const dpr = window.devicePixelRatio || 1
              this.waveViews.a.resize(dpr)
              this.waveViews.b.resize(dpr)
            }
            this.sizeWaves()
            window.addEventListener("resize", this.sizeWaves)
            for (const d of ["a", "b"]) {
              byId(`dj-wave-${d}`).addEventListener("click", (e) => {
                const deck = this.engine.decks[d]
                if (deck.trackId == null) return
                const rect = e.currentTarget.getBoundingClientRect()
                const dtS = ((e.clientX - rect.left) / rect.width - 0.5) * waveWindow(deck)
                this.engine.cueTo(d, (deck.platterTime() + dtS) * 1000)
              })
            }

            const masterPeak = byId("dj-master-peak")
            this.engine = createEngine({
              deckElA: byId("dj-audio-a"),
              deckElB: byId("dj-audio-b"),
              callbacks: {
                deckStarted: ({deck, trackId}) => {
                  this.lastPlayedId = trackId
                  this.pushEvent("deck_started", {deck, track_id: trackId})
                  window.dispatchEvent(new CustomEvent("beatgrid:playing", {detail: {source: "dj-console"}}))
                },
                transitionStarted: ({fromTrackId, toTrackId, type, deck, mode, origin, atMs}) => {
                  this.rehearsal?.stop()
                  this.hint = null
                  this.lastPlayedId = toTrackId
                  this.pushEvent("transition_started", {
                    from_track_id: fromTrackId, to_track_id: toTrackId, type, deck,
                    origin, at_ms: atMs,
                  })
                  const tag = origin === "rehearsal" ? " (ensaio)" : mode === "manual" ? " (manual)" : ""
                  const name = origin === "rehearsal" ? this.rehearsal.name(type, true) : type.toUpperCase()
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
                  this.programScore.show(result, {reference: {pair}})
                },
                roomScore: ({data, reference}) => this.roomScore.show(data ? scorePassage(data) :
                  {score: null, metrics: [], summary: "O trecho da pista não foi medido por inteiro."}, {reference}),
                dropUnavailable: () => this.notice("O efeito não ficou pronto. A faixa entrou em corte."),
                entryRefused: ({deck}) => this.notice(`O deck ${deck.toUpperCase()} não começou a tocar. Tente a passagem de novo.`),
                transitionCancelled: ({trackId, deck}) => {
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
                  const x = byId("dj-xfader")
                  if (x && Number(x.value) !== v) x.value = v
                  // The scratch panel mirrors the same crossfader (patterns chop it).
                  const sx = byId("dj-scratch-xfader")
                  if (sx && Number(sx.value) !== v) sx.value = v
                },
                scratchEnded: ({deck}) => {
                  // The engine tore the scratch down (load/transition took over)
                  // — un-light the pad so it never lies about being held.
                  if (this.scratchDeck === deck) {
                    const pad = byId("dj-scratch-pad")
                    if (pad) pad.dataset.on = "false"
                    this.scratchDeck = null
                  }
                },
                echoState: ({on, delayMs}) => {
                  const light = byId("dj-echo-light")
                  if (light) light.dataset.on = on ? "true" : "false"
                  if (on) this.log(`eco ligado — delay ${delayMs}ms`)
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
                loopState: ({deck, on, beats}) => {
                  for (const b of [1, 2, 4, 8]) {
                    const chip = byId(`dj-loop-${deck}-${b}`)
                    if (chip) chip.setAttribute("aria-pressed", String(on && beats === b))
                  }
                  paintLoopRegion(byId(`dj-loopregion-${deck}`), this.engine.decks[deck])
                  if (on) {
                    this.log(
                      `loop ${beats ? beats + (beats === 1 ? " tempo" : " tempos") : "manual"} no deck ${deck.toUpperCase()}`
                    )
                  }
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
            this.programScore = mountPassageScore(byId("dj-program-score"))
            this.roomScore = mountPassageScore(byId("dj-room-score"))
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
              if (id !== this.setId) this.engine.disarmPassage()
              this.setId = id
              if (this.pendingLoad?.autoplay && this.pendingLoad.set_id !== id) {
                this.pendingLoad = null
              }
            })
            this.handleEvent("dj_markers", ({track_id, markers}) => {
              for (const request of [this.pendingLoad, this.pendingHint, this.hint]) {
                if (request?.track.id === track_id) request.track.markers = markers
              }
              for (const d of ["a", "b"]) {
                const track = this.tracks[d]
                if (track?.id !== track_id) continue
                track.markers = markers
                this.renderMarkers(d, track)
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
            this.handleEvent("dj_stop", () => {
              this.engine.stopAll()
              this.lastPlayedId = null
              this.hint = null
              this.pendingHint = null
              this.pendingLoad = null
            })

            for (const d of ["a", "b"]) {
              byId(`dj-play-${d}`).addEventListener("click", () => this.engine.playPause(d))
              byId(`dj-pfl-${d}`).addEventListener("click", () => this.engine.togglePfl(d))
              this.wireCue(d)
              byId(`dj-sync-${d}`).addEventListener("click", () => this.applySync(d))
              byId(`dj-strip-${d}`).addEventListener("click", (e) => {
                const duration = this.engine.decks[d].el.duration
                if (!Number.isFinite(duration)) return
                const rect = e.currentTarget.getBoundingClientRect()
                this.engine.cueTo(d, ((e.clientX - rect.left) / rect.width) * duration * 1000)
              })
              byId(`dj-pitch-${d}`).addEventListener("input", (e) =>
                this.applyPitch(d, Number(e.target.value) / 100)
              )
              byId(`dj-level-${d}`).addEventListener("input", (e) =>
                this.engine.setDeckLevel(d, Number(e.target.value) / 100)
              )
              for (let n = 1; n <= 4; n++) {
                byId(`dj-pad-${d}-${n}`).addEventListener("click", (e) => {
                  const ms = e.currentTarget.dataset.ms
                  if (ms != null && ms !== "") this.engine.cueTo(d, Number(ms))
                })
              }
              for (const beats of [1, 2, 4, 8]) {
                byId(`dj-loop-${d}-${beats}`).addEventListener("click", () =>
                  this.engine.beatLoop(d, beats)
                )
              }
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
            byId("dj-punch").addEventListener("input", (e) =>
              this.engine.setPunch(Number(e.target.value) / 100)
            )
            byId("dj-xfader").addEventListener("input", (e) =>
              this.engine.setCrossfader(Number(e.target.value) / 100)
            )
            // Solta o foco ao largar o knob — o guard de activeElement travava
            // o espelhamento das transições automáticas depois de um clique.
            byId("dj-xfader").addEventListener("pointerup", (e) => e.target.blur())

            // Curva do crossfader: Suave (equal-power, pra mixar) ↔ Seco (corte
            // pra scratch — o deck cortado silencia rápido ao sair da beira). Só
            // afeta o crossfader manual; as transições disparadas seguem suaves.
            // Persistida no localStorage; reaplica no mount.
            const curveBtn = byId("dj-xfader-curve")
            if (curveBtn) {
              const applyCurve = (sharp) => {
                curveBtn.dataset.on = sharp ? "true" : "false"
                curveBtn.textContent = sharp ? "curva: seco" : "curva: suave"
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
            for (const btn of this.fireBtns) {
              btn.addEventListener("click", () => {
                const res = this.engine.fireManual(btn.dataset.djFire)
                if (!res.ok) this.log(FIRE_ERRORS[res.reason] || "transição indisponível")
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

            this.releaseKeyboard = mountBoothKeyboard(this, byId("dj-rehearse-dialog"))

            // Modo Viagem: mesmo engine, tela limpa — os botões gigantes chamam
            // as MESMAS ações do teclado (o botão de adiar salta 15s; a tecla W
            // continua fina, +1s). Delegado no document: o toggle vive em DOM
            // do LiveView e um patch derrubaria um listener direto.
            this.onTripClick = (e) => {
              const trip = byId("dj-trip")
              if (!trip) return
              if (e.target.closest("#dj-trip-toggle")) {
                if (!trip.open) trip.showModal()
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

            // Return focus to the booth shortcuts after picking the set.
            // Delegado no document para sobreviver aos patches do LiveView.
            this.onSetPicked = (e) => {
              if (e.target && e.target.name === "set_id") e.target.blur()
            }
            document.addEventListener("change", this.onSetPicked)
            // Loop de pintura: SÓ espelha a UI — o áudio nunca depende dele.
            const tick = () => {
              this.raf = requestAnimationFrame(tick)
              const levels = this.engine.levels()
              this.setMeter("dj-meter-a", levels.a)
              this.setMeter("dj-meter-m", levels.master)
              this.setMeter("dj-meter-b", levels.b)
              this.paintDeck("a")
              this.paintDeck("b")
              this.paintWaves()
              this.rehearsal.update()
              this.paintCountdown()
              this.paintTrip()
              this.paintTransitions()
              this.paintScratchTarget()
              if (this.pendingHint) this.armHint(this.pendingHint)
            }
            this.raf = requestAnimationFrame(tick)
          },

          reconnected() {
            // O servidor remontou zerado: manda a verdade do cliente — set,
            // AUTO e o que segue tocando.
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
              set_id: this.setId || null,
            })
          },

          destroyed() {
            cancelAnimationFrame(this.raf)
            this.programScore.destroy()
            this.roomScore.destroy()
            this.rehearsal.destroy()
            this.outputEvents.abort()
            this.disconnectHeadphones()
            window.removeEventListener("resize", this.sizeWaves)
            this.waveViews.a.destroy()
            this.waveViews.b.destroy()
            window.removeEventListener("dj:midi", this.onMidi)
            window.removeEventListener("dj:pfl-sync", this.onPflSync)
            window.removeEventListener("beatgrid:playing", this.onForeignPlay)
            this.releaseKeyboard()
            document.removeEventListener("click", this.onTripClick)
            document.removeEventListener("change", this.onSetPicked)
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
                ? `🤝 respiro de ${seconds}s ao fim da faixa`
                : `🤝 respiro esticado — próxima em ${seconds}s`)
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

          actAuto() {
            this._autoKeyAt = performance.now()
            this.pushEvent("toggle_auto", {})
          },

          // A pílula de notificação sobre o console: um aviso por vez, some
          // sozinha — a resposta imediata dos atalhos (o log guarda a história).
          toast(msg) {
            const el = byId("dj-toast")
            if (!el) return
            el.textContent = msg
            el.dataset.show = "true"
            clearTimeout(this._toastTimer)
            this._toastTimer = setTimeout(() => {
              el.dataset.show = "false"
            }, 2800)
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
            if (deck === false) {
              // O deck ocioso ainda solta a cauda da transição anterior — o loop
              // de pintura tenta de novo até ele liberar.
              this.pendingHint = hint
              return
            }
            this.pendingHint = null
            this.hint = {...hint, deck}
            this.tracks[deck] = hint.track
            this.renderDeckStatics(deck, hint.track)
            this.loadWave(deck, hint.track)
            this.pushEvent("hint_armed", {deck, track_id: hint.track.id})
            this.log(`próxima armada no deck ${deck.toUpperCase()}: ${hint.track.title}`)
          },

          // Executa uma carga vinda do servidor; false = deck ainda audível.
          applyLoad({deck, track, autoplay, at_ms}) {
            if (!this.engine.loadDeck(deck, track, {autoplay, atMs: at_ms || 0})) return false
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
            byId(`dj-loops-${d}`).disabled = true
            this.setVinyl(d, null)
            const marks = byId(`dj-marks-${d}`)
            if (marks) marks.innerHTML = ""
            for (let n = 1; n <= 4; n++) {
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
            const fireMs = snap.auto ? this.engine.firePointMs() : null
            for (const d of ["a", "b"]) {
              const deck = this.engine.decks[d]
              const track = this.tracks[d]
              const markers = track?.markers
              const intro = markers?.find(m => m.type === "intro") || markers?.find(m => m.type !== "outro")
              const wave = this.waves[d]
              const failed = wave && wave.failed
              // Follow the scratch read-head so the wave scrolls WITH the scratch
              // (the media clock is frozen while scratching — the wave looked stuck).
              const scratchS = this.engine.scratchPosSec(d)
              this.waveViews[d].draw({
                entry: failed ? null : wave,
                posS: scratchS ?? deck.platterTime(),
                playing: deck.audible() || scratchS != null,
                accent: ACCENTS[d],
                windowS: waveWindow(deck),
                bpm: deck.bpm,
                gridPhaseMs: intro ? intro.ms : 0,
                markers,
                loop: this.engine.loopState(d),
                fireMs: d === snap.activeDeck ? fireMs : null,
                label:
                  track && failed
                    ? `sem forma de onda para ${track.title}`
                    : track
                      ? `decodificando ${track.title}…`
                      : "",
              })
            }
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
            byId(`dj-loops-${d}`).disabled = false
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
            const marks = byId(`dj-marks-${d}`)
            const duration = this.engine.decks[d].el.duration
            const dur = Number.isFinite(duration) ? duration * 1000 : 0
            const COLORS = {cue: "#ffb020", intro: "#5ad1a0", outro: "#ff5d6c"}
            if (marks) {
              marks.innerHTML = ""
              ;(track.markers || []).forEach((m) => {
                if (!dur || m.ms < 0 || m.ms >= dur) return
                const tick = document.createElement("div")
                tick.style.cssText =
                  `position:absolute;top:0;bottom:0;left:${(m.ms / dur) * 100}%;` +
                  `width:2px;background:${COLORS[m.type] || COLORS.cue}`
                marks.appendChild(tick)
              })
            }
            const pads = hotCues(track.markers, dur)
            for (let n = 1; n <= 4; n++) {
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
            if (elapsed) elapsed.textContent = fmt(pos)
            if (rem) rem.textContent = `−${fmt(Math.max(dur - pos, 0))}`
            const fill = byId(`dj-fill-${d}`)
            if (fill) fill.style.width = dur ? `${Math.min((pos / dur) * 100, 100)}%` : "0%"
            // BPM efetivo AO VIVO (muda com pitch/sync/bend) + o alvo do outro
            // deck, para casar tempos na mão vendo os dois números.
            const bpmEl = byId(`dj-jogbpm-${d}`)
            if (bpmEl && track && track.bpm) {
              bpmEl.textContent = (track.bpm * deck.playbackRate).toFixed(1)
            }
            const target = byId(`dj-target-${d}`)
            if (target) {
              const o = d === "a" ? "b" : "a"
              const other = this.tracks[o]
              target.textContent =
                other && other.bpm
                  ? `alvo ${(other.bpm * this.engine.decks[o].baseRate).toFixed(1)}`
                  : ""
            }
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
            const play = byId(`dj-play-${d}`)
            const playing = deck.audible()
            if (play.ariaPressed !== String(playing)) {
              play.ariaPressed = String(playing)
              const icon = byId(`dj-playicon-${d}`)
              icon.classList.toggle("hero-play-solid", !playing)
              icon.classList.toggle("hero-pause-solid", playing)
            }
            // O pitch na tela segue o baseRate real — SYNC (botão, MIDI ou o
            // auto-sync do xfade/grave) nunca mais deixa o fader mentindo.
            const pitchLab = byId(`dj-pitchlab-${d}`)
            if (pitchLab) pitchLab.textContent = `${((deck.baseRate - 1) * 100).toFixed(1)}%`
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
            if (chip) {
              if (ready) {
                chip.textContent = `${from.toUpperCase()} ▸ ${to.toUpperCase()}`
                chip.style.color = ACCENTS[from]
              } else {
                chip.textContent = "—"
                chip.style.color = ""
              }
            }
            for (const btn of this.fireBtns || []) btn.disabled = !ready || !!this.engine.passage()
          },

          // O mesmo texto vale pro card do mixer e pro overlay da viagem.
          paintCountdown() {
            const {text, color, label, time} = this.countdownState()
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

          countdownState() {
            const hint = this.hint
            const passage = this.engine.passage()
            if (passage) {
              if (this.roomOutput?.missing) return {text: "Passagem guardada · escolha a saída da pista", color: ""}
              const clock = passageClock(passage, this.engine.decks[passage.pair.from], this.engine.ctx.state)
              return {...clock, color: ""}
            }
            const snap = this.engine.snapshot()
            // O silêncio do agradecimento vem ANTES de tudo: não há hint nem
            // deck tocando aqui — e é exatamente isso que a tela deve dizer.
            if (snap.waitingForNext || (snap.breather?.remainingMs === 0 && !snap.hintReady)) {
              return {text: "Carregando a próxima faixa…", color: "#ffb020"}
            }
            if (snap.breatherTail) return {text: "🤝 final da faixa · respiro a seguir", color: "#ffb020"}
            if (snap.breather) {
              const s = Math.ceil(snap.breather.remainingMs / 1000)
              return {text: `🤝 pista agradece — próxima em ${s}s`, color: "#ffb020"}
            }
            const active = snap.activeDeck
            if (!hint || !active || !snap[active].playing) return {text: "—", color: ""}
            if (!snap.auto) return {text: "manual", color: ""}
            // Entrada SEQ: não há blend planejado — a faixa toca até o fim e
            // corta. Dizer QUANDO, em vez de um "—" mudo.
            if (!hint.transition) {
              const left = snap[active].durMs - snap[active].posMs
              return {
                text: left > 0 ? `fim → corte em ${fmt(left)}` : "fim → corte",
                color: left <= 10_000 ? "#ffb020" : "",
              }
            }
            // O deck da próxima ainda não está pronto: o AUTO não vai disparar
            // o blend — avisar em vez de prometer um countdown que não vale.
            if (!snap.hintReady) return {text: "⚠ carregando o outro deck…", color: "#ffb020"}
            // A verdade do ENGINE (re-clamp + adiamentos), não o número do
            // servidor — os dois divergem em arquivos com duração VBR mentirosa.
            const fireMs = this.engine.firePointMs()
            const remaining = (fireMs != null ? fireMs : 0) - snap[active].posMs
            // Fronteira de respiro: a música vai até o FIM e a pista agradece —
            // o countdown avisa o caráter da chegada, não só o quando.
            if (hint.transition["breather"]) {
              return {
                text: remaining > 0 ? `🤝 respiro em ${fmt(remaining)}` : "🤝 respiro",
                color: "#ffb020",
              }
            }
            return {
              text: remaining > 0 ? `em ${fmt(remaining)}` : "agora",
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
                if (this.focus.section === "lista") this.moveCursor(a.delta)
                else this.moveFocus(a.delta)
                break
              case "browse_press":
                // Ação do foco: na lista alterna Fila ↔ Biblioteca; nos efeitos
                // alterna/zera o item; nas transições DISPARA a focada.
                if (a.pressed) this.focusAction()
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
              let startY = 0, startVal = 0, dragging = false
              const onMove = (e) => {
                if (dragging) commit(startVal + ((startY - e.clientY) / 150) * span())
              }
              const onUp = () => {
                dragging = false
                window.removeEventListener("pointermove", onMove)
                window.removeEventListener("pointerup", onUp)
              }
              input.addEventListener("pointerdown", (e) => {
                dragging = true
                startY = e.clientY
                startVal = Number(input.value)
                window.addEventListener("pointermove", onMove)
                window.addEventListener("pointerup", onUp)
                e.preventDefault()
              })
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
            el.textContent = this.engine.decks[d].trackId != null ? `Deck ${d.toUpperCase()}` : "—"
          },

          moveCursor(delta) {
            const rows = this.entryRows()
            if (!rows.length || !delta) return
            const index = rows.findIndex(row => row.dataset.trackId === this.cursorTrackId)
            const next = Math.min(Math.max(index + delta, 0), rows.length - 1)
            const row = rows[next]
            this.cursorTrackId = row.dataset.trackId
            this.applyCursorOutline(rows)
            row.scrollIntoView({block: "nearest"})
          },

          entryRows() {
            const scope = byId(this.railTab === "biblioteca" ? "dj-lib-list" : "dj-queue-list")
            return scope ? Array.from(scope.querySelectorAll("[data-dj-entry]")) : []
          },

          applyCursorOutline(rows) {
            for (const row of rows) {
              row.style.outline = row.dataset.trackId === this.cursorTrackId ? "1px solid #ffb020" : ""
            }
          },

          clearCursor() {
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
            const row = this.entryRows().find(r => r.dataset.trackId === this.cursorTrackId)
            if (row) this.pushEvent("load_deck", {deck, track_id: row.dataset.trackId})
            else this.notice("Gire o browse para escolher uma faixa antes do LOAD.")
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

          setFocusSection(name, railTab) {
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

  attr :track, :map, required: true
  attr :class, :string, default: ""

  defp version_path(assigns) do
    ~H"""
    <p
      data-version-path
      class={[
        "min-w-0 break-words font-mono text-body-sm leading-tight text-ink-secondary [overflow-wrap:anywhere]",
        @class
      ]}
    >
      {@track.rel_path}
    </p>
    """
  end

  attr :track, :map, required: true

  attr :set_id, :string, default: nil
  attr :emphasis, :boolean, default: false

  defp booth_track_link(assigns) do
    ~H"""
    <.link
      href={booth_track_path(@track.id, @set_id)}
      target="_blank"
      rel="noopener"
      aria-label={"Abrir ficha de #{@track.tag_title || @track.filename} — #{@track.rel_path} em outra aba"}
      class={[
        "block min-w-0 break-words leading-tight text-ink hover:text-primary hover:underline [overflow-wrap:anywhere]",
        if(@emphasis, do: "text-body-lg font-semibold", else: "text-body font-medium")
      ]}
    >
      {@track.tag_title || @track.filename}
      <.icon name="hero-arrow-top-right-on-square" class="inline-block size-3 text-ink-muted" />
    </.link>
    """
  end

  defp booth_track_path(id, nil), do: ~p"/track/#{id}"
  defp booth_track_path(id, set_id), do: ~p"/track/#{id}?#{%{set_id: set_id}}"

  attr :track_id, :string, required: true
  attr :deck_ids, :list, default: []

  defp loaded_decks(assigns) do
    ~H"""
    <span
      :for={{deck, id} <- @deck_ids}
      :if={id == @track_id}
      data-loaded-deck={deck}
      class={[
        "shrink-0 rounded bg-white/6 px-1.5 py-px text-body-sm font-semibold",
        if(deck == "a", do: "text-primary", else: "text-info")
      ]}
    >
      Deck {String.upcase(deck)}
    </span>
    """
  end

  attr :d, :string, required: true
  attr :track, :map, default: nil
  attr :set_id, :string, default: nil
  attr :active, :boolean, default: false
  attr :accent, :string, required: true

  defp deck_panel(assigns) do
    eff = assigns.track && Library.effective(assigns.track)
    assigns = assign(assigns, bpm: eff && eff.bpm, camelot: eff && eff.camelot)

    ~H"""
    <section
      id={"dj-deck-#{@d}"}
      aria-labelledby={"dj-deck-label-#{@d}"}
      class="min-w-0 rounded-2xl border p-2 transition-colors @min-[48rem]:row-span-3 @min-[48rem]:grid @min-[48rem]:grid-rows-subgrid desk:row-span-3 desk:grid desk:grid-rows-subgrid"
      style={"background:linear-gradient(180deg,#11131a,#0e0f15);border-color:#{if @active, do: @accent <> "66", else: "rgba(255,255,255,.08)"}"}
    >
      <div class="flex items-start justify-between gap-2">
        <h2
          id={"dj-deck-label-#{@d}"}
          class="shrink-0 rounded-md px-2 py-0.5 text-body-sm font-bold uppercase tracking-wider"
          style={"background:#{@accent}22;color:#{@accent}"}
        >
          Deck {String.upcase(@d)}
        </h2>
        <div class="flex flex-wrap items-center justify-end gap-1">
          <span
            :if={@bpm}
            class="rounded-md bg-white/5 px-1.5 py-0.5 font-mono text-[10px] text-ink-secondary"
          >
            {bpm_text(@bpm)} BPM
          </span>
          <.camelot_seal value={@camelot} />
          <span
            :if={@track && @track.rating}
            class="rounded-md bg-white/5 px-1.5 py-0.5 font-mono text-[10px] font-bold"
            style={"color:#{rating_color(@track.rating)}"}
            title="Nota"
          >
            {@track.rating}
          </span>
          <.folder_badge :if={@track && @track.genre_folder} folder={@track.genre_folder} />
        </div>
      </div>

      <div class="mt-2 flex min-h-9 items-start gap-2 @min-[48rem]:mt-0 desk:mt-0 desk:min-h-0">
        <.cover :if={@track} src={cover_src(@track)} artist={@track.tag_artist} size={32} />
        <div :if={@track} class="min-w-0 flex-1 desk:max-h-20 desk:overflow-y-auto">
          <.booth_track_link track={@track} set_id={@set_id} emphasis />
          <p class="break-words text-body-sm text-ink-muted [overflow-wrap:anywhere]">
            {@track.tag_artist || "—"}
          </p>
          <.version_path track={@track} class="mt-0.5" />
        </div>
        <p :if={!@track} class="text-[11px] text-ink-faint">
          Vazio · carregue uma faixa da fila ou biblioteca.
        </p>
        <button
          :if={@track}
          type="button"
          phx-click="eject_deck"
          phx-value-deck={@d}
          disabled={@active}
          aria-label={"Ejetar deck #{String.upcase(@d)}"}
          title="Ejetar o deck (só quando parado)"
          class="ml-auto flex h-6 w-6 shrink-0 items-center justify-center rounded-md text-[10px] text-ink-faint transition-colors hover:bg-white/5 hover:text-coral disabled:cursor-not-allowed disabled:opacity-40"
        >
          <span class="hero-x-mark pointer-events-none size-4" aria-hidden="true" />
        </button>
      </div>

      <div id={"dj-client-#{@d}"} phx-update="ignore" class="mt-2 @min-[48rem]:mt-0 desk:mt-0">
        <div class="flex items-stretch gap-2">
          <div class="flex min-w-0 flex-1 flex-col items-center gap-2 desk:grid desk:grid-cols-[auto_minmax(0,1fr)] desk:content-start desk:items-center desk:gap-x-2 desk:gap-y-1.5">
            <div
              id={"dj-jog-#{@d}"}
              class="relative size-20 cursor-grab touch-none select-none active:cursor-grabbing desk:col-start-1 desk:row-start-1 desk:row-span-3 desk:self-center"
            >
              <div
                id={"dj-jogring-#{@d}"}
                class="absolute inset-0 rounded-full"
                style={"background:conic-gradient(#{@accent} 0deg, rgba(255,255,255,.06) 0deg)"}
              >
              </div>
              <div
                class="absolute inset-[4px] overflow-hidden rounded-full border border-white/10"
                style="background:repeating-radial-gradient(circle at 50% 50%, #14161d 0px, #14161d 2px, #0e0f15 2px, #0e0f15 5px)"
              >
                <%!-- o disquinho: capa (ou iniciais) girando junto com o áudio/scratch --%>
                <div
                  id={"dj-vinyl-#{@d}"}
                  class="absolute left-1/2 top-1/2 size-12 overflow-hidden rounded-full border border-white/15"
                  style="transform:translate(-50%,-50%);box-shadow:inset 0 0 6px rgba(0,0,0,.6);will-change:transform"
                >
                  <div
                    id={"dj-vinyl-face-#{@d}"}
                    class="flex size-full items-center justify-center text-[13px] font-bold text-white/90"
                    style="background:linear-gradient(135deg,#1a1c24,#0e0f15)"
                  >
                  </div>
                  <img
                    id={"dj-vinyl-img-#{@d}"}
                    alt=""
                    class="absolute inset-0 size-full object-cover"
                    style="display:none"
                  />
                  <span class="pointer-events-none absolute left-1/2 top-[3px] size-1 -translate-x-1/2 rounded-full bg-white/70"></span>
                </div>
                <%!-- furo central do vinil (estático) --%>
                <div class="pointer-events-none absolute left-1/2 top-1/2 size-1.5 -translate-x-1/2 -translate-y-1/2 rounded-full bg-black/80 ring-1 ring-white/25">
                </div>
              </div>
              <span
                id={"dj-jogbpm-#{@d}"}
                class="pointer-events-none absolute -bottom-1 left-1/2 -translate-x-1/2 rounded bg-black/60 px-1 font-mono text-[8px] text-ink-secondary"
              ></span>
            </div>

            <div class="flex w-full min-w-0 items-center justify-between font-mono text-[10px] text-ink-faint desk:col-start-2 desk:row-start-1">
              <span id={"dj-el-#{@d}"}>0:00</span>
              <span class="flex min-w-0 flex-wrap items-center justify-center gap-x-2 text-center">
                <span
                  id={"dj-target-#{@d}"}
                  class="text-[9px] text-ink-muted"
                  title="Andamento escolhido no outro deck para o SYNC"
                ></span>
                <span
                  id={"dj-pitch-wait-#{@d}"}
                  class="font-sans text-caption font-medium text-amber empty:hidden"
                ></span>
              </span>
              <span id={"dj-rem-#{@d}"}>−0:00</span>
            </div>

            <div
              id={"dj-strip-#{@d}"}
              class="relative h-2 w-full cursor-pointer overflow-hidden rounded-full bg-base desk:col-start-2 desk:row-start-2"
              style="box-shadow:inset 0 1px 2px rgba(0,0,0,.7)"
              title="Clique para buscar"
            >
              <div
                id={"dj-fill-#{@d}"}
                class="absolute inset-y-0 left-0"
                style={"width:0%;background:linear-gradient(90deg,#{@accent}55,#{@accent})"}
              >
              </div>
              <div
                id={"dj-loopregion-#{@d}"}
                class="pointer-events-none absolute inset-y-0 rounded-sm"
                style="display:none;background:rgba(90,209,160,.35);border:1px solid rgba(90,209,160,.7)"
              >
              </div>
              <div id={"dj-marks-#{@d}"} class="pointer-events-none absolute inset-0"></div>
            </div>

            <div class="flex w-full min-w-0 flex-wrap items-center justify-center gap-1.5 desk:col-start-2 desk:row-start-3">
              <button
                id={"dj-cue-#{@d}"}
                type="button"
                aria-label={"Cue do deck #{String.upcase(@d)}"}
                title="Com a faixa pausada, marque o cue. Segure para ouvir e solte para voltar. Aperte Play enquanto segura para continuar tocando."
                class="h-8 w-12 rounded-lg border border-white/10 bg-input text-[9px] font-bold uppercase tracking-wider text-ink-muted transition-colors hover:border-amber/50 hover:text-amber"
              >
                Cue
              </button>
              <button
                id={"dj-play-#{@d}"}
                type="button"
                title="Tocar / pausar"
                aria-label={"Reprodução do deck #{String.upcase(@d)}"}
                aria-pressed="false"
                class="flex h-9 w-14 items-center justify-center rounded-lg border text-[13px] font-semibold transition-colors"
                style={"border-color:#{@accent}55;background:#{@accent}1a;color:#{@accent}"}
              >
                <span
                  id={"dj-playicon-#{@d}"}
                  aria-hidden="true"
                  class="hero-play-solid size-4 pointer-events-none"
                />
              </button>
              <button
                id={"dj-sync-#{@d}"}
                type="button"
                aria-label={"Sync do deck #{String.upcase(@d)}"}
                aria-describedby={"dj-pitch-wait-#{@d}"}
                title="Igualar o BPM ao outro deck (até ±8%). Use a borda do jog para encaixar as batidas."
                class="h-8 w-12 rounded-lg border border-white/10 bg-input text-[9px] font-bold uppercase tracking-wider text-ink-muted transition-colors hover:border-green/50 hover:text-green"
              >
                Sync
              </button>
              <button
                id={"dj-pfl-#{@d}"}
                type="button"
                aria-label={"Pré-escuta do deck #{String.upcase(@d)}"}
                aria-pressed="false"
                title="Escutar este deck no fone (pré-fader) — botão de fone na controladora"
                class="grid h-8 w-9 place-items-center rounded-lg border border-white/10 bg-input text-ink-muted transition-colors hover:border-amber/50 hover:text-amber"
              >
                <svg
                  viewBox="0 0 24 24"
                  fill="none"
                  stroke="currentColor"
                  stroke-width="1.5"
                  stroke-linecap="round"
                  stroke-linejoin="round"
                  class="size-4"
                  aria-hidden="true"
                >
                  <path d="M3 14v-2a9 9 0 0 1 18 0v2M3 14h3a2 2 0 0 1 2 2v3a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-5Zm18 0h-3a2 2 0 0 0-2 2v3a2 2 0 0 0 2 2h1a2 2 0 0 0 2-2v-5Z" />
                </svg>
              </button>
            </div>

            <div class="flex w-full flex-wrap items-center justify-center gap-2 py-0.5 desk:col-span-full">
              <.knob
                id={"dj-filter-#{@d}"}
                label="Filtro"
                aria_label={"Filtro do deck #{String.upcase(@d)}"}
                accent={@accent}
                min={-100}
                max={100}
                value={0}
                size={40}
                bipolar={true}
                title="Filtro bipolar: esquerda afoga (low-pass), direita só ar (high-pass) — duplo clique volta ao centro"
              />
              <.knob
                id={"dj-echofx-#{@d}"}
                label="Eco"
                aria_label={"Eco do deck #{String.upcase(@d)}"}
                accent={@accent}
                min={0}
                max={100}
                value={0}
                size={40}
                title="Abre o delay sincronizado ao BPM da faixa"
              />
              <.knob
                id={"dj-tom-#{@d}"}
                label="Tom"
                aria_label={"Tom do deck #{String.upcase(@d)}"}
                accent={@accent}
                min={-100}
                max={100}
                value={0}
                size={40}
                bipolar={true}
                title="Tom (EQ): à esquerda realça grave e abafa agudo, à direita o contrário — duplo clique zera"
              />
              <button
                id={"dj-vinil-#{@d}"}
                type="button"
                aria-label={"Modo vinil do deck #{String.upcase(@d)}"}
                data-on="false"
                title="Modo vinil: o pitch passa a mudar a afinação (tom) junto com o tempo"
                class="h-8 rounded-md border border-white/10 bg-input px-1.5 text-[8px] font-bold uppercase tracking-wider text-ink-faint transition-colors hover:text-ink"
              >
                Vinil
              </button>
            </div>

            <div class="grid w-full grid-cols-4 gap-1 desk:col-span-full">
              <button
                :for={n <- 1..4}
                id={"dj-pad-#{@d}-#{n}"}
                type="button"
                disabled
                title={"Hot cue #{n}"}
                class="flex h-7 min-w-0 items-center justify-center rounded-md border border-white/8 bg-[#101218] px-1 text-[9px] font-semibold text-ink-faint transition-colors disabled:opacity-40"
              >
                <span class="sr-only">Hot cue {n} do deck {String.upcase(@d)} · </span>
                <span id={"dj-padlab-#{@d}-#{n}"} class="min-w-0 truncate">—</span>
              </button>
            </div>

            <fieldset
              id={"dj-loops-#{@d}"}
              aria-label={"Loops do deck #{String.upcase(@d)}"}
              disabled
              class="flex w-full items-center gap-1 desk:col-span-full"
            >
              <span class="w-7 text-[8px] font-bold uppercase tracking-wider text-ink-faint">
                Loop
              </span>
              <button
                :for={beats <- [1, 2, 4, 8]}
                id={"dj-loop-#{@d}-#{beats}"}
                type="button"
                aria-pressed="false"
                aria-label={"Loop de #{beats} #{if beats == 1, do: "tempo", else: "tempos"} no deck #{String.upcase(@d)}"}
                title={"Loop de #{beats} #{if beats == 1, do: "tempo", else: "tempos"}"}
                class="h-6 flex-1 rounded-md border border-white/8 bg-[#101218] font-mono text-[9px] font-bold text-ink-faint transition-colors hover:border-green/50 hover:text-green disabled:opacity-40"
              >
                {beats}
              </button>
            </fieldset>
          </div>

          <div class="flex w-9 shrink-0 flex-col items-center gap-1">
            <span class="text-[8px] font-bold uppercase tracking-wider text-ink-faint">Pitch</span>
            <div
              class="flex h-28 items-center justify-center rounded-md border border-white/8 bg-base px-1"
              style="box-shadow:inset 0 1px 3px rgba(0,0,0,.6)"
            >
              <input
                id={"dj-pitch-#{@d}"}
                type="range"
                min="0"
                max="100"
                step="0.25"
                value="50"
                aria-label={"Pitch do deck #{String.upcase(@d)}"}
                aria-describedby={"dj-pitch-wait-#{@d}"}
                class="h-24 w-5 cursor-pointer appearance-none bg-transparent"
                style={"writing-mode:vertical-lr;direction:rtl;accent-color:#{@accent}"}
              />
            </div>
            <span id={"dj-pitchlab-#{@d}"} class="font-mono text-[8px] text-ink-faint">0.0%</span>
          </div>
        </div>
      </div>
    </section>
    """
  end

  attr :hint, :map, default: nil
  attr :hint_deck, :string, default: nil
  attr :hint_position, :integer, default: nil
  attr :empty_hint_label, :string, required: true

  defp mixer(assigns) do
    ~H"""
    <section
      aria-labelledby="dj-mixer-label"
      class="flex min-w-0 flex-col rounded-2xl border border-white/8 p-3 @min-[48rem]:row-span-3 desk:row-span-3 desk:p-2"
      style="background:linear-gradient(180deg,#11131a,#0e0f15)"
    >
      <div
        id="dj-mixer"
        phx-update="ignore"
        class="flex flex-1 flex-col items-center gap-2 desk:grid desk:grid-cols-2 desk:content-start desk:items-start desk:gap-1.5"
      >
        <h2
          id="dj-mixer-label"
          class="text-body-sm font-bold uppercase tracking-wider text-ink-secondary desk:col-span-full desk:text-center"
        >
          Mixer
        </h2>
        <div class="flex flex-col items-center">
          <p class="hidden text-caption font-medium text-ink-muted desk:mb-1 desk:block">Medidores</p>
          <div class="flex items-end justify-center gap-3 desk:gap-2">
            <div
              :for={{id, lab} <- [{"dj-meter-a", "A"}, {"dj-meter-m", "Master"}, {"dj-meter-b", "B"}]}
              class="flex flex-col items-center gap-0.5"
            >
              <div class={[
                "flex h-14 items-end overflow-hidden rounded-sm bg-base",
                if(lab == "Master", do: "w-3", else: "w-2.5")
              ]}>
                <div
                  id={id}
                  class="w-full"
                  style="height:0%;background:linear-gradient(180deg,#ff5d6c,#ffb020 30%,#5ad1a0 60%)"
                >
                </div>
              </div>
              <span class="text-[8px] font-bold uppercase tracking-wider text-ink-faint">{lab}</span>
            </div>
          </div>
          <p
            id="dj-master-peak"
            aria-live="off"
            title="Maior pico estimado da pista nos últimos 4 segundos"
            class="min-h-4 text-center font-mono text-body-sm leading-4 font-semibold tabular-nums text-coral-soft"
          >
          </p>
        </div>

        <div class="flex flex-col items-center gap-2 desk:gap-1">
          <p class="text-caption font-medium text-ink-muted">
            <span class="desk:hidden">Volume dos decks</span><span class="hidden desk:inline">Volume</span>
          </p>
          <div class="flex justify-center gap-6 desk:gap-2">
            <div
              :for={{d, accent} <- [{"a", "#8b7bf0"}, {"b", "#2d9cff"}]}
              class="flex flex-col items-center gap-0.5"
            >
              <div
                class="flex h-14 items-center justify-center rounded-md border border-white/8 bg-base px-1"
                style="box-shadow:inset 0 1px 3px rgba(0,0,0,.6)"
              >
                <input
                  id={"dj-level-#{d}"}
                  type="range"
                  min="0"
                  max="100"
                  value="100"
                  aria-label={"Volume do deck #{String.upcase(d)}"}
                  class="h-11 w-5 cursor-pointer appearance-none bg-transparent"
                  style={"writing-mode:vertical-lr;direction:rtl;accent-color:#{accent}"}
                />
              </div>
              <span class="text-[8px] font-bold uppercase tracking-wider text-ink-faint">
                {String.upcase(d)}
              </span>
            </div>
          </div>
        </div>
        <div class="flex items-center gap-4 desk:col-span-full desk:justify-center">
          <div class="flex items-center gap-1.5">
            <span
              id="dj-echo-light"
              data-on="false"
              class="size-2 rounded-full bg-white/10"
            ></span>
            <span class="text-[8px] font-bold uppercase tracking-[0.18em] text-ink-faint">Eco</span>
          </div>
          <.knob
            id="dj-punch"
            label="Punch"
            aria_label="Punch do master"
            accent="#ff5d6c"
            min={0}
            max={100}
            value={0}
            size={40}
            title="Estoura o master (compressor) — duplo clique zera"
          />
        </div>

        <div class="w-full desk:col-span-full">
          <div class="flex items-center justify-between text-[9px] font-bold">
            <span style="color:#8b7bf0">A</span>
            <button
              id="dj-xfader-curve"
              type="button"
              data-on="false"
              title="Curva do crossfader — clique pra alternar: Suave (mixagem) ↔ Seco (corte pra scratch)"
              class="min-h-6 rounded border border-white/10 bg-input px-1.5 py-px text-[8px] font-bold uppercase tracking-[0.12em] text-ink-faint transition-colors hover:text-ink"
            >
              curva: suave
            </button>
            <span style="color:#2d9cff">B</span>
          </div>
          <input
            id="dj-xfader"
            type="range"
            min="0"
            max="100"
            value="50"
            aria-label="Crossfader"
            class="mt-0.5 w-full"
            style="accent-color:#e6e9f2"
          />
        </div>
      </div>

      <div
        :if={@hint}
        id="dj-next-card"
        class="mt-2 rounded-lg border border-amber/25 bg-amber/8 p-2 desk:max-h-24 desk:overflow-y-auto"
      >
        <div class="flex items-center justify-between gap-2">
          <span class="text-[9px] font-bold uppercase tracking-[0.16em] text-amber">
            Próxima · {if @hint_deck, do: "Deck #{String.upcase(@hint_deck)}", else: "Aguardando deck"}
          </span>
          <span
            id="dj-countdown-wrap"
            phx-update="ignore"
            class="font-mono text-body-lg font-semibold tabular-nums text-amber"
          >
            <span id="dj-countdown">—</span>
          </span>
        </div>
        <p class="mt-0.5 break-words text-body-lg font-semibold text-ink [overflow-wrap:anywhere]">
          {@hint.track.tag_title || @hint.track.filename}
        </p>
        <p class="mt-1 text-body-sm text-ink-muted">
          {if @hint_position, do: "Fila ##{@hint_position}", else: "Faixa avulsa"} · {if @hint.transition &&
                                                                                           @hint.transition[
                                                                                             "breather"
                                                                                           ],
                                                                                         do:
                                                                                           "Respiro · "}{transition_label(
            @hint.transition && @hint.transition["type"]
          )}
        </p>
        <p class="break-words text-body-sm text-ink-muted [overflow-wrap:anywhere]">
          {@hint.track.tag_artist || "—"}
        </p>
        <.version_path track={@hint.track} class="mt-0.5" />
        <p
          :if={@hint.transition && @hint.transition["reason"]}
          class="mt-1 text-[9px] leading-tight text-amber/70"
        >
          {@hint.transition["reason"]}
        </p>
      </div>
      <div
        :if={!@hint}
        id="dj-next-empty"
        class="mt-2 border-t border-white/8 pt-2 text-center text-body-sm text-ink-muted"
      >
        {@empty_hint_label}
      </div>
    </section>
    """
  end

  # Selo "já tocada nesta sessão do set" — carimba a mesma faixa na Fila e na
  # Biblioteca, para o DJ rastrear o que já rodou.
  defp played_seal(assigns) do
    ~H"""
    <span
      class="inline-flex shrink-0 items-center gap-1 rounded bg-green/15 px-1.5 py-px text-[9px] font-bold uppercase tracking-wider text-green"
      title="Já tocada nesta sessão do set"
    >
      <span class="hero-check-mini size-3" aria-hidden="true" /> tocada
    </span>
    """
  end

  attr :set, :map, default: nil
  attr :entries, :list, default: []
  attr :pointer_id, :string, default: nil
  attr :playing, :boolean, default: false
  attr :ambiguous_ids, :any, default: %MapSet{}
  attr :deck_ids, :list, default: []
  attr :hint, :map, default: nil
  attr :rail_tab, :string, default: "fila"
  attr :played, :any, default: %MapSet{}

  # Fila do set — sempre visível na coluna do meio. O botão do título marca esta
  # lista como a ativa do browse (a controladora anda por ela); as teclas de
  # seção da controladora fazem o mesmo via `rail_tab`.
  defp queue_panel(assigns) do
    ~H"""
    <section
      id="dj-queue-panel"
      class={[
        "booth-feedback flex min-w-0 flex-col overflow-hidden rounded-2xl border bg-surface p-3 desk:min-h-0 desk:p-2",
        @entries != [] &&
          "max-h-[50dvh] min-h-64 @min-[60rem]:max-h-[calc(100dvh-600px)] desk:min-h-0 desk:max-h-none",
        @rail_tab == "fila" && "border-primary/40",
        @rail_tab != "fila" && "border-white/8"
      ]}
    >
      <div class="flex shrink-0 flex-wrap items-center justify-between gap-2">
        <h2 class="flex min-w-0 items-center">
          <button
            type="button"
            phx-click="rail_tab"
            phx-value-tab="fila"
            aria-pressed={to_string(@rail_tab == "fila")}
            title="Marcar a fila como a lista que o browse navega"
            class="flex min-h-6 flex-wrap items-center gap-2"
          >
            <span class="text-[10px] font-bold uppercase tracking-[0.12em] text-ink-secondary">
              {fila_tab_label(@entries, @pointer_id)}
            </span>
            <span
              :if={@rail_tab == "fila"}
              class="rounded bg-primary/15 px-1.5 py-px text-[8px] font-bold uppercase tracking-wider text-primary"
            >
              Browse ativo
            </span>
          </button>
        </h2>
        <.link
          :if={@set}
          href={~p"/set/#{@set.id}"}
          target="_blank"
          rel="noopener"
          aria-label={"Editar set #{@set.name} em outra aba"}
          class="inline-flex shrink-0 items-center gap-1 text-body-sm font-semibold text-primary hover:underline"
        >
          Editar set <.icon name="hero-arrow-top-right-on-square" class="size-3.5" />
        </.link>
      </div>

      <p :if={!@set} class="mt-3 text-[12px] text-ink-faint">
        Escolha um set para abrir a fila. Use A/B para carregar faixas.
      </p>

      <p :if={@set && @entries == []} class="mt-3 text-body text-ink-muted">
        Este set não tem faixas.
      </p>

      <ol
        :if={@set}
        id="dj-queue-list"
        class="mt-2 flex min-h-0 flex-1 flex-col gap-1 overflow-auto pr-1"
      >
        <li
          :for={e <- @entries}
          id={"dj-queue-track-#{e.track.id}"}
          data-dj-entry
          data-track-id={e.track.id}
          data-position={e.position}
          class={[
            "grid grid-cols-[1.25rem_auto_minmax(0,1fr)_auto] items-start gap-x-2 gap-y-1 rounded-lg border px-2 py-1.5",
            @pointer_id == e.track.id && "border-primary/40 bg-primary/10",
            @hint && @hint.track.id == e.track.id && @pointer_id != e.track.id &&
              "border-amber/30 bg-amber/6",
            @pointer_id != e.track.id && !(@hint && @hint.track.id == e.track.id) &&
              "border-transparent hover:bg-white/3"
          ]}
        >
          <span class="text-right font-mono text-body-sm text-ink-muted">{e.position}</span>
          <.cover src={cover_src(e.track)} artist={e.track.tag_artist} size={28} />
          <div class="min-w-0">
            <.booth_track_link track={e.track} set_id={@set.id} />
            <p class="break-words text-body-sm text-ink-secondary [overflow-wrap:anywhere]">
              {e.track.tag_artist || "—"}
            </p>
          </div>
          <.load_buttons track={e.track} />
          <.version_path
            :if={MapSet.member?(@ambiguous_ids, e.track.id)}
            track={e.track}
            class="col-start-3 col-span-2"
          />
          <div class="col-start-3 col-span-2 flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1">
            <span
              :if={@pointer_id == e.track.id}
              data-queue-state="current"
              class="text-body-sm font-semibold text-primary"
            >
              {if @playing, do: "Atual do set", else: "Ponto do set"}
            </span>
            <span
              :if={@hint && @hint.track.id == e.track.id && @pointer_id != e.track.id}
              data-queue-state="next"
              class="text-body-sm font-semibold text-amber"
            >Próxima</span>
            <.loaded_decks track_id={e.track.id} deck_ids={@deck_ids} />
            <.played_seal :if={MapSet.member?(@played, e.track.id)} />
            <span class="font-mono text-body-sm text-ink-muted">{bpm_text(
              Library.effective(e.track).bpm
            )} BPM</span>
            <span
              :if={e.transition}
              class={[
                "rounded px-1.5 py-px text-[9px] font-bold uppercase",
                e.transition["type"] == "echo" && "bg-amber/15 text-amber",
                e.transition["type"] != "echo" && "bg-white/6 text-ink-muted"
              ]}
              title={e.transition["reason"] || "Transição de entrada desta faixa"}
            >
              {if Sets.breather?(e), do: "Respiro · "}{transition_label(e.transition["type"])}
            </span>
          </div>
        </li>
      </ol>
    </section>
    """
  end

  attr :set_id, :string, default: nil
  attr :rail_tab, :string, default: "fila"
  attr :lib_query, :string, default: ""
  attr :lib_tracks, :list, default: []
  attr :played, :any, default: %MapSet{}
  attr :member_ids, :any, default: %MapSet{}
  attr :ambiguous_ids, :any, default: %MapSet{}
  attr :deck_ids, :list, default: []

  # Biblioteca — sempre visível na coluna da direita. Mesma mecânica de "lista
  # ativa" da fila: o browse navega a que estiver marcada.
  defp library_panel(assigns) do
    ~H"""
    <section class={[
      "booth-feedback flex min-w-0 flex-col overflow-hidden rounded-2xl border bg-surface p-3 desk:min-h-0 desk:p-2",
      @lib_tracks != [] &&
        "max-h-[50dvh] min-h-64 @min-[60rem]:max-h-[calc(100dvh-600px)] desk:min-h-0 desk:max-h-none",
      @rail_tab == "biblioteca" && "border-primary/40",
      @rail_tab != "biblioteca" && "border-white/8"
    ]}>
      <h2 class="flex shrink-0">
        <button
          type="button"
          phx-click="rail_tab"
          phx-value-tab="biblioteca"
          aria-pressed={to_string(@rail_tab == "biblioteca")}
          title="Marcar a biblioteca como a lista que o browse navega"
          class="flex min-h-6 w-full items-center gap-2"
        >
          <span class="text-[10px] font-bold uppercase tracking-[0.12em] text-ink-secondary">
            Biblioteca
          </span>
          <span
            :if={@rail_tab == "biblioteca"}
            class="rounded bg-primary/15 px-1.5 py-px text-[8px] font-bold uppercase tracking-wider text-primary"
          >
            Browse ativo
          </span>
        </button>
      </h2>

      <form
        id="dj-lib-search"
        phx-change="search_library"
        phx-submit="search_library"
        class="mt-2 flex shrink-0 items-center gap-1.5"
      >
        <input
          id="dj-lib-query"
          type="search"
          name="q"
          value={@lib_query}
          placeholder="Buscar na biblioteca…"
          aria-label="Buscar na biblioteca"
          aria-controls="dj-lib-list"
          phx-debounce="250"
          autocomplete="off"
          class="w-full min-w-0 rounded-lg border border-white/10 bg-input px-3 py-1.5 text-[12px] text-ink placeholder:text-ink-faint focus:border-primary/60"
        />
        <button
          :if={@lib_query != ""}
          id="dj-lib-clear"
          type="button"
          aria-label="Limpar busca da biblioteca"
          phx-click={JS.focus() |> JS.push("search_library", value: %{q: ""})}
          phx-remove={JS.focus(to: "#dj-lib-search:has(#dj-lib-clear:focus) #dj-lib-query")}
          class="booth-feedback shrink-0 rounded-md px-2 py-1.5 text-body-sm text-ink-secondary hover:bg-white/5 hover:text-ink"
        >
          Limpar
        </button>
      </form>
      <p
        id="dj-lib-search-status"
        role="status"
        class={if @lib_tracks == [], do: "mt-2 text-body-sm text-ink-muted", else: "sr-only"}
      >
        {case @lib_tracks do
          [] ->
            if String.trim(@lib_query) == "",
              do: "Nenhuma faixa disponível na biblioteca.",
              else: "Nenhuma faixa corresponde à busca."

          [_] ->
            "1 faixa exibida."

          tracks ->
            "#{length(tracks)} faixas exibidas."
        end}
      </p>
      <ol id="dj-lib-list" class="mt-2 flex min-h-0 flex-1 flex-col gap-1 overflow-auto pr-1">
        <li
          :for={t <- @lib_tracks}
          id={"dj-library-track-#{t.id}"}
          data-dj-entry
          data-track-id={t.id}
          class="grid grid-cols-[auto_minmax(0,1fr)_auto] items-start gap-x-2 gap-y-1 rounded-lg border border-transparent px-2 py-1.5 hover:bg-white/3"
        >
          <.cover src={cover_src(t)} artist={t.tag_artist} size={28} />
          <div class="min-w-0">
            <.booth_track_link track={t} set_id={@set_id} />
            <p class="break-words text-body-sm text-ink-secondary [overflow-wrap:anywhere]">
              {t.tag_artist || "—"}
            </p>
          </div>
          <.load_buttons track={t} />
          <.version_path
            :if={MapSet.member?(@ambiguous_ids, t.id)}
            track={t}
            class="col-start-2 col-span-2"
          />
          <div class="col-start-2 col-span-2 flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1">
            <span
              :if={MapSet.member?(@member_ids, t.id)}
              class="rounded bg-primary/15 px-1.5 py-px text-[9px] font-bold uppercase tracking-wider text-primary"
              title="Já está no set atual"
            >no set</span>
            <.loaded_decks track_id={t.id} deck_ids={@deck_ids} />
            <.played_seal :if={MapSet.member?(@played, t.id)} />
            <span class="font-mono text-body-sm text-ink-muted">{bpm_text(Library.effective(t).bpm)} BPM</span>
            <.camelot_seal value={Library.effective(t).camelot} />
            <span
              :if={t.rating}
              class="font-mono text-body-sm font-bold"
              style={"color:#{rating_color(t.rating)}"}
            >Nota {t.rating}</span>
          </div>
        </li>
      </ol>
      <p :if={length(@lib_tracks) >= 50} class="mt-1.5 text-center text-[10px] text-ink-faint">
        50 faixas · refine a busca para ver mais
      </p>
    </section>
    """
  end

  # Com o set tocando, a própria aba mostra o progresso (visível mesmo com a
  # Biblioteca aberta): "Fila 7/20".
  defp fila_tab_label(entries, pointer_id) do
    with true <- is_binary(pointer_id),
         idx when is_integer(idx) <- Enum.find_index(entries, &(&1.track.id == pointer_id)) do
      "Fila #{idx + 1}/#{length(entries)}"
    else
      _ -> "Fila do set"
    end
  end

  attr :track, :map, required: true

  defp load_buttons(assigns) do
    ~H"""
    <div class="flex gap-1">
      <button
        type="button"
        phx-click="load_deck"
        phx-value-deck="a"
        phx-value-track_id={@track.id}
        aria-label={"Carregar #{@track.tag_title || @track.filename} no deck A — #{@track.rel_path}"}
        title="Carregar no deck A"
        class="flex size-6 items-center justify-center rounded-md border border-white/10 text-[10px] font-bold text-primary transition-colors hover:border-primary hover:bg-primary/15"
      >
        A
      </button>
      <button
        type="button"
        phx-click="load_deck"
        phx-value-deck="b"
        phx-value-track_id={@track.id}
        aria-label={"Carregar #{@track.tag_title || @track.filename} no deck B — #{@track.rel_path}"}
        title="Carregar no deck B"
        class="flex size-6 items-center justify-center rounded-md border border-white/10 text-[10px] font-bold text-info transition-colors hover:border-info hover:bg-info/15"
      >
        B
      </button>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  # The cap under the knob has room for one word ("Filtro"); the accessible name
  # spells out which deck it belongs to, since every deck repeats the same three.
  attr :aria_label, :string, default: nil
  attr :accent, :string, required: true
  attr :min, :integer, required: true
  attr :max, :integer, required: true
  attr :value, :integer, default: 0
  attr :bipolar, :boolean, default: false
  attr :unit, :string, default: ""
  attr :size, :integer, default: 46
  attr :title, :string, default: nil

  # Knob giratório: o <input type=range> por baixo continua sendo o MODELO
  # (o hook lê/escreve .value, o foco navega, o engine reseta no load);
  # o hook `initKnobs` desenha o arco (conic-gradient) e o ponteiro a partir do
  # valor e traduz o arraste vertical / roda / duplo clique em mudanças de valor.
  defp knob(assigns) do
    ~H"""
    <div
      class="dj-knob flex select-none flex-col items-center gap-1"
      data-knob
      data-accent={@accent}
      data-bipolar={to_string(@bipolar)}
      data-unit={@unit}
    >
      <div class="dj-knob-dial relative" style={"width:#{@size}px;height:#{@size}px"} title={@title}>
        <div class="dj-knob-face absolute inset-0 rounded-full"></div>
        <div
          class="dj-knob-hub absolute rounded-full border border-white/12 bg-input"
          style="inset:5px"
        >
        </div>
        <div class="dj-knob-rotor pointer-events-none absolute inset-0">
          <span
            class="absolute left-1/2 top-[3px] h-[30%] w-[2px] -translate-x-1/2 rounded-full"
            style={"background:#{@accent}"}
          ></span>
        </div>
        <span class="dj-knob-num pointer-events-none absolute inset-0 flex items-center justify-center font-mono text-[8px] font-bold text-ink-secondary"></span>
        <input
          id={@id}
          type="range"
          min={@min}
          max={@max}
          value={@value}
          step="1"
          aria-label={@aria_label || @label}
          class="dj-knob-native absolute inset-0 size-full cursor-ns-resize opacity-0"
        />
      </div>
      <span class="text-[8px] font-bold uppercase tracking-wider text-ink-faint">{@label}</span>
    </div>
    """
  end

  attr :midi, :map, required: true

  defp midi_panel(assigns) do
    ~H"""
    <section id="dj-midi" phx-hook=".DjMidi" class="px-3 py-3">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h2 class="text-[11px] font-bold uppercase tracking-[0.14em] text-ink-secondary">
          Controladora MIDI
        </h2>
        <span class={[
          "rounded-full px-2 py-0.5 text-[10px] font-semibold",
          @midi.connected && "bg-green/15 text-green",
          !@midi.connected && "bg-white/5 text-ink-muted"
        ]}>
          {(@midi.connected && (@midi.name || "conectada")) || "desconectada"}
        </span>
      </div>
      <div id="dj-cue-panel" phx-update="ignore" class="mt-3 border-t border-white/6 pt-3">
        <div class="flex items-center justify-between gap-2">
          <h3 class="text-[10px] font-bold uppercase tracking-[0.14em] text-ink-secondary">
            Fone (cue)
          </h3>
          <button
            id="dj-cue-pick"
            type="button"
            class="min-h-6 rounded-md border border-white/10 bg-input px-2 py-0.5 text-[10px] font-semibold text-ink-muted transition-colors hover:border-primary/50 hover:text-primary"
          >
            Listar saídas
          </button>
        </div>
        <p id="dj-cue-mode" class="mt-1 text-[10px] leading-relaxed text-ink-faint">
          verificando a saída de áudio…
        </p>
        <label
          id="dj-out-device-label"
          for="dj-out-device"
          class="mt-1.5 hidden text-[9px] font-bold uppercase tracking-wider text-ink-faint"
        >
          Saída principal (a mesa toda)
        </label>
        <select
          id="dj-out-device"
          aria-describedby="dj-out-recovery"
          class="mt-0.5 hidden h-8 w-full rounded-md border border-white/10 bg-input px-2 text-[10px] text-ink"
        ></select>
        <p id="dj-out-recovery" role="status" class="mt-1 text-body text-amber empty:hidden"></p>
        <label
          id="dj-cue-device-label"
          for="dj-cue-device"
          class="mt-1.5 hidden text-[9px] font-bold uppercase tracking-wider text-ink-faint"
        >
          Fone avulso (quando a principal é estéreo)
        </label>
        <select
          id="dj-cue-device"
          class="mt-0.5 hidden h-8 w-full rounded-md border border-white/10 bg-input px-2 text-[10px] text-ink"
        ></select>
        <audio id="dj-cue-audio" class="hidden"></audio>
      </div>

      <p class="mt-3 border-t border-white/6 pt-3 text-[10px] leading-relaxed text-ink-faint">
        Numark DJ2GO2 Touch via USB — plugue e os controles físicos passam a mexer na mesa:
        play, cue, sync, pitch, volumes, crossfader, o prato (segurar o topo = vinil na mão,
        girar pela borda = ajuste fino), fone e o load pelo browse. Pads: CUES = hot cues ·
        AUTO = loops · MANUAL = reservado (loops criativos, em breve) · SAMPLER = seções
        (1 Biblioteca, 2 Fila, 3 Efeitos, 4 Transições — o browse navega a seção focada e o
        cue level vira o knob de valor dela).
      </p>
      <div
        id="dj-midi-log"
        phx-update="ignore"
        class="mt-2 flex max-h-28 flex-col gap-0.5 overflow-auto font-mono text-[10px] text-ink-faint"
      >
      </div>
    </section>
    """
  end
end
