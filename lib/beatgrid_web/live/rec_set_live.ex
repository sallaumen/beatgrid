defmodule BeatgridWeb.RecSetLive do
  @moduledoc "REC SET — build a scored set (style + harmony + energy arc), audition tracks, export M3U."
  use BeatgridWeb, :live_view
  on_mount BeatgridWeb.SetNames

  import BeatgridWeb.UI

  alias Beatgrid.Analysis
  alias Beatgrid.Imports.PlaylistSets
  alias Beatgrid.Library.{GenreFolders, Health, MusicalOpening, Tracks}
  alias Beatgrid.Loudness
  alias Beatgrid.Lyrics
  alias Beatgrid.Markers
  alias Beatgrid.Mixing
  alias Beatgrid.Mixing.StyleAffinity
  alias Beatgrid.Playback
  alias Beatgrid.Sets
  alias Beatgrid.Sets.VocalPreview
  alias Beatgrid.VocalReview
  alias BeatgridWeb.SetCarry
  alias BeatgridWeb.SetChoices
  alias BeatgridWeb.SetEditor
  alias BeatgridWeb.SetPassages
  alias BeatgridWeb.{TrackIdentity, TrackNavigation}
  alias Phoenix.LiveView.JS

  require Logger

  @plan_defaults %{"mode" => "duration", "duration_minutes" => "300", "track_count" => "96"}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Playback.subscribe()
      Playback.subscribe_markers()
      Playback.subscribe_show_start()
      Loudness.subscribe()
      Lyrics.subscribe()
    end

    np = Playback.now_playing()

    {:ok,
     socket
     |> assign(
       page_title: "Montagem de sets",
       toast: nil,
       search_query: "",
       search_results: [],
       focus_search?: false,
       position_track: nil,
       position_error?: false,
       active_section: nil,
       folders: GenreFolders.list(),
       show_criteria: false,
       playing_track_id: np.track_id,
       playing_set_id: np.set_id
     )
     |> assign(
       weights: Mixing.weights(),
       filters: default_filters(),
       candidate_limit: 12,
       console_nonce: 0,
       open_panels: MapSet.new(),
       sets_open: true,
       plan_presets: Sets.plan_presets(),
       max_plan_tracks: Sets.max_plan_tracks(),
       plan_params: Map.merge(@plan_defaults, preset_params("custom")),
       planning_sets: MapSet.new(),
       subscribed_sets: MapSet.new()
     )
     |> assign(
       selected: MapSet.new(),
       open_passage: nil,
       removal: nil,
       replacing: nil,
       list_filter: nil,
       set_query: "",
       set_sort: "recent",
       empties_open: false
     )}
  end

  @impl true
  def handle_params(%{"id" => id} = params, _uri, socket) do
    socket = socket |> load_proposal(params) |> assign(:group_return, group_return(params))

    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{} = set <- Sets.get(uuid) do
      {:noreply,
       socket
       |> assign_new(:sets, &Sets.list/0)
       |> assign_new(:set_summaries, &Sets.summaries/0)
       |> ensure_set_details()
       |> load_selection(set)}
    else
      _ ->
        {:noreply,
         socket
         |> put_flash(:error, "Set não encontrado.")
         |> push_patch(to: set_path(nil, socket.assigns.proposal_query), replace: true)}
    end
  end

  def handle_params(params, _uri, socket) do
    socket = socket |> load_proposal(params) |> assign(:group_return, nil) |> refresh_sets()
    {:noreply, load_selection(socket, initial_set(socket))}
  end

  defp group_return(%{"grupo" => group, "bloco" => block}) do
    with {:ok, id} <- Ecto.UUID.cast(group), {:ok, ref} <- Ecto.UUID.cast(block) do
      ~p"/grupos/#{id}?bloco=#{ref}"
    else
      _ -> nil
    end
  end

  defp group_return(_), do: nil

  defp initial_set(%{assigns: %{proposed_track: nil, sets: sets}}), do: List.first(sets)
  defp initial_set(_socket), do: nil

  defp load_proposal(socket, %{"track_id" => id} = params) do
    case available_proposal(id) do
      nil ->
        socket
        |> assign(proposed_track: nil, proposal_query: nil)
        |> put_flash(:error, "Faixa indisponível para adicionar ao set.")

      track ->
        assign(socket,
          proposed_track: track,
          proposal_query: TrackNavigation.proposal_query(track.id, params)
        )
    end
  end

  defp load_proposal(socket, _params),
    do: assign(socket, proposed_track: nil, proposal_query: nil)

  defp available_proposal(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{} = track <- Tracks.get(uuid),
         nil <- Health.blocking_problem(track) do
      track
    else
      _ -> nil
    end
  end

  defp ensure_set_details(%{assigns: %{set_details: _}} = socket), do: socket
  defp ensure_set_details(socket), do: SetChoices.refresh(socket)

  defp refresh_sets(socket) do
    socket |> assign(sets: Sets.list(), set_summaries: Sets.summaries()) |> SetChoices.refresh()
  end

  defp load_selection(socket, set) do
    socket
    |> assign(search_query: "", search_results: [], name_input: nil, name_error: nil, toast: nil)
    |> assign(position_track: nil, removal: nil, replacing: nil, list_filter: nil)
    |> assign(open_passage: nil, selected: MapSet.new())
    |> assign(:playlist_source, set && PlaylistSets.get(set.id))
    |> subscribe_selection(set)
    |> load_set(set)
  end

  defp subscribe_selection(socket, nil), do: socket

  defp subscribe_selection(socket, set), do: SetChoices.subscribe(socket, [set.id])

  @impl true
  def handle_info({:now_playing, np}, socket) do
    socket = if np.track_id, do: cancel_vocal_preview(socket, "show"), else: socket
    {:noreply, assign(socket, playing_track_id: np.track_id, playing_set_id: np.set_id)}
  end

  def handle_info(:show_started, socket), do: {:noreply, cancel_vocal_preview(socket, "show")}

  def handle_info({:markers_changed, id}, socket) do
    if Enum.any?(socket.assigns.entries, &(&1.track.id == id)),
      do: {:noreply, reload(socket)},
      else: {:noreply, socket}
  end

  def handle_info({:loudness_tick}, socket),
    do: {:noreply, reload_if_pending(socket, :gain_pending)}

  def handle_info({:lyrics_changed, id}, socket) do
    if :no_lyrics in Map.get(socket.assigns.readiness, id, []),
      do: {:noreply, reload(socket)},
      else: {:noreply, socket}
  end

  def handle_info({event, id}, %{assigns: %{set: %{id: id}}} = socket)
      when event in [:set_changed, :set_style_changed] do
    case Sets.get(id) do
      nil -> {:noreply, externally_deleted_set(socket)}
      set when event == :set_style_changed -> {:noreply, refresh_style(socket, set)}
      set -> {:noreply, socket |> refresh_order(set) |> refresh_opening(id)}
    end
  end

  def handle_info({:set_changed, id}, socket), do: {:noreply, refresh_opening(socket, id)}

  def handle_info({:set_style_changed, _id}, socket),
    do: {:noreply, socket}

  defp refresh_opening(%{assigns: %{set_details: details}} = socket, id)
       when is_map_key(details, id),
       do: SetChoices.refresh(socket)

  defp refresh_opening(socket, _id), do: socket

  defp refresh_style(socket, set), do: socket |> assign(:set, set) |> assign_candidates()

  defp refresh_order(socket, set) do
    entries = Sets.entries(set)
    if entries == socket.assigns.entries, do: socket, else: load_set(socket, set, entries)
  end

  defp externally_deleted_set(socket) do
    socket = refresh_sets(socket)

    # A remount prevents a pending control from the deleted editor being applied
    # to the replacement set in the same LiveView process.
    socket
    |> put_flash(:error, "Esse set já foi excluído.")
    |> push_navigate(
      to: set_path(initial_set(socket), socket.assigns.proposal_query),
      replace: true
    )
  end

  defp load_set(socket, nil) do
    socket
    |> cancel_vocal_preview()
    |> assign(
      set: nil,
      entries: [],
      ambiguous_entry_ids: MapSet.new(),
      playback_opener: nil,
      readiness: %{},
      pending: %{blocking: 0, preparation: 0},
      risky: MapSet.new(),
      passages: %{},
      vocal_preview: nil,
      trio_starts: %{},
      candidates: [],
      arc: []
    )
  end

  defp load_set(socket, set), do: load_set(socket, set, Sets.entries(set))

  defp load_set(socket, set, entries) do
    passages = passages(entries)

    readiness =
      Map.new(Sets.readiness(entries), fn {id, found} -> {id, floor_problems(found)} end)

    ids = MapSet.new(entries, & &1.track.id)
    removal = socket.assigns.removal

    socket
    |> cancel_vocal_preview()
    |> assign(
      set: set,
      entries: entries,
      ambiguous_entry_ids: ambiguous_entry_ids(entries, ids),
      removal: if(removal && removal.order == entry_ids(entries), do: removal),
      playback_opener: Enum.find(entries, &(&1.track.status == :present)),
      readiness: readiness,
      pending: pending_counts(entries, readiness),
      risky: risky_ids(passages),
      passages: passages,
      vocal_preview: nil,
      trio_starts: Map.new(Sets.trios(entries), &{hd(&1.positions), &1}),
      arc: Sets.arc_series(entries)
    )
    |> update(:selected, &MapSet.intersection(&1, ids))
    |> update(:open_passage, &if(MapSet.member?(ids, &1), do: &1))
    |> update(:replacing, &if(MapSet.member?(ids, &1), do: &1))
    |> summarize_open_set()
    |> keep_useful_filter()
    |> reconcile_position_editor(entries)
    |> assign_candidates()
  end

  # An alternate recording matters even before the DJ opens the catalogue.
  defp ambiguous_entry_ids(entries, ids) do
    tracks = Enum.map(entries, & &1.track)

    matches =
      tracks |> Enum.map(&TrackIdentity.display_key/1) |> Tracks.present_recording_matches()

    MapSet.intersection(ids, TrackIdentity.ambiguous_ids(tracks ++ matches))
  end

  # This screen marks what bites on the floor; decisions waiting in Revisão stay there.
  defp floor_problems(problems),
    do: Enum.filter(problems, &(Health.severity(&1) in [:blocking, :preparation]))

  defp pending_counts(entries, readiness) do
    found =
      for %{track: %{id: id}} <- entries, [gravest | _] <- [readiness[id]] do
        Health.severity(gravest)
      end

    counts = Enum.frequencies(found)
    %{blocking: Map.get(counts, :blocking, 0), preparation: Map.get(counts, :preparation, 0)}
  end

  defp risky_ids(passages) do
    for {id, %{reading: %{risks: [_ | _]}, previous: previous}} <- passages,
        risky <- [id, previous.id],
        into: MapSet.new(),
        do: risky
  end

  # The open set's line in Meus sets follows the edit without re-reading every set.
  defp summarize_open_set(%{assigns: %{set: set, entries: entries, pending: pending}} = socket) do
    summary =
      Map.merge(pending, %{
        count: length(entries),
        duration_ms: entries |> Enum.map(&(&1.track.duration_ms || 0)) |> Enum.sum()
      })

    update(socket, :set_summaries, fn summaries ->
      if entries == [],
        do: Map.delete(summaries, set.id),
        else: Map.put(summaries, set.id, summary)
    end)
  end

  defp keep_useful_filter(socket) do
    shown = shown_ids(socket.assigns)
    if shown && MapSet.size(shown) == 0, do: assign(socket, :list_filter, nil), else: socket
  end

  defp shown_ids(%{list_filter: nil}), do: nil
  defp shown_ids(%{list_filter: :passages, risky: risky}), do: risky

  defp shown_ids(%{list_filter: :pending, readiness: readiness}),
    do: for({id, [_ | _]} <- readiness, into: MapSet.new(), do: id)

  defp shown_ids(%{list_filter: {:problem, problem}, readiness: readiness}),
    do: for({id, found} <- readiness, problem in found, into: MapSet.new(), do: id)

  defp reload_if_pending(%{assigns: %{set: %{}, readiness: readiness}} = socket, problem) do
    if Enum.any?(readiness, fn {_id, found} -> problem in found end),
      do: reload(socket),
      else: socket
  end

  defp reload_if_pending(socket, _problem), do: socket

  defp reconcile_position_editor(%{assigns: %{position_track: nil}} = socket, _entries),
    do: socket

  defp reconcile_position_editor(socket, entries) do
    if Enum.any?(entries, &(&1.track.id == socket.assigns.position_track)) do
      socket
    else
      socket
      |> assign(:position_track, nil)
      |> put_flash(:error, "A faixa saiu deste set.")
    end
  end

  # What the console will actually DO at each boundary — current markers, with
  # the DJ-taught point winning when the pair has one (📌).
  defp passages(entries) do
    clashes = Sets.voice_clashes(entries)

    entries
    |> Enum.chunk_every(2, 1, :discard)
    |> Map.new(fn [prev, this] ->
      timing = Sets.pair_timing(prev.track, this)
      clash = clashes[this.track.id]

      {this.track.id,
       %{
         previous: prev.track,
         timing: timing,
         clash: clash,
         reading: Sets.passage_reading(prev.track, this, timing, clash)
       }}
    end)
  end

  defp reload(socket) do
    case Sets.get(socket.assigns.set.id) do
      nil -> missing_set(socket)
      set -> load_set(socket, set)
    end
  end

  defp cancel_vocal_preview(socket, state \\ "stopped")

  defp cancel_vocal_preview(%{assigns: %{vocal_preview: token}} = socket, state)
       when is_binary(token) do
    socket
    |> cancel_async({:vocal_preview, token})
    |> assign(:vocal_preview, nil)
    |> preview_event(token, state)
  end

  defp cancel_vocal_preview(socket, _state), do: socket

  defp preview_event(socket, token, state),
    do: push_event(socket, "vocal-preview", %{token: token, state: state})

  defp close_position_editor(socket, track_id) do
    socket
    |> assign(:position_track, nil)
    |> push_event("set-sequence-focus", %{id: "set-position-#{track_id}"})
  end

  defp with_track(socket, track_id, fun) do
    with {:ok, uuid} <- Ecto.UUID.cast(track_id),
         %{} = track <- Tracks.get(uuid) do
      fun.(track)
    else
      _ -> stale_reference(socket)
    end
  end

  defp connected(socket, result, focus_id \\ nil)
  defp connected(socket, {:ok, _row}, nil), do: reload(socket)

  defp connected(socket, {:ok, _row}, focus_id),
    do: socket |> reload() |> push_event("set-sequence-focus", %{id: focus_id})

  defp connected(socket, {:error, :not_a_member}, _focus_id), do: stale_reference(socket)

  defp connected(socket, {:error, %{code: :stale_transition}}, _focus_id),
    do: socket |> reload() |> put_flash(:info, "A ordem mudou. Confira as faixas desta passagem.")

  defp connected(socket, {:error, _reason}, _focus_id),
    do: socket |> reload() |> put_flash(:error, "Não foi possível salvar a passagem.")

  defp stale_reference(socket) do
    socket
    |> put_flash(:error, "Faixa não encontrada — atualize a lista.")
    |> reload()
  end

  # Candidates always reflect the live mixing console: the per-dimension weights,
  # the hard filters, and the active section's energy target. Changing any console
  # control (or the section selector) re-runs this. Automático (nil section) =
  # harmony + style only. The first slot defaults to opening energy.
  defp assign_candidates(socket) do
    set = socket.assigns.set

    candidates =
      if set && MapSet.member?(socket.assigns.open_panels, "candidates"),
        do: Sets.panel_candidates(set, console_opts(socket.assigns)),
        else: []

    assign(socket, candidates: candidates)
  end

  # Score only on the visibility edge, using the latest order and filters.
  defp show_panels(socket, panels) do
    changed =
      MapSet.member?(socket.assigns.open_panels, "candidates") !=
        MapSet.member?(panels, "candidates")

    socket = assign(socket, open_panels: panels)
    if changed, do: assign_candidates(socket), else: socket
  end

  defp console_opts(%{
         weights: weights,
         filters: filters,
         candidate_limit: limit,
         active_section: role
       }) do
    [
      weights: weights,
      harmonic_only: filters.harmonic_only,
      bpm_min: filters.bpm_min,
      bpm_max: filters.bpm_max,
      min_rating: filters.min_rating,
      exclude_styles: filters.exclude_styles,
      limit: limit,
      target_intensity: section_target(role)
    ]
  end

  defp default_filters,
    do: %{harmonic_only: false, bpm_min: nil, bpm_max: nil, min_rating: nil, exclude_styles: []}

  defp section_target(nil), do: nil
  defp section_target(role), do: Mixing.target_intensity(role)

  # --- set lifecycle ---

  @impl true
  def handle_event("open_set", %{"set_id" => id}, socket) do
    case Enum.find(socket.assigns.sets, &(&1.id == id)) do
      nil -> {:noreply, socket}
      set -> {:noreply, push_patch(socket, to: set_path(set, socket.assigns.proposal_query))}
    end
  end

  def handle_event("new_set", _params, socket) do
    {:ok, set} = Sets.create("Novo set")

    {:noreply,
     socket |> refresh_sets() |> push_patch(to: set_path(set, socket.assigns.proposal_query))}
  end

  def handle_event(
        "rename",
        %{"set_id" => id, "name" => name},
        %{assigns: %{set: %{id: id}}} = socket
      )
      when is_binary(name) do
    {:noreply, rename_set(socket, socket.assigns.set, name)}
  end

  def handle_event("rename", _params, socket), do: {:noreply, socket}

  def handle_event(
        "set_target_style",
        %{"set_id" => id, "style" => style},
        %{assigns: %{set: %{id: id}}} = socket
      ) do
    case Sets.set_target_style(socket.assigns.set, blank_to_nil(style)) do
      {:ok, set} ->
        {:noreply, refresh_style(socket, set)}

      {:error, %Beatgrid.Error{code: :set_not_found}} ->
        {:noreply, missing_set(socket)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Não foi possível alterar o estilo-alvo.")}
    end
  end

  def handle_event("set_target_style", _params, socket), do: {:noreply, socket}

  def handle_event("duplicate_set", %{"id" => id}, %{assigns: %{set: %{id: id}}} = socket) do
    case Sets.duplicate(socket.assigns.set) do
      {:ok, copy} ->
        {:noreply,
         socket
         |> refresh_sets()
         |> put_flash(:info, "Cópia criada: “#{copy.name}”. Você está editando a cópia.")
         |> push_patch(to: set_path(copy, socket.assigns.proposal_query))}

      {:error, %Beatgrid.Error{code: :set_not_found}} ->
        {:noreply, missing_set(socket)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Não foi possível duplicar o set.")}
    end
  end

  def handle_event("duplicate_set", _params, socket), do: {:noreply, socket}

  def handle_event(
        "merge_sets",
        %{"set_id" => id, "other_id" => other},
        %{assigns: %{set: %{id: id} = set}} = socket
      ) do
    {:noreply, start_set_operation(socket, {:merge, id, nil}, fn -> Sets.merge(set, other) end)}
  end

  def handle_event("merge_sets", _params, socket), do: {:noreply, socket}

  def handle_event("delete_set", %{"id" => id}, %{assigns: %{set: %{id: id}}} = socket) do
    case Sets.delete(socket.assigns.set) do
      {:ok, _} ->
        {:noreply, select_remaining_set(socket)}

      {:error, %Beatgrid.Error{code: :set_not_found}} ->
        {:noreply, missing_set(socket)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Não foi possível excluir o set.")}
    end
  end

  def handle_event("delete_set", _params, socket), do: {:noreply, socket}

  def handle_event("filter_sets", %{"q" => query}, socket) when is_binary(query),
    do: {:noreply, assign(socket, :set_query, query)}

  def handle_event("sort_sets", %{"by" => by}, socket) when by in ~w(recent name),
    do: {:noreply, assign(socket, :set_sort, by)}

  def handle_event("toggle_empties", _params, socket),
    do: {:noreply, update(socket, :empties_open, &(!&1))}

  def handle_event("duplicate_listed", %{"id" => id}, socket) do
    with %{} = set <- Enum.find(socket.assigns.sets, &(&1.id == id)),
         {:ok, copy} <- Sets.duplicate(set) do
      {:noreply, socket |> refresh_sets() |> put_flash(:info, "Cópia criada: “#{copy.name}”.")}
    else
      _ ->
        {:noreply,
         socket |> refresh_sets() |> put_flash(:error, "Não foi possível duplicar o set.")}
    end
  end

  def handle_event("delete_listed", %{"id" => id}, %{assigns: %{set: %{id: id}}} = socket),
    do: handle_event("delete_set", %{"id" => id}, socket)

  def handle_event("delete_listed", %{"id" => id}, socket) do
    with %{} = set <- Enum.find(socket.assigns.sets, &(&1.id == id)), do: Sets.delete(set)
    {:noreply, refresh_sets(socket)}
  end

  def handle_event(
        "delete_empty_sets",
        %{"ids" => ids},
        %{assigns: %{empties_open: true}} = socket
      )
      when is_binary(ids) do
    # A pending click must never expand to hidden drafts or a newly opened set.
    confirmed = MapSet.new(String.split(ids, ","))
    {_listed, empty} = listed_sets(socket.assigns)
    for set <- empty, set.id in confirmed, do: Sets.delete_if_empty(set)
    {:noreply, refresh_sets(socket)}
  end

  def handle_event("delete_empty_sets", _params, socket), do: {:noreply, socket}

  # --- members ---

  def handle_event(
        "append",
        %{"track" => id, "set_id" => set_id},
        %{assigns: %{set: %{id: set_id}, proposed_track: %{id: id}}} = socket
      ),
      do: {:noreply, append_proposal(socket, id)}

  def handle_event(
        "append",
        %{"track" => track_id, "set_id" => set_id},
        %{assigns: %{set: %{id: set_id}}} = socket
      ) do
    {:noreply, with_track(socket, track_id, &append_track(socket, &1))}
  end

  def handle_event("append", _params, socket), do: {:noreply, socket}

  def handle_event(
        "remove",
        %{"track" => track_id, "set_id" => set_id},
        %{assigns: %{set: %{id: set_id}}} = socket
      ) do
    {:noreply, remove_tracks(socket, [track_id])}
  end

  def handle_event("remove", _params, socket), do: {:noreply, socket}

  def handle_event("remove_selected", %{"set_id" => id}, %{assigns: %{set: %{id: id}}} = socket),
    do: {:noreply, remove_tracks(socket, MapSet.to_list(socket.assigns.selected))}

  def handle_event(
        "undo_remove",
        %{"set_id" => id, "token" => token},
        %{assigns: %{set: %{id: id} = set, removal: %{token: token} = removal}} = socket
      ) do
    case undo_edit(set, removal) do
      :ok ->
        {:noreply, socket |> assign(:removal, nil) |> reload()}

      {:error, %Beatgrid.Error{code: :stale_order}} ->
        {:noreply,
         socket
         |> assign(:removal, nil)
         |> reload()
         |> put_flash(
           :error,
           "A ordem do set mudou ou uma passagem foi editada. Não foi possível desfazer."
         )}

      {:error, %Beatgrid.Error{code: :set_not_found}} ->
        {:noreply, missing_set(socket)}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(:removal, nil)
         |> reload()
         |> put_flash(:error, "Não foi possível desfazer: uma faixa saiu da biblioteca.")}
    end
  end

  def handle_event(
        "dismiss_removed",
        %{"set_id" => id, "token" => token},
        %{assigns: %{set: %{id: id}, removal: %{token: token}}} = socket
      ),
      do: {:noreply, assign(socket, :removal, nil)}

  def handle_event(event, _params, socket)
      when event in ~w(remove_selected undo_remove dismiss_removed),
      do: {:noreply, socket}

  # --- selection and block moves ---

  def handle_event("toggle_select", %{"track" => id}, socket) do
    selected = socket.assigns.selected

    selected =
      cond do
        MapSet.member?(selected, id) -> MapSet.delete(selected, id)
        Enum.any?(socket.assigns.entries, &(&1.track.id == id)) -> MapSet.put(selected, id)
        true -> selected
      end

    {:noreply, assign(socket, :selected, selected)}
  end

  def handle_event("select_range", %{"from" => from, "to" => to}, socket) do
    positions = Map.new(socket.assigns.entries, &{&1.track.id, &1.position})

    case {positions[from], positions[to]} do
      {a, b} when is_integer(a) and is_integer(b) ->
        shown = shown_ids(socket.assigns)

        positions =
          for {id, position} <- positions,
              position in min(a, b)..max(a, b),
              is_nil(shown) or id in shown,
              do: position

        {:noreply, select_positions(socket, positions)}

      _stale ->
        {:noreply, socket}
    end
  end

  def handle_event("select_trio", %{"number" => number}, socket) do
    trio = Enum.find(Map.values(socket.assigns.trio_starts), &(to_string(&1.number) == number))
    {:noreply, select_positions(socket, (trio && trio.positions) || [])}
  end

  def handle_event("clear_selection", _params, socket),
    do: {:noreply, assign(socket, :selected, MapSet.new())}

  def handle_event(
        "places",
        %{"set_id" => id, "track" => track},
        %{assigns: %{set: %{id: id}, entries: [_, _ | _] = entries}} = socket
      ) do
    case carried_entries(socket.assigns, track) do
      [] -> {:reply, %{}, socket}
      block -> {:reply, SetCarry.preview(block, Sets.places(entries, entry_ids(block))), socket}
    end
  end

  def handle_event("places", _params, socket), do: {:reply, %{}, socket}

  def handle_event(
        "move_selected",
        %{"set_id" => id, "position" => value},
        %{assigns: %{set: %{id: id}}} = socket
      )
      when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {position, ""} ->
        block = Enum.filter(socket.assigns.entries, &(&1.track.id in socket.assigns.selected))
        {:noreply, move_block(socket, block, position)}

      _not_a_number ->
        {:noreply, put_flash(socket, :error, "Informe a posição com um número.")}
    end
  end

  def handle_event(
        "drop",
        %{"set_id" => id, "track" => track, "anchor" => anchor, "after" => after?} = params,
        %{assigns: %{set: %{id: id}, entries: entries}} = socket
      ) do
    block = carried_entries(socket.assigns, track)
    order = entry_ids(entries)
    ids = entry_ids(block)

    cond do
      Map.get(params, "order", order) != order ->
        {:noreply, stale_order(socket)}

      Map.get(params, "ids", ids) != ids ->
        {:noreply,
         put_flash(socket, :error, "A seleção mudou. Confira as faixas e tente de novo.")}

      true ->
        case Enum.find(entries, &(&1.track.id == anchor)) do
          nil ->
            {:noreply, stale_reference(socket)}

          entry ->
            {:noreply, move_block(socket, block, drop_position(entries, ids, entry, after?))}
        end
    end
  end

  def handle_event(event, _params, socket) when event in ~w(move_selected drop),
    do: {:noreply, socket}

  # --- readiness: filter, bulk fixes, replacing a recording ---

  def handle_event("filter_list", %{"by" => by}, socket) do
    filter =
      case by do
        "pending" -> :pending
        "passages" -> :passages
        _ -> Enum.find_value(Health.problems(), &(to_string(&1) == by && {:problem, &1}))
      end

    filter = if filter == socket.assigns.list_filter, do: nil, else: filter
    {:noreply, socket |> assign(:list_filter, filter) |> keep_useful_filter()}
  end

  def handle_event(
        "fix",
        %{"set_id" => id, "problem" => problem},
        %{assigns: %{set: %{id: id}, entries: entries, readiness: readiness}} = socket
      )
      when problem in ~w(gain_pending no_exit no_bpm no_lyrics) do
    problem = String.to_existing_atom(problem)
    tracks = for %{track: track} <- entries, problem in readiness[track.id], do: track
    {:noreply, fix_flash(socket, problem, enqueue_fix(problem, tracks))}
  end

  def handle_event("fix", _params, socket), do: {:noreply, socket}

  def handle_event(
        "replace_start",
        %{"set_id" => id, "track" => track_id},
        %{assigns: %{set: %{id: id}, entries: entries}} = socket
      ) do
    if Enum.any?(entries, &(&1.track.id == track_id)) do
      {:noreply,
       socket
       |> assign(replacing: track_id, focus_search?: true)
       |> update(:open_panels, &MapSet.put(&1, "search"))}
    else
      {:noreply, stale_reference(socket)}
    end
  end

  def handle_event("replace_cancel", _params, socket),
    do: {:noreply, assign(socket, :replacing, nil)}

  def handle_event(
        "replace",
        %{"set_id" => id, "track" => track_id},
        %{assigns: %{set: %{id: id} = set, replacing: seat}} = socket
      )
      when is_binary(seat) do
    # `load_set/3` drops `replacing` when its seat leaves, so the entry is there.
    %{track: old} = Enum.find(socket.assigns.entries, &(&1.track.id == seat))

    {:noreply,
     with_track(socket, track_id, fn track ->
       case Sets.replace(set, old, track) do
         {:ok, _row} ->
           socket
           |> assign(:replacing, nil)
           |> reload()
           |> put_flash(:info, "Gravação trocada. Posição, seção e passagem foram mantidas.")

         {:error, %Beatgrid.Error{code: :already_in_set}} ->
           put_flash(socket, :error, "Essa gravação já está neste set.")

         {:error, %Beatgrid.Error{code: :set_not_found}} ->
           missing_set(socket)

         {:error, _reason} ->
           socket |> assign(:replacing, nil) |> stale_reference()
       end
     end)}
  end

  def handle_event(event, _params, socket) when event in ~w(replace_start replace),
    do: {:noreply, socket}

  def handle_event(
        "move",
        %{"track" => track_id, "set_id" => set_id, "dir" => dir},
        %{assigns: %{set: %{id: set_id}}} = socket
      )
      when dir in ~w(top up down bottom) do
    {:noreply,
     with_track(socket, track_id, fn track ->
       :ok = Sets.move(socket.assigns.set, track, String.to_existing_atom(dir))
       reload(socket)
     end)}
  end

  def handle_event("move", _params, socket), do: {:noreply, socket}

  def handle_event(
        "edit_position",
        %{"set_id" => set_id, "track" => track_id},
        %{assigns: %{set: %{id: set_id}, entries: entries}} = socket
      ) do
    if Enum.any?(entries, &(&1.track.id == track_id)) do
      {:noreply,
       socket
       |> assign(position_track: track_id, position_error?: false)
       |> push_event("set-sequence-focus", %{id: "set-position-input-#{track_id}"})}
    else
      {:noreply, socket}
    end
  end

  def handle_event(
        "save_position",
        %{"set_id" => set_id, "track" => track_id, "position" => value},
        %{assigns: %{set: %{id: set_id} = set, position_track: track_id}} = socket
      )
      when is_binary(track_id) and is_binary(value) do
    with {position, ""} <- Integer.parse(value),
         {:ok, ordinal} <- Sets.move_to_position(set, track_id, position) do
      {:noreply,
       socket
       |> close_position_editor(track_id)
       |> reload()
       |> put_flash(:info, "Faixa na posição #{ordinal}.")}
    else
      {:error, %{code: :set_not_found}} -> {:noreply, missing_set(socket)}
      {:error, %{code: :track_not_in_set}} -> {:noreply, reload(socket)}
      _invalid_position -> {:noreply, socket |> reload() |> assign(:position_error?, true)}
    end
  end

  def handle_event(
        "cancel_position",
        %{"set_id" => set_id, "track" => track_id},
        %{assigns: %{set: %{id: set_id}, position_track: track_id}} = socket
      )
      when is_binary(track_id),
      do: {:noreply, close_position_editor(socket, track_id)}

  def handle_event(event, _params, socket)
      when event in ~w(edit_position save_position cancel_position),
      do: {:noreply, socket}

  # --- connections (transition into a track from its predecessor) ---

  def handle_event(
        "review_vocal_cue",
        %{
          "set_id" => set_id,
          "previous" => previous,
          "track" => id,
          "side" => side,
          "start" => mode,
          "token" => token
        },
        %{assigns: %{set: %{id: set_id} = set, passages: passages}} = socket
      )
      when side in ["out", "in"] and mode in ["context", "cue"] and is_binary(token) and
             byte_size(token) == 36 do
    socket = cancel_vocal_preview(socket)

    cond do
      VocalPreview.show_active?() ->
        {:noreply, preview_event(socket, token, "show")}

      match?(%{previous: %{id: ^previous}, timing: %{source: :vocal}}, passages[id]) ->
        {:noreply,
         socket
         |> assign(:vocal_preview, token)
         |> start_async({:vocal_preview, token}, fn ->
           VocalPreview.render(set, previous, id, side, mode)
         end)}

      true ->
        {:noreply, preview_event(socket, token, "unavailable")}
    end
  end

  def handle_event("review_vocal_cue", %{"token" => token}, socket)
      when is_binary(token) and byte_size(token) == 36,
      do: {:noreply, preview_event(socket, token, "unavailable")}

  def handle_event("review_vocal_cue", _params, socket), do: {:noreply, socket}

  def handle_event(
        "stop_vocal_preview",
        %{"token" => token},
        %{assigns: %{vocal_preview: token}} = socket
      ),
      do: {:noreply, cancel_vocal_preview(socket)}

  def handle_event("stop_vocal_preview", _params, socket), do: {:noreply, socket}

  def handle_event(
        "connect_pair",
        %{"set_id" => set_id, "previous" => previous, "track" => id},
        %{assigns: %{set: %{id: set_id} = set}} = socket
      ) do
    {:noreply,
     socket
     |> assign(:open_passage, id)
     |> connected(Sets.connect_suggested_pair(set, previous, id), "set-transition-type-#{id}")}
  end

  def handle_event(
        "disconnect_pair",
        %{"set_id" => set_id, "previous" => previous, "track" => id},
        %{assigns: %{set: %{id: set_id} = set}} = socket
      ) do
    {:noreply,
     connected(socket, Sets.play_sequential_pair(set, previous, id), "set-connect-#{id}")}
  end

  def handle_event(event, _params, socket) when event in ~w(connect_pair disconnect_pair),
    do: {:noreply, socket}

  def handle_event("open_passage", %{"track" => id}, socket) do
    open = if socket.assigns.open_passage == id, do: nil, else: id
    {:noreply, assign(socket, :open_passage, open)}
  end

  def handle_event(
        "set_transition_type",
        %{
          "set_id" => set_id,
          "previous" => from,
          "track" => track,
          "previous_type" => previous,
          "type" => type
        },
        %{assigns: %{set: %{id: set_id} = set}} = socket
      ) do
    with {:ok, id} <- Ecto.UUID.cast(track),
         {:ok, change} <- Sets.change_transition_type(set, from, id, previous, type) do
      {:noreply, if(change == :changed, do: reload(socket), else: socket)}
    else
      :error ->
        {:noreply, socket}

      {:error, %{code: :stale_transition}} ->
        {:noreply,
         socket |> reload() |> put_flash(:info, "A passagem mudou. Confira a técnica atual.")}

      {:error, _reason} ->
        {:noreply,
         socket |> reload() |> put_flash(:error, "Não foi possível salvar a transição.")}
    end
  end

  def handle_event("set_transition_type", _params, socket), do: {:noreply, socket}

  def handle_event("toggle_breather", %{"track" => id}, socket) do
    case Enum.find(Sets.entries(socket.assigns.set), &(&1.track.id == id)) do
      nil ->
        {:noreply, stale_reference(socket)}

      entry ->
        wanted = not Sets.breather?(entry)
        # Drop a redundant override so the boundary follows the cadence again.
        state = if wanted == cadence_breather?(entry), do: nil, else: wanted
        {:noreply, connected(socket, Sets.set_breather(socket.assigns.set, entry.track, state))}
    end
  end

  def handle_event("connect_all", %{"set_id" => id}, %{assigns: %{set: %{id: id}}} = socket) do
    {:ok, n} = Sets.connect_all(socket.assigns.set)
    {:noreply, socket |> reload() |> put_flash(:info, "#{n} transições conectadas.")}
  end

  def handle_event("connect_all", _params, socket), do: {:noreply, socket}

  def handle_event("transcribe_lyrics", _params, socket) do
    socket =
      case VocalReview.enqueue_tracks(Enum.map(socket.assigns.entries, & &1.track)) do
        {:ok, 0} -> put_flash(socket, :info, "Todas as faixas do set já têm letra transcrita.")
        {:ok, n} -> put_flash(socket, :info, "#{n} faixa(s) do set na fila de letras.")
        {:error, error} -> put_flash(socket, :error, error.message)
      end

    {:noreply, socket}
  end

  def handle_event("remix", %{"set_id" => id}, %{assigns: %{set: %{id: id} = set}} = socket) do
    {:noreply, start_set_operation(socket, {:remix, set.id, nil}, fn -> Sets.remix(set) end)}
  end

  def handle_event("remix", _params, socket), do: {:noreply, socket}

  # --- auto-composition ---

  def handle_event("set_section", %{"role" => role}, socket) do
    {:noreply, socket |> assign(active_section: blank_to_nil(role)) |> assign_candidates()}
  end

  def handle_event("fill", _params, %{assigns: %{set: nil}} = socket),
    do: {:noreply, missing_set(socket)}

  def handle_event(
        "fill",
        %{"set_id" => id, "role" => role, "count" => count},
        %{assigns: %{set: %{id: id}}} = socket
      ) do
    n = to_count(count)
    opts = console_opts(%{socket.assigns | active_section: blank_to_nil(role)})

    result =
      case blank_to_nil(role) do
        nil -> Sets.auto_fill(socket.assigns.set, Keyword.put(opts, :count, n))
        r -> Sets.fill_section(socket.assigns.set, r, n, opts)
      end

    case result do
      {:ok, _set} ->
        {:noreply, reload(socket)}

      {:error, %Beatgrid.Error{code: :set_not_found}} ->
        {:noreply, missing_set(socket)}

      {:error, _reason} ->
        {:noreply,
         socket
         |> reload()
         |> put_flash(:error, "Não foi possível preencher a seção. O set ficou como estava.")}
    end
  end

  def handle_event("fill", _params, socket), do: {:noreply, socket}

  # The form is drawn from what the DJ last sent, or every redraw would reset it.
  # Picking a preset pre-fills its styles and arc shape; the DJ then adjusts
  # freely on top.
  def handle_event("plan_changed", %{"_target" => ["preset"], "preset" => key} = params, socket) do
    {:noreply, assign(socket, :plan_params, Map.merge(params, preset_params(key)))}
  end

  def handle_event("plan_changed", params, socket),
    do: {:noreply, assign(socket, :plan_params, params)}

  # O plano roda fora do processo da página: a UI segue viva ("Planejando…"),
  # e um plano que falhe volta como flash — a transação em Sets.plan garante
  # que o set fica exatamente como estava.
  def handle_event(
        "plan_set",
        %{"set_id" => id} = params,
        %{assigns: %{set: %{id: id} = set}} = socket
      ) do
    verb = if params["fill_mode"] == "append", do: "estendido", else: "planejado"

    {:noreply,
     socket
     |> assign(:plan_params, params)
     |> start_set_operation({:plan, set.id, verb}, fn -> Sets.plan(set, params) end)}
  end

  def handle_event("plan_set", _params, socket), do: {:noreply, socket}

  # --- mixing console (weights + hard filters) ---

  def handle_event("set_weight", %{"dim" => dim, "value" => value}, socket)
      when dim in ~w(style harmony intensity bpm rating) do
    key = String.to_existing_atom(dim)
    weights = Map.put(socket.assigns.weights, key, parse_weight(value))
    {:noreply, socket |> assign(weights: Mixing.clamp_weights(weights)) |> assign_candidates()}
  end

  def handle_event("set_weight", _params, socket), do: {:noreply, socket}

  def handle_event("reset_console", _params, socket) do
    {:noreply,
     socket
     |> assign(
       weights: Mixing.weights(),
       filters: default_filters(),
       console_nonce: socket.assigns.console_nonce + 1
     )
     |> assign_candidates()}
  end

  def handle_event("open_wide_catalog", %{"panels" => panels}, socket) when is_list(panels) do
    requested = MapSet.new(Enum.filter(~w(search candidates), &(&1 in panels)))
    {:noreply, show_panels(socket, MapSet.union(socket.assigns.open_panels, requested))}
  end

  # Apply what the DJ saw, even if the wide catalog opened while the click was in flight.
  def handle_event("toggle_panel", %{"panel" => key, "open" => open}, socket)
      when key in ~w(plan fill console search candidates) and open in ["true", "false"] do
    panels = socket.assigns.open_panels
    panels = if open == "true", do: MapSet.put(panels, key), else: MapSet.delete(panels, key)

    {:noreply, socket |> assign(focus_search?: false) |> show_panels(panels)}
  end

  def handle_event("toggle_panel", _params, socket), do: {:noreply, socket}

  def handle_event("open_track_search", _params, socket) do
    {:noreply,
     socket
     |> update(:open_panels, &MapSet.put(&1, "search"))
     |> assign(focus_search?: true)}
  end

  def handle_event("toggle_sets", _params, socket) do
    {:noreply, assign(socket, sets_open: !socket.assigns.sets_open)}
  end

  def handle_event("toggle_harmonic", _params, socket) do
    filters = Map.update!(socket.assigns.filters, :harmonic_only, &(!&1))
    {:noreply, socket |> assign(filters: filters) |> assign_candidates()}
  end

  def handle_event("set_filters", params, socket) do
    filters = %{
      socket.assigns.filters
      | bpm_min: parse_num(params["bpm_min"]),
        bpm_max: parse_num(params["bpm_max"]),
        min_rating: parse_int(params["min_rating"])
    }

    {:noreply, socket |> assign(filters: filters) |> assign_candidates()}
  end

  def handle_event("toggle_exclude_style", %{"key" => key}, socket) do
    excluded = socket.assigns.filters.exclude_styles
    excluded = if key in excluded, do: List.delete(excluded, key), else: [key | excluded]

    {:noreply,
     socket
     |> assign(filters: %{socket.assigns.filters | exclude_styles: excluded})
     |> assign_candidates()}
  end

  # --- search ---

  def handle_event("search", %{"q" => q}, socket) do
    # Don't hide tracks already in the set — show them flagged "já no set" so a search
    # that matches a member doesn't look broken (the user was confused by the silent
    # exclusion). The render marks members; non-members get the "+ Add" button.
    # O limite vai NA QUERY — materializar a biblioteca inteira pra pegar 12
    # era o custo de cada tecla (o console corrigiu isso primeiro; mesma regra).
    term = String.trim(q)
    results = if term == "", do: [], else: Tracks.library(%{search: term, limit: 12})

    {:noreply, assign(socket, search_query: q, search_results: results)}
  end

  # --- criteria modal ---

  def handle_event("show_criteria", _params, socket),
    do: {:noreply, assign(socket, show_criteria: true)}

  def handle_event("hide_criteria", _params, socket),
    do: {:noreply, assign(socket, show_criteria: false)}

  # --- export ---

  def handle_event("export", _params, socket) do
    case Sets.export_m3u(socket.assigns.set) do
      {:ok, export} ->
        rel = Path.relative_to(export.path, Beatgrid.Library.library_root())
        {:noreply, assign(socket, toast: {:ok, rel, export})}

      {:error, %Beatgrid.Error{code: :set_not_found}} ->
        {:noreply, missing_set(socket)}

      {:error, _reason} ->
        {:noreply, assign(socket, toast: {:error, nil})}
    end
  end

  def handle_event("dismiss_toast", _params, socket), do: {:noreply, assign(socket, toast: nil)}

  defp preset_params(key) do
    fields = Sets.preset_fields(key)

    %{
      "preset" => key,
      "style_tier" => Map.new(fields.allow_styles, &{&1, "primary"}),
      "arc_shape" => to_string(fields.arc_shape)
    }
  end

  defp select_positions(socket, positions) do
    ids = for e <- socket.assigns.entries, e.position in positions, do: e.track.id
    update(socket, :selected, &MapSet.union(&1, MapSet.new(ids)))
  end

  defp entry_ids(entries), do: Enum.map(entries, & &1.track.id)

  defp carried_entries(%{entries: entries, selected: selected}, track) do
    ids = if MapSet.member?(selected, track), do: selected, else: [track]
    Enum.filter(entries, &(&1.track.id in ids))
  end

  defp remove_tracks(socket, ids) do
    tracks = for entry <- socket.assigns.entries, entry.track.id in ids, do: entry.track

    case Sets.remove_block_for_undo(socket.assigns.set, tracks) do
      {:ok, removal} ->
        socket |> assign(:removal, Map.put(removal, :token, Ecto.UUID.generate())) |> reload()

      {:error, %Beatgrid.Error{code: :set_not_found}} ->
        missing_set(socket)

      {:error, %Beatgrid.Error{code: :track_not_in_set}} ->
        stale_reference(socket)
    end
  end

  # Moves and plans restore a whole order. Keep the post-move decisions so an
  # undo cannot replace a passage edited since then, even in the same order.
  defp undo_edit(set, %{notice: _} = rewrite),
    do: Sets.restore_all(set, Map.drop(rewrite, [:notice, :token]))

  defp undo_edit(set, removal), do: Sets.restore(set, removal.entries, removal.order)

  # Only unselected records above the drop line stay above the block.
  defp drop_position(entries, ids, anchor, after?) do
    boundary = if after? == true, do: anchor.position, else: anchor.position - 1
    carried = MapSet.new(ids)
    Enum.count(entries, &(&1.position <= boundary and &1.track.id not in carried)) + 1
  end

  defp stale_order(socket) do
    socket |> reload() |> put_flash(:error, "O set mudou. Confira a ordem e tente de novo.")
  end

  defp move_block(socket, [], _position), do: stale_reference(socket)

  defp move_block(socket, block, position) do
    order = entry_ids(socket.assigns.entries)

    case Sets.move_block_for_undo(socket.assigns.set, entry_ids(block), position, order) do
      {:ok, :unchanged} ->
        socket

      {:ok, _rewrite} = result ->
        socket |> offer_undo(SetCarry.moved(block, position), {:ok, result}) |> reload()

      {:error, %Beatgrid.Error{code: :stale_order}} ->
        stale_order(socket)

      {:error, %Beatgrid.Error{code: :invalid_position, details: %{max_position: max}}} ->
        put_flash(socket, :error, "Escolha uma posição de 1 a #{max}.")

      {:error, %Beatgrid.Error{code: :set_not_found}} ->
        missing_set(socket)

      {:error, _stale} ->
        stale_reference(socket)
    end
  end

  # Each context owns its queue; the gain writer backs the file up under _Backups/Gain
  # and the batch is undone in Manutenção.
  defp enqueue_fix(:no_lyrics, tracks), do: VocalReview.enqueue_tracks(tracks)
  defp enqueue_fix(:no_exit, tracks), do: Markers.enqueue_tracks(ids(tracks))
  defp enqueue_fix(:no_bpm, tracks), do: Analysis.enqueue_tracks(ids(tracks))

  defp enqueue_fix(:gain_pending, tracks) do
    {:ok, count, _batch_id} = Loudness.enqueue_apply_for(ids(tracks))
    {:ok, count}
  end

  defp ids(tracks), do: Enum.map(tracks, & &1.id)

  defp fix_flash(socket, _problem, {:error, error}), do: put_flash(socket, :error, error.message)

  defp fix_flash(socket, _problem, {:ok, 0}),
    do: put_flash(socket, :info, "Nada novo para a fila: essas faixas já estão sendo preparadas.")

  defp fix_flash(socket, problem, {:ok, n}) do
    put_flash(socket, :info, "#{n} faixa(s) na fila de #{fix_queue(problem)}.")
  end

  defp fix_queue(:gain_pending), do: "ganho"
  defp fix_queue(:no_exit), do: "marcadores"
  defp fix_queue(:no_bpm), do: "BPM e tom"
  defp fix_queue(:no_lyrics), do: "letras"

  defp fix_action(:gain_pending, n), do: "Aplicar ganho (#{n})"
  defp fix_action(:no_exit, n), do: "Analisar marcadores (#{n})"
  defp fix_action(:no_bpm, n), do: "Detectar BPM (#{n})"
  defp fix_action(:no_lyrics, n), do: "Transcrever letras (#{n})"
  defp fix_action(_problem, _n), do: nil

  defp start_set_operation(socket, {_action, id, _verb} = task, fun) do
    if MapSet.member?(socket.assigns.planning_sets, id) do
      socket
    else
      socket
      |> update(:planning_sets, &MapSet.put(&1, id))
      |> start_async(task, fun)
    end
  end

  @impl true
  def handle_async({:vocal_preview, token}, result, %{assigns: %{vocal_preview: token}} = socket) do
    case result do
      {:ok, {:ok, pcm}} ->
        if VocalPreview.show_active?() do
          {:noreply, cancel_vocal_preview(socket, "show")}
        else
          {:noreply,
           push_event(socket, "vocal-preview", %{
             token: token,
             state: "ready",
             pcm: Base.encode64(pcm)
           })}
        end

      {:ok, {:error, :show}} ->
        {:noreply, cancel_vocal_preview(socket, "show")}

      _ ->
        {:noreply, socket |> assign(:vocal_preview, nil) |> preview_event(token, "unavailable")}
    end
  end

  def handle_async({:vocal_preview, _obsolete}, _result, socket), do: {:noreply, socket}

  def handle_async({:merge, id, nil}, result, socket) do
    socket = socket |> update(:planning_sets, &MapSet.delete(&1, id)) |> refresh_sets()

    case {socket.assigns.set, result} do
      {%{id: ^id}, {:ok, {:ok, merged}}} ->
        {:noreply,
         socket
         |> put_flash(:info, "Sets agrupados. Você está editando a mescla.")
         |> push_patch(to: set_path(merged, socket.assigns.proposal_query))}

      {%{id: ^id}, _failure} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Não foi possível mesclar. Confira os dois sets e tente de novo."
         )}

      _changed_selection ->
        {:noreply, socket}
    end
  end

  def handle_async({action, id, verb}, result, socket) when action in [:plan, :remix] do
    socket = update(socket, :planning_sets, &MapSet.delete(&1, id))

    case socket.assigns.set do
      %{id: ^id} ->
        case Sets.get(id) do
          nil ->
            {:noreply, missing_set(socket)}

          set ->
            {:noreply,
             socket
             |> offer_undo(rewrite_notice(action, verb), result)
             |> load_set(set)
             |> finish_set_operation(action, verb, result)}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # `load_set/2` withdraws the offer when another edit already changed the order.
  defp offer_undo(socket, notice, {:ok, {:ok, %{entries: [_ | _]} = rewrite}}) do
    assign(
      socket,
      :removal,
      Map.merge(rewrite, %{notice: notice, token: Ecto.UUID.generate()})
    )
  end

  defp offer_undo(socket, _notice, _empty_or_failed), do: socket

  defp rewrite_notice(:remix, _verb), do: "O remix refez a ordem e as passagens."
  defp rewrite_notice(:plan, "estendido"), do: "O plano adicionou faixas ao set."
  defp rewrite_notice(:plan, _verb), do: "O plano substituiu as faixas do set."

  defp undo_notice(%{notice: notice}), do: notice
  defp undo_notice(%{entries: [_]}), do: "Faixa removida do set."
  defp undo_notice(%{entries: entries}), do: "#{length(entries)} faixas removidas do set."

  defp finish_set_operation(socket, :plan, verb, {:ok, {:ok, _set}}) do
    put_flash(
      socket,
      :info,
      "Set #{verb}: #{length(socket.assigns.entries)} faixas com arco + transições."
    )
  end

  defp finish_set_operation(socket, :remix, _verb, {:ok, {:ok, _set}}) do
    put_flash(socket, :info, "Set remixado. Os trios e as transições seguem a nova ordem.")
  end

  defp finish_set_operation(
         socket,
         :plan,
         _verb,
         {:ok, {:error, %Beatgrid.Error{code: :no_candidates}}}
       ) do
    put_flash(
      socket,
      :error,
      "Nenhuma faixa atende aos critérios. Afrouxe os filtros e tente de novo. O set ficou como estava."
    )
  end

  # A crash already logs itself, with its stack; a returned error would leave no trace.
  defp finish_set_operation(socket, action, _verb, failure) do
    with {:ok, {:error, reason}} <- failure, do: Logger.error("set #{action}: #{inspect(reason)}")
    label = if action == :plan, do: "O plano falhou", else: "O remix falhou"
    put_flash(socket, :error, "#{label}. O set ficou como estava. Tente de novo.")
  end

  defp rename_set(socket, set, name) do
    case Sets.rename(set, name) do
      {:ok, updated} ->
        socket
        |> assign(set: updated, sets: Sets.list(), name_input: nil, name_error: nil)
        |> SetChoices.refresh()

      {:error, %Beatgrid.Error{code: :set_not_found}} ->
        missing_set(socket)

      {:error, %Ecto.Changeset{} = changeset} ->
        assign(socket, name_input: name, name_error: name_error(changeset))
    end
  end

  defp name_error(%Ecto.Changeset{errors: errors}) do
    case Keyword.fetch(errors, :name) do
      {:ok, {_message, validation}} ->
        case validation[:count] do
          nil -> "Informe um nome para o set."
          max -> "Use até #{max} caracteres no nome do set."
        end

      :error ->
        "Não foi possível salvar o nome do set."
    end
  end

  defp missing_set(socket) do
    socket
    |> put_flash(:error, "Esse set já foi excluído.")
    |> select_remaining_set()
  end

  defp select_remaining_set(socket) do
    socket = refresh_sets(socket)

    push_patch(socket,
      to: set_path(initial_set(socket), socket.assigns.proposal_query),
      replace: true
    )
  end

  defp append_proposal(socket, id) do
    case available_proposal(id) do
      nil ->
        socket
        |> put_flash(:error, "Faixa indisponível para adicionar ao set.")
        |> push_patch(to: set_path(socket.assigns.set, nil), replace: true)

      track ->
        append_track(socket, track)
    end
  end

  defp append_track(socket, track) do
    case Sets.append(socket.assigns.set, track) do
      {:ok, _} -> appended(socket, track)
      {:error, %Beatgrid.Error{code: :set_not_found}} -> missing_set(socket)
      {:error, _changeset} -> stale_reference(socket)
    end
  end

  defp appended(%{assigns: %{proposed_track: %{id: id}}} = socket, %{id: id}) do
    socket
    |> put_flash(:info, "Faixa incluída no set.")
    |> push_patch(to: set_path(socket.assigns.set, nil), replace: true)
  end

  defp appended(socket, _track), do: reload(socket)

  defp set_path(nil, nil), do: ~p"/set"
  defp set_path(set, nil), do: ~p"/set/#{set.id}"
  defp set_path(nil, query), do: ~p"/set?#{query}"
  defp set_path(set, query), do: ~p"/set/#{set.id}?#{query}"

  defp track_detail_path(track_id, nil), do: ~p"/track/#{track_id}"
  defp track_detail_path(track_id, set_id), do: ~p"/track/#{track_id}?set_id=#{set_id}"

  # --- helpers ---

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(s), do: s

  defp parse_weight(v) do
    case v |> to_string() |> Integer.parse() do
      {n, _} when n >= 0 -> n
      _ -> 0
    end
  end

  defp parse_num(v) do
    case v |> to_string() |> String.trim() |> Float.parse() do
      {f, _} when f >= 0 -> f
      _ -> nil
    end
  end

  defp parse_int(v) do
    case v |> to_string() |> String.trim() |> Integer.parse() do
      {n, _} when n >= 0 -> n
      _ -> nil
    end
  end

  defp to_count(c) do
    case Integer.parse(to_string(c)) do
      {n, _} when n > 0 -> min(n, 20)
      _ -> 1
    end
  end

  defp set_length([]), do: "0 faixas"

  defp set_length(entries) do
    count = length(entries)
    lengths = for %{track: %{duration_ms: ms}} <- entries, is_integer(ms) and ms > 0, do: ms
    total = Enum.sum(lengths)
    time = if total >= 60_000, do: clock(total), else: "#{div(total, 1000)} s"

    duration =
      cond do
        lengths == [] -> "duração do áudio desconhecida"
        length(lengths) < count -> "#{time} de áudio conhecido"
        true -> "#{time} de áudio"
      end

    "#{count} #{if count == 1, do: "faixa", else: "faixas"} · #{duration}"
  end

  # Meus sets: the name filter and order, then sets with tracks apart from the
  # empty ones. The open set stays in the main list even while it is empty.
  defp listed_sets(%{sets: sets, set: current, set_summaries: summaries} = assigns) do
    needle = fold(assigns.set_query)

    sets
    |> Enum.filter(&String.contains?(fold(&1.name), needle))
    |> then(
      &if(assigns.set_sort == "name", do: Enum.sort_by(&1, fn s -> fold(s.name) end), else: &1)
    )
    |> Enum.split_with(
      &(is_map_key(summaries, &1.id) or (current != nil and current.id == &1.id))
    )
  end

  defp fold(text) do
    text
    |> String.normalize(:nfd)
    |> String.replace(~r/\p{Mn}/u, "")
    |> String.downcase()
    |> String.trim()
  end

  defp problem_counts(readiness) do
    found = readiness |> Map.values() |> List.flatten() |> Enum.frequencies()
    for problem <- Health.problems(), n = found[problem], do: {problem, n}
  end

  defp trio_duration(trio, durations) do
    case for position <- trio.positions, ms = durations[position], do: ms do
      [] -> nil
      known -> Enum.sum(known)
    end
  end

  # Asked before leaving for the booth with records that will not play.
  defp booth_warning(entries, readiness) do
    blocked =
      for %{track: track, position: position} <- entries,
          Enum.any?(readiness[track.id], &(Health.severity(&1) == :blocking)),
          do: "#{position} · #{title(track)}"

    case blocked do
      [] ->
        nil

      _ ->
        more = if length(blocked) > 8, do: "\n… e mais #{length(blocked) - 8}", else: ""

        "#{length(blocked)} faixa(s) deste set não vão tocar:\n" <>
          Enum.join(Enum.take(blocked, 8), "\n") <> more <> "\n\nAbrir na cabine assim mesmo?"
    end
  end

  defp manual_fix(problem) when problem in [:not_in_library, :missing_file, :corrupt],
    do: "Sem conserto automático. Use Trocar gravação no menu da faixa."

  defp manual_fix(_problem),
    do: "Ouça antes do baile; se preciso, troque a gravação no menu da faixa."

  # Set-length reading: minutes under an hour, then 6h08.
  defp clock(ms) when ms >= 3_600_000 do
    minutes = div(ms, 60_000)

    "#{div(minutes, 60)}h#{minutes |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")}"
  end

  defp clock(ms), do: "#{div(ms, 60_000)} min"

  # How the tape gets from the record before to this one: over a rest, torn by a tempo jump, or
  # carried by the tempo.
  defp seam_kind(entry, passage, trio_starts) do
    cond do
      trio_starts[entry.position] || Sets.breather?(entry) -> "rest"
      :tempo_jump in passage.reading.risks -> "jump"
      true -> "calm"
    end
  end

  defp bpm(track), do: effective_bpm(track)
  defp camelot(track), do: effective_camelot(track)

  defp title(t), do: t.tag_title || t.filename

  defp last_track_title([]), do: nil
  defp last_track_title(entries), do: entries |> List.last() |> Map.fetch!(:track) |> title()

  defp fader_label(:style), do: "Estilo"
  defp fader_label(:harmony), do: "Tom"
  defp fader_label(:bpm), do: "Tempo"
  defp fader_label(:intensity), do: "Energia"
  defp fader_label(:rating), do: "Nota"

  defp short(name), do: String.slice(name || "", 0, 8)

  defp role_label("respiro"), do: "Respiro"
  defp role_label(nil), do: nil
  defp role_label(role), do: with(%{label: l} <- Mixing.section(role), do: l)

  # What the positional cadence alone would say, ignoring any hand override.
  defp cadence_breather?(%{transition: transition} = entry) do
    Sets.breather?(%{entry | transition: Map.delete(transition || %{}, "breather")})
  end

  defp candidate_header(true, _section), do: "Sugestões de abertura"
  defp candidate_header(false, nil), do: "Próxima faixa ideal · Automático"
  defp candidate_header(false, label), do: "Próxima faixa ideal · #{label}"

  defp affinity(:combina), do: {"hero-check", "text-green", "Combina"}
  defp affinity(:cuidado), do: {"hero-exclamation-triangle", "text-amber", "Com cuidado"}
  defp affinity(:evitar), do: {"hero-x-mark", "text-coral", "Evitar"}

  @impl true
  def render(assigns) do
    displayed_tracks =
      Enum.map(assigns.entries, & &1.track) ++
        Enum.map(assigns.candidates, & &1.track) ++
        assigns.search_results ++ List.wrap(assigns.proposed_track)

    {listed_sets, empty_sets} = listed_sets(assigns)

    assigns =
      assign(assigns,
        ambiguous_ids:
          MapSet.union(assigns.ambiguous_entry_ids, TrackIdentity.ambiguous_ids(displayed_tracks)),
        entry_count: length(assigns.entries),
        shown: shown_ids(assigns),
        problem_counts: problem_counts(assigns.readiness),
        pending_tracks: Enum.count(assigns.readiness, fn {_id, found} -> found != [] end),
        durations: Map.new(assigns.entries, &{&1.position, &1.track.duration_ms}),
        selecting?: MapSet.size(assigns.selected) > 0,
        listed_sets: listed_sets,
        empty_sets: empty_sets
      )

    ~H"""
    <.app_shell flash={@flash} active={:sets} socket={@socket} viewport>
      <div class="flex shrink-0 flex-wrap items-center gap-3 border-b border-white/6 bg-rail px-4 py-2">
        <BeatgridWeb.GroupPicker.source_nav active={:sets} source={@set} return_to={@group_return} />
        <h1 class="text-title font-semibold">Montagem de sets</h1>
        <span :if={@group_return} class="text-body text-amber">Editando o original · as mudanças valem em todos os grupos</span>
      </div>
      <div
        id="set-workspace"
        phx-hook=".SetWorkbench"
        data-selected-set={@set && @set.id}
        data-running-order={@entry_count > 1 && "true"}
        class={[
          "flex min-w-0 flex-col desk:mx-auto desk:w-full desk:min-h-0 desk:flex-1 desk:flex-row desk:overflow-hidden",
          if(MapSet.size(@open_panels) > 0,
            do: "desk:max-w-[clamp(100rem,75vw,115rem)]",
            else: "desk:max-w-[1600px]"
          )
        ]}
      >
        <aside
          id="set-browser"
          class={[
            "flex w-full shrink-0 flex-col border-b border-white/6 bg-rail desk:min-h-0 desk:border-r desk:border-b-0",
            if(@sets_open, do: "desk:w-48 2xl:desk:w-56", else: "desk:w-9")
          ]}
        >
          <div class={[
            "grid shrink-0 items-center gap-2 py-2.5",
            if(@sets_open,
              do: "grid-cols-[minmax(0,1fr)_auto] px-3",
              else: "justify-items-center px-1"
            )
          ]}>
            <h2 hidden={!@sets_open} class="hidden text-body-lg font-semibold desk:block">
              Meus sets
            </h2>
            <form
              hidden={!@sets_open}
              id="compact-set-picker"
              phx-change="open_set"
              class="min-w-0 desk:hidden"
            >
              <label for="compact-set-id" class="block text-caption text-ink-muted">Meus sets</label>
              <select
                id="compact-set-id"
                name="set_id"
                disabled={@sets == []}
                class="h-9 w-full min-w-0 rounded-md border border-white/10 bg-input px-2 text-body text-ink"
              >
                <option :if={@sets == []} value="">Nenhum set</option>
                <option :if={@sets != [] && is_nil(@set)} value="" selected>Escolha um set</option>
                <option :for={s <- @sets} value={s.id} selected={@set && @set.id == s.id}>
                  {SetChoices.label(s, @set_details)}
                </option>
              </select>
            </form>
            <button
              id="set-list-toggle"
              type="button"
              phx-click="toggle_sets"
              aria-expanded={to_string(@sets_open)}
              aria-controls="set-list-scroll compact-set-picker"
              aria-label={if @sets_open, do: "Recolher lista de sets", else: "Mostrar lista de sets"}
              title={if @sets_open, do: "Recolher lista de sets", else: "Mostrar lista de sets"}
              class={[
                "booth-feedback min-h-7 items-center justify-center gap-2 rounded-md px-1 text-body-sm text-ink-muted hover:bg-white/5 hover:text-ink desk:size-7",
                if(@sets_open, do: "hidden desk:inline-flex", else: "inline-flex")
              ]}
            >
              <span
                class={[
                  "size-4",
                  if(@sets_open, do: "hero-chevron-double-left", else: "hero-chevron-double-right")
                ]}
                aria-hidden="true"
              />
              <span :if={!@sets_open} class="desk:sr-only">Mostrar meus sets</span>
            </button>
            <button
              id="set-create"
              hidden={!@sets_open}
              phx-click="new_set"
              class="min-h-9 justify-self-start whitespace-nowrap rounded-md bg-primary-deep px-2.5 py-1 text-body-sm font-semibold text-white desk:col-span-2 desk:min-h-7"
            >
              + Novo set
            </button>
          </div>
          <div
            hidden={!@sets_open}
            id="set-list-scroll"
            role="region"
            aria-label="Lista dos meus sets"
            tabindex="0"
            class="hidden min-h-0 flex-1 overflow-y-auto overscroll-contain px-2 pb-3 desk:relative desk:block"
          >
            <form
              :if={@sets != []}
              id="set-filter"
              phx-change="filter_sets"
              phx-submit="filter_sets"
              class="px-0.5 pb-1.5"
            >
              <label for="set-filter-input" class="sr-only">Filtrar sets pelo nome</label>
              <input
                id="set-filter-input"
                type="search"
                name="q"
                value={@set_query}
                phx-debounce="150"
                autocomplete="off"
                placeholder="Filtrar sets"
                class="h-7 w-full rounded-md border border-white/8 bg-input px-2 text-body-sm text-ink focus:border-primary/50 focus:outline-none"
              />
            </form>
            <div
              :if={@sets != []}
              role="group"
              aria-label="Ordenar sets"
              class="flex gap-1 px-0.5 pb-1.5"
            >
              <button
                :for={{by, label} <- [{"recent", "Recentes"}, {"name", "Nome"}]}
                type="button"
                phx-click="sort_sets"
                phx-value-by={by}
                aria-pressed={to_string(@set_sort == by)}
                class="booth-feedback rounded-sm px-1.5 py-0.5 text-caption font-semibold text-ink-muted hover:text-ink aria-pressed:bg-white/8 aria-pressed:text-ink"
              >
                {label}
              </button>
            </div>
            <.set_choice
              :for={s <- @listed_sets}
              set={s}
              current?={@set && @set.id == s.id}
              path={set_path(s, @proposal_query)}
              detail={@set_details[s.id]}
              summary={@set_summaries[s.id]}
            />
            <p
              :if={@sets != [] and @listed_sets == [] and @empty_sets == []}
              role="status"
              class="px-2.5 py-2 text-body-sm text-ink-muted"
            >
              Nenhum set com esse nome.
            </p>
            <section
              :if={@empty_sets != []}
              id="set-empties"
              class="mt-2 border-t border-white/6 pt-1.5"
            >
              <div class="flex items-center justify-between gap-2 px-2.5">
                <button
                  type="button"
                  id="set-empties-toggle"
                  phx-click="toggle_empties"
                  aria-expanded={to_string(@empties_open)}
                  aria-controls="set-empties-list"
                  class="booth-feedback rounded-sm py-1 text-caption font-semibold text-ink-muted hover:text-ink"
                >
                  Vazios · <span class="font-mono tabular-nums">{length(@empty_sets)}</span>
                </button>
                <button
                  :if={@empties_open}
                  type="button"
                  id="set-delete-empties"
                  phx-click="delete_empty_sets"
                  phx-value-ids={Enum.map_join(@empty_sets, ",", & &1.id)}
                  data-confirm="Excluir os sets vazios desta lista?"
                  class="booth-feedback rounded-sm py-1 text-caption text-coral-soft hover:text-coral"
                >
                  Excluir vazios
                </button>
              </div>
              <div id="set-empties-list" hidden={!@empties_open}>
                <.set_choice
                  :for={s <- @empty_sets}
                  set={s}
                  current?={false}
                  path={set_path(s, @proposal_query)}
                  detail={@set_details[s.id]}
                />
              </div>
            </section>
            <p :if={@sets == []} class="px-2.5 py-2 text-body-sm text-ink-faint">Nenhum set ainda.</p>
          </div>
        </aside>

        <div :if={is_nil(@set)} class="flex-1 desk:min-h-0 desk:overflow-y-auto">
          <div :if={@proposed_track} class="p-4">
            <.proposed_recording track={@proposed_track} set={nil} query={@proposal_query} />
          </div>
          <.empty_state :if={is_nil(@proposed_track)} sets?={@sets != []} />
        </div>

        <div
          :if={@set}
          id="set-open-editor"
          phx-hook="StudioVocalPreview"
          class="flex min-w-0 flex-1 flex-col desk:min-h-0 desk:flex-row desk:overflow-hidden"
        >
          <section
            id="set-sequence"
            class="@container min-w-0 px-4 py-4 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col desk:px-0 desk:py-0"
          >
            <div id="set-editor-controls" class="desk:shrink-0 desk:px-4 desk:pt-3">
              <.proposed_recording
                :if={@proposed_track}
                track={@proposed_track}
                query={@proposal_query}
                set={@set}
                member?={Enum.any?(@entries, &(&1.track.id == @proposed_track.id))}
              />
              <header
                id={"set-editor-header-#{@set.id}"}
                class="booth-context flex flex-wrap items-center gap-3"
              >
                <form
                  id="set-name"
                  phx-change="rename"
                  phx-submit="rename"
                  class="w-full min-w-0 @min-[36rem]:flex-1"
                >
                  <input type="hidden" name="set_id" value={@set.id} />
                  <input
                    id="set-title-input"
                    name="name"
                    value={@name_input || @set.name}
                    phx-debounce="500"
                    aria-label="Nome do set"
                    aria-invalid={@name_error && "true"}
                    aria-describedby={@name_error && "set-name-error"}
                    title={@set.name}
                    class="w-full text-ellipsis rounded-sm bg-transparent text-title font-semibold text-ink"
                  />
                  <p
                    :if={@name_error}
                    id="set-name-error"
                    role="alert"
                    class="text-caption text-coral-soft"
                  >
                    {@name_error}
                  </p>
                </form>
                <div class="flex min-w-0 flex-wrap items-center gap-2">
                  <.link
                    :if={@entries != []}
                    id="set-portrait"
                    navigate={~p"/set/#{@set.id}/retrato"}
                    title="Ver a noite inteira desenhada, com a onda de cada gravação"
                    class="group-action text-primary-soft"
                  >
                    <.icon name="hero-photo" class="size-4" />Retrato
                  </.link>
                  <.link
                    id="set-choose-group"
                    navigate={~p"/grupos?set=#{@set.id}"}
                    class="group-action text-primary-soft"
                  >
                    <.icon name="hero-squares-2x2" class="size-4" />Escolher grupo
                  </.link>
                  <.link
                    id="set-open-booth"
                    navigate={~p"/discotecagem?set=#{@set.id}"}
                    data-confirm={booth_warning(@entries, @readiness)}
                    class="rounded-md bg-primary-deep px-3 py-1.5 text-body-sm font-semibold text-white"
                  >
                    Abrir na cabine
                  </.link>
                </div>
              </header>

              <div class="mt-2 flex flex-wrap items-center gap-3">
                <form id="target-style" phx-change="set_target_style" class="min-w-0 max-w-full">
                  <input type="hidden" name="set_id" value={@set.id} />
                  <label class="flex min-w-0 items-center gap-2 text-caption text-ink-muted">
                    <span class="shrink-0">Estilo-alvo</span>
                    <select
                      name="style"
                      class="h-8 min-w-0 max-w-full flex-1 truncate rounded-md border border-white/8 bg-input px-2 py-1 text-body-sm focus:border-primary/50 focus:outline-none"
                    >
                      <option value="" selected={is_nil(@set.target_style)}>— qualquer —</option>
                      <option
                        :for={f <- @folders}
                        value={f.key}
                        selected={f.key == @set.target_style}
                      >
                        {f.display_name}
                      </option>
                    </select>
                  </label>
                </form>
                <span id="set-length" class="font-mono text-caption text-ink-muted">
                  {set_length(@entries)}
                </span>
                <.link
                  :if={@playlist_source && @playlist_source.set_id == @set.id}
                  navigate={~p"/importados?lote=#{@set.id}"}
                  class="inline-flex min-h-8 items-center text-body-sm text-primary-soft underline"
                >Ver importação da playlist</.link>
                <button
                  :if={@playback_opener}
                  phx-click={
                    JS.dispatch("beatgrid:play",
                      to: "#player-audio",
                      detail: %{
                        src: ~p"/audio/#{@playback_opener.track.id}",
                        id: @playback_opener.track.id,
                        at_ms: MusicalOpening.info(@playback_opener.track).start_ms,
                        preview: false,
                        set_id: @set.id
                      }
                    )
                  }
                  class="rounded-md px-3 py-1.5 text-body-sm font-medium text-ink-secondary hover:bg-input hover:text-ink"
                >
                  Ouvir faixas inteiras
                </button>
                <span
                  :if={@entries != [] && is_nil(@playback_opener)}
                  class="text-body-sm text-ink-muted"
                >
                  Nenhuma faixa deste set está disponível para ouvir.
                </span>
                <span
                  :if={@entries != [] and @pending_tracks == 0}
                  id="set-readiness-state"
                  class="inline-flex items-center gap-1.5 text-body-sm text-green"
                >
                  <span class="size-1.5 rounded-full bg-green" aria-hidden="true" /> pronto
                </span>
                <button
                  :if={@pending_tracks > 0}
                  type="button"
                  id="set-readiness-state"
                  phx-click="filter_list"
                  phx-value-by="pending"
                  aria-pressed={to_string(@list_filter == :pending)}
                  title="Mostrar só as faixas com pendência"
                  class="booth-feedback rounded-sm px-1 py-0.5 font-mono text-body-sm tabular-nums hover:bg-white/5 aria-pressed:bg-white/8"
                >
                  <span class={if @pending.blocking > 0, do: "text-coral", else: "text-ink-muted"}>
                    {@pending.blocking} {if @pending.blocking == 1,
                      do: "bloqueia",
                      else: "bloqueiam"}
                  </span>
                  <span class="text-ink-muted">·</span>
                  <span class={if @pending.preparation > 0, do: "text-amber", else: "text-ink-muted"}>
                    {@pending.preparation} atenção
                  </span>
                </button>
                <SetEditor.tools
                  set={@set}
                  sets={@sets}
                  entries={@entries}
                  details={@set_details}
                  busy?={MapSet.member?(@planning_sets, @set.id)}
                />
              </div>

              <.toast :if={@toast} toast={@toast} />
            </div>

            <div
              id="set-order-toolbar"
              class="mt-3 flex flex-wrap items-start gap-x-3 gap-y-2 pb-2 desk:shrink-0 desk:px-4"
            >
              <h2 class="flex min-h-9 items-center text-body-lg font-semibold">Ordem das faixas</h2>
              <.readiness_bar
                :if={@entries != []}
                set_id={@set.id}
                counts={@problem_counts}
                filter={@list_filter}
                shown={@shown && MapSet.size(@shown)}
                total={@entry_count}
              />
              <button
                type="button"
                id="set-find-track"
                aria-controls="set-panel-search"
                aria-expanded={to_string(MapSet.member?(@open_panels, "search"))}
                phx-click={
                  if MapSet.member?(@open_panels, "search"),
                    do: JS.focus(to: "#track-search-input"),
                    else: JS.push("open_track_search")
                }
                class="booth-feedback booth-press ml-auto inline-flex min-h-9 items-center gap-1.5 rounded-md bg-input px-3 py-1.5 text-body-sm font-semibold text-primary-soft hover:bg-white/8"
              >
                <span class="hero-magnifying-glass size-4" aria-hidden="true" /> Buscar para adicionar
                <kbd class="hidden font-mono text-caption text-ink-muted desk:inline">/</kbd>
              </button>
            </div>
            <div id="set-carry-map" phx-update="ignore" aria-hidden="true" />
            <SetPassages.map
              :if={@entry_count > 1}
              entries={@entries}
              trio_starts={@trio_starts}
              passages_by_track={@passages}
              readiness={@readiness}
              filter={@list_filter}
            />
            <div
              id="set-track-scroll"
              phx-hook=".SetSequenceFocus"
              role="region"
              aria-label="Sequência do set"
              tabindex="0"
              class="desk:relative desk:min-h-0 desk:flex-1 desk:overflow-y-auto desk:overscroll-contain desk:px-4 desk:pb-4"
            >
              <p :if={@entries == []} class="py-4 text-body text-ink-muted">
                Nenhuma faixa neste set. Busque uma faixa ou use Planejar set para começar.
              </p>
              <div
                :if={@entry_count > 1}
                id="set-tape-ruler"
                phx-update="ignore"
                class="set-tape-ruler"
              >
                <span class="set-tape-hint">↑ ↓ andam pelas faixas</span>
                <div class="set-tape-ticks" aria-hidden="true"></div>
                <span class="set-tape-unit" aria-hidden="true">BPM</span>
              </div>
              <ol aria-label="Ordem das faixas" class="set-order mt-2 space-y-0.5">
                <li
                  :for={e <- @entries}
                  id={"set-track-#{e.track.id}"}
                  data-position={e.position}
                  data-track={e.track.id}
                  data-readiness={Enum.join(@readiness[e.track.id], " ")}
                  hidden={@shown && not MapSet.member?(@shown, e.track.id)}
                  class="group/entry space-y-0.5"
                >
                  <div id={"set-place-#{e.track.id}"} phx-update="ignore" class="set-place" />
                  <SetPassages.controls
                    :if={e.position > 1}
                    entry={e}
                    timing={@passages[e.track.id].timing}
                    clash={@passages[e.track.id].clash}
                    previous={@passages[e.track.id].previous}
                    reading={@passages[e.track.id].reading}
                    open?={@open_passage == e.track.id}
                    next_trio={@trio_starts[e.position]}
                    set_id={@set.id}
                  />
                  <SetPassages.trio
                    :if={trio = @trio_starts[e.position]}
                    trio={trio}
                    duration_ms={trio_duration(trio, @durations)}
                  />
                  <div
                    data-set-row
                    data-drag-count={
                      if MapSet.member?(@selected, e.track.id), do: MapSet.size(@selected)
                    }
                    draggable="true"
                    style={"--minutes:#{Float.round((e.track.duration_ms || 0) / 60_000, 2)}"}
                    class={[
                      "flex flex-wrap items-center gap-x-2 gap-y-1.5 rounded-md px-2.5 py-2 group-focus-within/entry:bg-surface-2 @min-[40rem]:flex-nowrap",
                      (e.track.id == @playing_track_id && "bg-primary/15 ring-1 ring-primary/40") ||
                        (MapSet.member?(@selected, e.track.id) &&
                           "bg-surface-2 ring-1 ring-primary/40") ||
                        "set-row-plain"
                    ]}
                  >
                    <span
                      class="hero-bars-2 size-4 shrink-0 cursor-grab text-ink-muted desk:opacity-0 desk:group-hover/entry:opacity-100"
                      title="Arraste para reordenar. No teclado: Alt+↑ e Alt+↓."
                      aria-hidden="true"
                    />
                    <input
                      type="checkbox"
                      id={"set-select-#{e.track.id}"}
                      data-select={e.track.id}
                      phx-click="toggle_select"
                      phx-value-track={e.track.id}
                      checked={MapSet.member?(@selected, e.track.id)}
                      aria-label={"Selecionar faixa #{e.position}, #{title(e.track)}"}
                      title="Selecionar. Shift+clique seleciona o intervalo."
                      class={
                        [
                          "size-3.5 shrink-0 accent-primary",
                          # Touch has no hover: there, and below the desk width, the box is always there.
                          !@selecting? &&
                            "desk:not-any-pointer-coarse:opacity-0 desk:focus-visible:opacity-100 desk:group-hover/entry:opacity-100"
                        ]
                      }
                    />
                    <%!-- scroll-mt: on the phone the page scrolls, and a moved row must clear the notice at the top. --%>
                    <button
                      id={"set-position-#{e.track.id}"}
                      type="button"
                      phx-click={
                        if @position_track == e.track.id, do: "cancel_position", else: "edit_position"
                      }
                      phx-value-set_id={@set.id}
                      phx-value-track={e.track.id}
                      aria-label={"Mover #{title(e.track)} da posição #{e.position}"}
                      aria-expanded={to_string(@position_track == e.track.id)}
                      aria-controls={if @position_track == e.track.id, do: "set-position-form"}
                      title="Mover para posição"
                      class="scroll-mt-20 desk:scroll-mt-0 booth-feedback booth-press inline-grid min-h-8 min-w-7 shrink-0 place-items-center rounded-sm font-mono text-body tabular-nums text-ink-secondary underline decoration-dotted underline-offset-4 hover:bg-white/5 hover:text-ink aria-expanded:text-primary-soft"
                    >{e.position}</button>
                    <.play_button
                      src={~p"/audio/#{e.track.id}"}
                      track_id={e.track.id}
                      at_ms={MusicalOpening.info(e.track).start_ms}
                      preview={false}
                      size={28}
                      set_id={@set.id}
                      playing?={e.track.id == @playing_track_id}
                    />
                    <.cover src={cover_src(e.track)} artist={e.track.tag_artist} size={30} />
                    <div class="min-w-0 flex-[1_1_8rem]">
                      <div class="flex min-w-0 items-center gap-1.5">
                        <.link
                          data-drag-title
                          draggable="false"
                          navigate={track_detail_path(e.track.id, @set.id)}
                          class="min-w-0 break-words text-body font-medium text-ink hover:text-primary hover:underline [overflow-wrap:anywhere]"
                        >
                          {title(e.track)}
                        </.link>
                        <.ouro_badge track={e.track} />
                      </div>
                      <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-0.5">
                        <p data-drag-detail class="break-words text-caption text-ink-muted">
                          {e.track.tag_artist || "—"}
                        </p>
                        <span
                          :if={@readiness[e.track.id] == []}
                          class="sr-only"
                        >Pronta</span>
                        <.health_chips
                          problems={@readiness[e.track.id]}
                          max={2}
                          id={"set-health-#{e.track.id}"}
                        />
                        <span
                          :if={role_label(e.role)}
                          class="shrink-0 rounded-full bg-primary/15 px-2 py-px text-[10px] font-semibold text-primary"
                        >
                          {role_label(e.role)}
                        </span>
                      </div>
                      <.recording_path track={e.track} ambiguous_ids={@ambiguous_ids} />
                    </div>
                    <div class="set-lane" aria-hidden="true"></div>
                    <div class="set-facts flex w-full flex-wrap items-center gap-2 border-t border-white/6 pt-1 @min-[40rem]:w-auto @min-[40rem]:border-0 @min-[40rem]:pt-0">
                      <.camelot_seal value={camelot(e.track)} />
                      <span class="shrink-0 font-mono text-body text-primary"><span class="sr-only">BPM </span>{bpm(
                        e.track
                      )}</span>
                      <span class="shrink-0 font-mono text-body tabular-nums text-ink-muted">
                        <span class="sr-only">Duração </span>{if e.track.duration_ms,
                          do: format_ms(e.track.duration_ms),
                          else: "—"}
                      </span>
                      <.row_menu
                        entry={e}
                        set_id={@set.id}
                        movable?={@entry_count > 1}
                        last?={e.position == @entry_count}
                        missing_file?={:missing_file in @readiness[e.track.id]}
                      />
                    </div>
                  </div>
                  <div
                    :if={@entry_count > 1}
                    id={"set-tape-#{e.track.id}"}
                    phx-update="ignore"
                    aria-hidden="true"
                    class="set-tape"
                    data-src={"/audio/#{e.track.id}"}
                    data-levels={wave_path(e.track)}
                    data-ms={e.track.duration_ms || 0}
                    data-bpm={bpm(e.track)}
                    data-seam={e.position > 1 && seam_kind(e, @passages[e.track.id], @trio_starts)}
                  >
                  </div>
                  <p
                    :if={e.position == @entry_count && @entry_count >= 3}
                    class="px-2.5 py-1.5 text-body-sm text-ink-muted"
                  >
                    Fim do set · a última faixa toca até o fim.
                  </p>
                  <.position_form
                    :if={@position_track == e.track.id}
                    track_id={e.track.id}
                    set_id={@set.id}
                    position={e.position}
                    count={@entry_count}
                    error?={@position_error?}
                  />
                </li>
              </ol>
              <div id="set-place-end" phx-update="ignore" class="set-place" />
              <div id="set-carry-bar" phx-update="ignore" hidden>
                <div class="min-w-0 [overflow-wrap:anywhere]">
                  <span class="set-carry-description">
                    Levando <strong></strong>. <span data-summary></span>
                  </span>
                  <span role="status" aria-atomic="true"></span>
                </div>
                <span class="set-carry-keys">
                  <span><kbd>↑ ↓</kbd> acesos</span>
                  <span><kbd>Alt ↑ ↓</kbd> um a um</span>
                  <span><kbd>M</kbd> melhor</span>
                  <span><kbd>Enter</kbd> solta</span>
                </span>
                <button type="button"><kbd>Esc</kbd> Devolver</button>
              </div>
              <.arc_chart series={@arc} />
              <div
                :if={@removal || @selecting?}
                id="set-list-actions"
                class="sticky bottom-0 z-10 mt-2 space-y-1.5 border-t border-white/10 bg-rail px-2.5 py-2 text-body-sm"
              >
                <div
                  :if={@removal}
                  id="set-removed"
                  role="status"
                  class="flex items-center gap-3"
                >
                  <span>{undo_notice(@removal)}</span>
                  <button
                    type="button"
                    id="set-undo-remove"
                    phx-click="undo_remove"
                    phx-value-token={@removal.token}
                    phx-value-set_id={@set.id}
                    class="booth-feedback rounded-sm font-semibold text-primary-soft underline"
                  >
                    Desfazer
                  </button>
                  <button
                    type="button"
                    phx-click="dismiss_removed"
                    phx-value-token={@removal.token}
                    phx-value-set_id={@set.id}
                    aria-label="Fechar aviso"
                    class="ml-auto grid size-7 place-items-center rounded-sm text-ink-muted hover:text-ink"
                  ><span class="hero-x-mark size-4" aria-hidden="true" /></button>
                </div>
                <form
                  :if={@selecting?}
                  id="set-selection"
                  phx-submit="move_selected"
                  class="flex flex-wrap items-center gap-2"
                >
                  <input type="hidden" name="set_id" value={@set.id} />
                  <span class="font-semibold">
                    <span class="font-mono tabular-nums">{MapSet.size(@selected)}</span>
                    {if MapSet.size(@selected) == 1, do: "selecionada", else: "selecionadas"}
                  </span>
                  <label for="set-selection-position" class="text-ink-muted">Mover para a posição</label>
                  <input
                    id="set-selection-position"
                    name="position"
                    type="number"
                    inputmode="numeric"
                    min="1"
                    max={@entry_count - MapSet.size(@selected) + 1}
                    required
                    class="h-7 w-16 rounded-sm border border-white/10 bg-input px-1.5 font-mono text-body-sm tabular-nums text-ink"
                  />
                  <button
                    type="submit"
                    class="rounded-md bg-input px-2.5 py-1 font-semibold text-primary-soft hover:bg-white/8"
                  >
                    Mover
                  </button>
                  <button
                    type="button"
                    id="set-remove-selected"
                    phx-click="remove_selected"
                    phx-value-set_id={@set.id}
                    class="ml-auto rounded-md px-2 py-1 font-semibold text-coral-soft hover:text-coral"
                  >
                    Remover do set
                  </button>
                  <button
                    type="button"
                    phx-click="clear_selection"
                    class="rounded-md px-2 py-1 text-ink-muted hover:text-ink"
                  >
                    Limpar seleção
                  </button>
                </form>
              </div>
              <script :type={Phoenix.LiveView.ColocatedHook} name=".SetSequenceFocus">
                import {belowMiddle, mountOrderDrag} from "@/js/order_drag.js"
                import {mountSetCarry} from "@/js/set_carry.js"
                import {mountSetTape} from "@/js/set_tape.js"
                export default {
                  mounted() {
                    this.handleEvent("set-sequence-focus", ({id}) => {
                      this.focusControl(document.getElementById(id));
                    });
                    this.locate = event => this.focusControl(event.target);
                    this.el.addEventListener("beatgrid:locate-set-position", this.locate);
                    this.cancelOnEscape = event => {
                      const form = event.target.closest("#set-position-form");
                      if (event.key !== "Escape" || !form) return;
                      event.preventDefault();
                      form.querySelector("#set-position-cancel").click();
                    };
                    this.el.addEventListener("keydown", this.cancelOnEscape);
                    this.editOrder();
                    this.keepPlace();
                    this.tape = mountSetTape(this.el);
                    this.carry = mountSetCarry(this, this.orderEvents.signal);
                  },
                  disconnected() { this.carry.offline(); },
                  reconnected() { this.carry.updated(true); },
                  // A track opened from the set comes back to its row, by the page's link or by Back.
                  keepPlace() {
                    this.el.addEventListener("click", event => {
                      if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
                      const row = event.target.closest("a[href^='/track/']")?.closest("li[data-track]");
                      if (!row) return;
                      const here = new URL(location.href);
                      here.searchParams.set("faixa", row.dataset.track);
                      history.replaceState(history.state, "", here);
                    }, {signal: this.orderEvents.signal, capture: true});
                    const left = new URLSearchParams(location.search).get("faixa");
                    const row = left && document.getElementById(`set-track-${left}`);
                    if (!row) return;
                    this.focusControl(document.getElementById(`set-position-${left}`));
                    row.scrollIntoView({block: "center"});
                  },
                  // Arrows walk the records, from place to place, box to box or title to title.
                  // Drag a row, Alt+arrows / Alt+Home / Alt+End or Delete on a focused row,
                  // Shift+click on a checkbox for a range. The server computes every place.
                  editOrder() {
                    this.orderEvents = new AbortController();
                    const options = {signal: this.orderEvents.signal};
                    const setId = () => this.el.closest("#set-workspace").dataset.selectedSet;
                    const entry = target => target.closest?.("li[data-track]");
                    this.el.addEventListener("click", event => {
                      const box = event.target.closest?.("input[data-select]");
                      if (!box) return;
                      const from = this.lastSelected;
                      this.lastSelected = box.dataset.select;
                      if (!event.shiftKey || !from || from === box.dataset.select) return;
                      event.preventDefault();
                      event.stopPropagation();
                      this.pushEvent("select_range", {from, to: box.dataset.select});
                    }, {...options, capture: true});
                    this.el.addEventListener("keydown", event => {
                      if (event.defaultPrevented || event.isComposing || event.ctrlKey || event.metaKey) return;
                      if (event.target.matches("input:not([type=checkbox]), select, textarea")) return;
                      const row = entry(event.target);
                      if (!row) return;
                      const move = {ArrowUp: "up", ArrowDown: "down", Home: "top", End: "bottom"}[event.key];
                      const params = {set_id: setId(), track: row.dataset.track};
                      if (event.altKey && move) {
                        event.preventDefault();
                        this.keptRow = row.id;
                        this.pushEvent("move", {...params, dir: move});
                      } else if (!event.shiftKey && ["ArrowUp", "ArrowDown"].includes(event.key)) {
                        const kind = ["button[id^='set-position-']", "input[data-select]", "a[data-drag-title]"]
                          .find(kind => event.target.matches(kind));
                        const rows = [...this.el.querySelectorAll("li[data-track]:not([hidden])")];
                        const next = kind && rows[rows.indexOf(row) + (move === "up" ? -1 : 1)]?.querySelector(kind);
                        if (!next) return;
                        event.preventDefault();
                        this.focusControl(next);
                        next.scrollIntoView({block: "nearest"});
                      } else if (!event.altKey && !event.shiftKey && event.key === "Delete") {
                        event.preventDefault();
                        this.keptRow = (row.nextElementSibling || row.previousElementSibling)?.id;
                        this.pushEvent("remove", params);
                      }
                    }, options);
                    // From the page, the same arrows enter the list at the first record in view.
                    window.addEventListener("keydown", event => {
                      if (event.defaultPrevented || event.ctrlKey || event.metaKey || event.altKey || event.shiftKey) return;
                      if (!["ArrowUp", "ArrowDown"].includes(event.key) || this.el.hasAttribute("data-carry")) return;
                      if (event.target !== document.body && event.target !== this.el) return;
                      const top = this.el.getBoundingClientRect().top;
                      const rows = [...this.el.querySelectorAll("li[data-track]:not([hidden]) [data-set-row]")];
                      const row = rows.find(row => row.getBoundingClientRect().top >= top) || rows.at(-1);
                      if (!row) return;
                      event.preventDefault();
                      const place = row.querySelector("button[id^='set-position-']");
                      this.focusControl(place);
                      place.scrollIntoView({block: "nearest"});
                    }, options);
                    mountOrderDrag(this.el, {
                      signal: options.signal,
                      begin: row => {
                        if (!row.matches("[data-set-row]")) return;
                        const {track, position} = entry(row).dataset;
                        return {row, track, position, set: setId(), count: row.dataset.dragCount};
                      },
                      locate: (event, drag) => {
                        if (drag.set !== setId() || drag.track !== entry(drag.row)?.dataset.track ||
                            drag.count !== drag.row.dataset.dragCount) return;
                        const target = entry(event.target);
                        const row = target?.querySelector("[data-set-row]");
                        if (!row || row === drag.row) return;
                        return this.carry.locate({row, anchor: target.dataset.track, after: belowMiddle(event, row)});
                      },
                      commit: spot => this.carry.commit(spot)
                    });
                  },
                  beforeUpdate() {
                    this.tape.remember();
                    const control = document.activeElement;
                    const row = control?.closest("li[data-position]");
                    this.moveFocus = row && this.el.contains(row) && control.matches("button[phx-value-dir]")
                      ? {rowId: row.id, position: row.dataset.position, direction: control.getAttribute("phx-value-dir")}
                      : null;
                  },
                  updated() {
                    this.carry.updated();
                    this.tape.updated();
                    if (this.keptRow && document.activeElement === document.body) {
                      this.focusControl(document.getElementById(this.keptRow)?.querySelector("button[id^='set-position-']"));
                    }
                    this.keptRow = null;
                    if (!this.moveFocus) return;
                    const {rowId, position, direction} = this.moveFocus;
                    const row = document.getElementById(rowId);
                    if (!row || row.dataset.position === position) return;
                    const button = row.querySelector(`button[phx-value-dir="${direction}"]`);
                    if (document.activeElement !== document.body && document.activeElement !== button) return;
                    this.focusControl(button?.disabled ? row.querySelector("button[id^='set-position-']") : button);
                  },
                  focusControl(target) {
                    if (!target || !this.el.contains(target)) return;
                    target.focus({preventScroll: true});
                    (target.form || target).scrollIntoView({block: "nearest", inline: "nearest"});
                    if (target instanceof HTMLInputElement) target.select();
                  },
                  destroyed() {
                    this.tape.destroy();
                    this.orderEvents.abort();
                    this.el.removeEventListener("beatgrid:locate-set-position", this.locate);
                    this.el.removeEventListener("keydown", this.cancelOnEscape);
                  }
                }
              </script>
            </div>
          </section>

          <aside
            id="set-workbench"
            class={[
              "@container flex shrink-0 flex-col border-t border-white/6 bg-rail desk:min-h-0 desk:border-l desk:border-t-0",
              rail_width(@open_panels)
            ]}
          >
            <% compact? = MapSet.size(@open_panels) == 0 %>
            <h2 class={[
              "shrink-0 px-3 pt-3 text-body-lg font-semibold text-ink-secondary",
              compact? && "desk:sr-only"
            ]}>
              Montagem
            </h2>
            <div
              id="set-tools-scroll"
              role="region"
              aria-label="Ferramentas de montagem"
              tabindex="0"
              class={[
                "desk:relative desk:min-h-0 desk:flex-1 desk:overflow-y-auto desk:overscroll-contain",
                if(compact?,
                  do: "flex flex-wrap gap-1 p-2 desk:flex-col desk:items-center desk:px-1",
                  else: "space-y-2 p-3"
                )
              ]}
            >
              <div id="set-planning-tools" class={if compact?, do: "contents", else: "space-y-2"}>
                <.collapsible
                  id="plan"
                  title="Planejar set"
                  icon="hero-presentation-chart-line"
                  open_panels={@open_panels}
                >
                  <.plan_form
                    set_id={@set.id}
                    presets={@plan_presets}
                    params={@plan_params}
                    max_tracks={@max_plan_tracks}
                    folders={@folders}
                    set_details={@set_details}
                    other_sets={Enum.reject(@sets, &(@set && &1.id == @set.id))}
                    planning?={MapSet.member?(@planning_sets, @set.id)}
                  />
                </.collapsible>

                <.collapsible
                  id="fill"
                  title="Preencher seção"
                  icon="hero-queue-list"
                  open_panels={@open_panels}
                >
                  <.section_fill active={@active_section} set_id={@set.id} />
                </.collapsible>

                <.collapsible
                  id="console"
                  title="Mesa de mixagem"
                  icon="hero-adjustments-horizontal"
                  subtitle={console_subtitle(last_track_title(@entries))}
                  open_panels={@open_panels}
                >
                  <:action>
                    <button
                      phx-click="reset_console"
                      class="inline-flex items-center gap-1 rounded-md border border-white/8 px-2.5 py-1 text-[11px] font-semibold text-ink-muted hover:text-ink"
                    >
                      <span class="hero-arrow-path size-3.5" aria-hidden="true" /> Resetar
                    </button>
                  </:action>
                  <div class="px-4 pt-3"><.criteria_button /></div>
                  <.console_body
                    weights={@weights}
                    filters={@filters}
                    folders={@folders}
                    nonce={@console_nonce}
                  />
                </.collapsible>
              </div>
              <div id="set-catalog-tools" class={if compact?, do: "contents", else: "space-y-2"}>
                <.collapsible
                  id="search"
                  title="Buscar faixa"
                  icon="hero-magnifying-glass"
                  open_panels={@open_panels}
                >
                  <.search_box
                    focus?={@focus_search?}
                    query={@search_query}
                    ambiguous_ids={@ambiguous_ids}
                    set_id={@set.id}
                    results={@search_results}
                    positions={Map.new(@entries, &{&1.track.id, &1.position})}
                    playing_id={@playing_track_id}
                    replacing={@replacing && Enum.find(@entries, &(&1.track.id == @replacing))}
                  />
                </.collapsible>
                <.collapsible
                  id="candidates"
                  title="Próximas faixas"
                  icon="hero-forward"
                  open_panels={@open_panels}
                >
                  <.candidate_list
                    candidates={@candidates}
                    ambiguous_ids={@ambiguous_ids}
                    set_id={@set.id}
                    weights={@weights}
                    empty?={@entries == []}
                    section={role_label(@active_section)}
                    playing_id={@playing_track_id}
                  />
                </.collapsible>
              </div>
            </div>
          </aside>
        </div>
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".SetWorkbench">
        export default {
          mounted() {
            this.wide = window.matchMedia("(min-width: 120rem) and (min-height: 36rem)");
            this.catalog = ["search", "candidates"];
            this.openCatalog = () => {
              if (!this.wide.matches) return;
              const panels = this.catalog.filter(key => {
                try { return sessionStorage.getItem("beatgrid:set-panel:" + key) !== "closed"; }
                catch { return true; }
              });
              if (panels.length) this.pushEvent("open_wide_catalog", {panels});
            };
            this.remember = event => {
              const button = event.target.closest("button");
              if (!button) return;
              const openSearch = button.id === "set-find-track";
              const key = openSearch ? "search" : button.getAttribute("phx-value-panel");
              if (!this.catalog.includes(key)) return;
              const open = openSearch || button.getAttribute("aria-expanded") === "false";
              try { sessionStorage.setItem("beatgrid:set-panel:" + key, open ? "open" : "closed"); }
              catch { /* A restricted storage context still has functional panels. */ }
            };
            this.findTrack = event => {
              const typing = event.target.matches?.("input, textarea, select") || event.target.isContentEditable;
              if (event.key !== "/" || typing || event.ctrlKey || event.metaKey || event.altKey) return;
              const find = this.el.querySelector("#set-find-track");
              if (!find) return;
              event.preventDefault();
              find.click();
            };
            window.addEventListener("keydown", this.findTrack);
            this.el.addEventListener("click", this.remember, true);
            this.wide.addEventListener("change", this.openCatalog);
            this.openCatalog();
          },
          beforeUpdate() {
            this.focusedOrderSet = document.activeElement?.closest("#set-passage-map")
              ? this.el.dataset.selectedSet : null;
          },
          updated() {
            if (!this.focusedOrderSet || this.el.dataset.selectedSet !== this.focusedOrderSet ||
                this.el.dataset.runningOrder || document.activeElement !== document.body) return;
            this.el.querySelector('#set-track-scroll [data-position="1"] button[id^="set-position-"]')?.focus();
          },
          reconnected() { this.openCatalog(); },
          destroyed() {
            window.removeEventListener("keydown", this.findTrack);
            this.el.removeEventListener("click", this.remember, true);
            this.wide.removeEventListener("change", this.openCatalog);
          }
        }
      </script>
      <.criteria_modal :if={@show_criteria} folders={@folders} />
    </.app_shell>
    """
  end

  attr :set, :map, required: true
  attr :current?, :boolean, required: true
  attr :path, :string, required: true
  attr :detail, :string, default: nil
  attr :summary, :map, default: nil

  defp set_choice(assigns) do
    ~H"""
    <div class="group/set relative">
      <.link
        id={"set-choice-#{@set.id}"}
        patch={@path}
        aria-current={@current? && "page"}
        class={[
          "booth-feedback flex w-full items-center gap-1.5 rounded-md px-2.5 py-2 text-left text-body-sm",
          if(@current?,
            do: "bg-primary/15 text-primary",
            else: "text-ink-secondary hover:bg-white/5"
          )
        ]}
      >
        <span class="min-w-0 flex-1 [overflow-wrap:anywhere]">
          {@set.name}
          <span :if={@detail} class="block text-caption text-ink-muted">{@detail}</span>
          <span
            :if={@summary}
            data-set-size
            class="block font-mono text-[10px] tabular-nums text-ink-muted"
          >
            {@summary.count} · {clock(@summary.duration_ms)}
          </span>
        </span>
        <span
          :if={@summary && @summary.blocking > 0}
          data-set-pending="blocking"
          class="shrink-0 rounded-xs bg-coral/15 px-1 font-mono text-[10px] font-bold tabular-nums text-coral"
          title={"#{@summary.blocking} faixa(s) que não vão tocar: fora da biblioteca, arquivo ausente ou corrompido"}
        >
          {@summary.blocking}
        </span>
        <span
          :if={@summary && @summary.blocking == 0 && @summary.preparation > 0}
          data-set-pending="preparation"
          class="shrink-0 rounded-xs bg-amber/15 px-1 font-mono text-[10px] font-bold tabular-nums text-amber"
          title={"#{@summary.preparation} faixa(s) pedem preparo antes do baile"}
        >
          {@summary.preparation}
        </span>
      </.link>
      <div class="absolute bottom-1 right-1 hidden gap-px rounded-sm bg-pill group-focus-within/set:flex group-hover/set:flex">
        <button
          type="button"
          phx-click="duplicate_listed"
          phx-value-id={@set.id}
          aria-label={"Duplicar o set #{@set.name}"}
          title="Duplicar"
          class="booth-feedback grid size-6 place-items-center rounded-sm text-ink-muted hover:text-ink"
        ><span class="hero-document-duplicate-mini size-3.5" aria-hidden="true" /></button>
        <button
          type="button"
          phx-click="delete_listed"
          phx-value-id={@set.id}
          data-confirm={"Excluir o set “#{@set.name}”? As faixas continuam na biblioteca."}
          aria-label={"Excluir o set #{@set.name}"}
          title="Excluir"
          class="booth-feedback grid size-6 place-items-center rounded-sm text-ink-muted hover:text-coral"
        ><span class="hero-trash-mini size-3.5" aria-hidden="true" /></button>
      </div>
    </div>
    """
  end

  attr :set_id, :string, required: true
  attr :counts, :list, required: true
  attr :filter, :any, required: true
  attr :shown, :any, required: true
  attr :total, :integer, required: true

  defp readiness_bar(assigns) do
    problem =
      case assigns.filter do
        {:problem, problem} -> problem
        _other -> nil
      end

    assigns = assign(assigns, :problem, problem)

    ~H"""
    <div
      id="set-readiness"
      class="order-last flex min-h-9 min-w-0 basis-full flex-wrap content-center items-center gap-1.5 text-body-sm @min-[44rem]:order-none @min-[44rem]:flex-1 @min-[44rem]:basis-0"
    >
      <span class="sr-only">Prontidão</span>
      <span :if={@counts == []} class="inline-flex items-center gap-1.5 text-ink-muted">
        <span class="size-1.5 rounded-full bg-green" aria-hidden="true" />
        nenhuma pendência nas faixas
      </span>
      <button
        :for={{problem, n} <- @counts}
        type="button"
        id={"set-problem-#{problem}"}
        phx-click="filter_list"
        phx-value-by={problem}
        aria-pressed={to_string(@filter == {:problem, problem})}
        title={health_hint(problem)}
        class="bg-token-chip booth-feedback inline-flex items-center gap-1.5 rounded-xs px-1.5 py-0.5 text-caption font-bold uppercase tracking-wide aria-pressed:ring-1 aria-pressed:ring-current"
        style={"--c:#{health_color(Health.severity(problem))}"}
      >
        <span class="font-mono tabular-nums">{n}</span> {health_label(problem)}
      </button>
      <div
        :if={@problem}
        id="set-problem-detail"
        class="flex basis-full flex-wrap items-center gap-x-3 gap-y-1 text-ink-secondary"
      >
        <span>{health_hint(@problem)}</span>
        <button
          :if={action = fix_action(@problem, @shown)}
          type="button"
          id="set-fix"
          phx-click="fix"
          phx-value-set_id={@set_id}
          phx-value-problem={@problem}
          data-confirm={
            @problem == :gain_pending &&
              "Aplicar o ganho em #{@shown} faixa(s)? O arquivo é regravado. O original fica em _Backups/Gain e o lote pode ser desfeito em Manutenção. #{Loudness.mp3_loss_warning()}"
          }
          class="booth-feedback rounded-md bg-input px-2.5 py-1 font-semibold text-primary-soft hover:bg-white/8"
        >
          {action}
        </button>
        <span :if={is_nil(fix_action(@problem, @shown))} class="text-ink-muted">
          {manual_fix(@problem)}
        </span>
        <.link
          :if={@problem == :missing_file}
          navigate={~p"/resgate"}
          class="text-primary-soft underline"
        >
          Abrir Recuperação
        </.link>
      </div>
      <p
        :if={@filter}
        id="set-filter-status"
        role="status"
        class="basis-full text-caption text-ink-muted"
      >
        Mostrando <span class="font-mono tabular-nums">{@shown}</span>
        de <span class="font-mono tabular-nums">{@total}</span>
        faixas. As posições não mudam.
        <button
          type="button"
          phx-click="filter_list"
          phx-value-by=""
          class="booth-feedback rounded-sm font-semibold text-primary-soft underline"
        >
          Mostrar todas
        </button>
      </p>
    </div>
    """
  end

  attr :entry, :map, required: true
  attr :set_id, :string, required: true
  attr :last?, :boolean, required: true
  attr :movable?, :boolean, required: true
  attr :missing_file?, :boolean, required: true

  defp row_menu(assigns) do
    assigns =
      assign(assigns,
        id: assigns.entry.track.id,
        name: "faixa #{assigns.entry.position}, #{title(assigns.entry.track)}",
        item:
          "booth-feedback flex min-h-7 w-full items-center justify-between gap-3 rounded-sm px-2 text-left hover:bg-white/8 disabled:cursor-not-allowed disabled:opacity-30"
      )

    ~H"""
    <div class="relative ml-auto shrink-0">
      <button
        type="button"
        id={"set-row-menu-toggle-#{@id}"}
        aria-haspopup="true"
        aria-expanded="false"
        aria-controls={"set-row-menu-#{@id}"}
        aria-label={"Mais ações: #{@name}"}
        title="Mais ações"
        phx-click={
          JS.toggle(to: "#set-row-menu-#{@id}")
          |> JS.toggle_attribute({"aria-expanded", "true", "false"})
        }
        class="booth-feedback grid size-7 place-items-center rounded-sm text-ink-muted hover:bg-white/5 hover:text-ink"
      ><span class="hero-ellipsis-horizontal size-4" aria-hidden="true" /></button>
      <div
        id={"set-row-menu-#{@id}"}
        phx-click-away={
          JS.hide()
          |> JS.set_attribute({"aria-expanded", "false"}, to: "#set-row-menu-toggle-#{@id}")
        }
        class="absolute right-0 z-20 mt-1 hidden w-56 rounded-md border border-white/10 bg-pill p-1 text-body-sm text-ink-secondary"
      >
        <button
          :if={@movable?}
          type="button"
          data-take
          phx-click={
            JS.hide(to: "#set-row-menu-#{@id}")
            |> JS.set_attribute({"aria-expanded", "false"}, to: "#set-row-menu-toggle-#{@id}")
          }
          class={@item}
        >
          Levar para outro lugar <kbd class="font-mono text-caption text-ink-muted">M</kbd>
        </button>
        <button
          type="button"
          phx-click="move"
          phx-value-set_id={@set_id}
          phx-value-track={@id}
          phx-value-dir="top"
          disabled={@entry.position == 1}
          aria-label={"Para o topo: #{@name}"}
          class={@item}
        >
          Para o topo <kbd class="font-mono text-caption text-ink-muted">Alt Home</kbd>
        </button>
        <button
          type="button"
          phx-click="move"
          phx-value-set_id={@set_id}
          phx-value-track={@id}
          phx-value-dir="bottom"
          disabled={@last?}
          aria-label={"Para o fim: #{@name}"}
          class={@item}
        >
          Para o fim <kbd class="font-mono text-caption text-ink-muted">Alt End</kbd>
        </button>
        <button
          type="button"
          phx-click="replace_start"
          phx-value-set_id={@set_id}
          phx-value-track={@id}
          aria-label={"Trocar gravação: #{@name}"}
          class={@item}
        >
          Trocar gravação
        </button>
        <.link :if={@missing_file?} navigate={~p"/resgate"} class={@item}>
          Abrir Recuperação
        </.link>
        <button
          type="button"
          phx-click="remove"
          phx-value-set_id={@set_id}
          phx-value-track={@id}
          aria-label={"Remover do set: #{@name}"}
          class={[@item, "mt-1 border-t border-white/8 text-coral-soft"]}
        >
          Remover do set <kbd class="font-mono text-caption text-ink-muted">Delete</kbd>
        </button>
      </div>
    </div>
    """
  end

  attr :track, :map, required: true
  attr :set, :any, required: true
  attr :member?, :boolean, default: false
  attr :query, :map, required: true

  defp proposed_recording(assigns) do
    ~H"""
    <section
      id="set-proposed-track"
      class="mb-4 rounded-md border border-primary/30 bg-surface p-3"
      aria-labelledby="proposed-track-heading"
    >
      <div class="flex min-w-0 items-start gap-3">
        <.cover src={cover_src(@track)} artist={@track.tag_artist} size={40} />
        <div class="min-w-0 flex-1">
          <h2 id="proposed-track-heading" class="text-body-sm font-semibold text-primary-soft">
            Faixa escolhida para o set
          </h2>
          <p class="break-words text-body-lg font-semibold text-ink">{title(@track)}</p>
          <p :if={@track.tag_artist} class="break-words text-body-sm text-ink-secondary">
            {@track.tag_artist}
          </p>
          <p class="mt-1 break-words font-mono text-caption text-ink-muted [overflow-wrap:anywhere]">
            {@track.rel_path}
          </p>
        </div>
      </div>
      <p :if={is_nil(@set)} class="mt-3 text-body text-ink-secondary">
        Escolha um set em Meus sets ou crie um novo. A faixa ainda não foi adicionada.
      </p>
      <p :if={@set && @member?} class="mt-3 text-body text-ink-secondary">
        A faixa já está neste set: “{@set.name}”.
      </p>
      <div class="mt-3 flex flex-wrap items-center gap-3">
        <button
          :if={@set && !@member?}
          id="set-add-proposed-track"
          type="button"
          phx-click="append"
          phx-value-set_id={@set.id}
          phx-value-track={@track.id}
          class="max-w-full rounded-md bg-primary-deep px-3 py-2 text-left text-body-sm font-semibold text-white [overflow-wrap:anywhere]"
        >Adicionar ao final de “{@set.name}”</button>
        <.link patch={set_path(@set, nil)} class="text-body-sm text-ink-secondary hover:underline">{if @member?,
          do: "Concluir escolha",
          else: "Cancelar escolha"}</.link>
        <.link
          navigate={TrackNavigation.proposal_detail_path(@query, @set)}
          class="text-body-sm text-primary hover:underline"
        >Voltar à ficha</.link>
      </div>
    </section>
    """
  end

  attr :track_id, :string, required: true
  attr :set_id, :string, required: true
  attr :position, :integer, required: true
  attr :count, :integer, required: true
  attr :error?, :boolean, required: true

  defp position_form(assigns) do
    ~H"""
    <form
      id="set-position-form"
      phx-submit="save_position"
      class="booth-disclosure flex flex-wrap items-center gap-2 px-2.5 py-1.5"
    >
      <input type="hidden" name="set_id" value={@set_id} />
      <input type="hidden" name="track" value={@track_id} />
      <label
        for={"set-position-input-#{@track_id}"}
        class="text-body-sm font-semibold text-ink-secondary"
      >
        Posição
      </label>
      <input
        id={"set-position-input-#{@track_id}"}
        type="number"
        name="position"
        inputmode="numeric"
        min="1"
        max={@count}
        required
        value={@position}
        aria-invalid={to_string(@error?)}
        aria-describedby={if @error?, do: "set-position-error", else: "set-position-range"}
        class="h-8 w-16 rounded-md border border-white/10 bg-input px-2 font-mono text-body text-ink"
      />
      <span id="set-position-range" class="text-caption text-ink-muted">de 1 a {@count}</span>
      <button
        type="submit"
        phx-disable-with="Movendo…"
        class="booth-feedback booth-press min-h-8 rounded-md bg-primary/15 px-2.5 text-body-sm font-semibold text-primary-soft hover:bg-primary/25"
      >
        Mover
      </button>
      <button
        type="button"
        id="set-position-cancel"
        phx-click="cancel_position"
        phx-value-set_id={@set_id}
        phx-value-track={@track_id}
        class="booth-feedback min-h-8 rounded-md px-2 text-body-sm text-ink-secondary hover:text-ink"
      >Cancelar</button>
      <p :if={@error?} id="set-position-error" role="alert" class="w-full text-body-sm text-coral">
        Informe uma posição de 1 a {@count}.
      </p>
    </form>
    """
  end

  defp criteria_button(assigns) do
    ~H"""
    <button
      type="button"
      id="open-set-criteria"
      aria-haspopup="dialog"
      phx-click="show_criteria"
      class="inline-flex w-fit text-body-sm text-primary-soft underline underline-offset-2"
    >
      Consultar arco de energia e afinidade de estilos
    </button>
    """
  end

  attr :sets?, :boolean, required: true

  defp empty_state(assigns) do
    ~H"""
    <div class="flex h-full min-h-56 flex-col items-center justify-center gap-3 px-4 py-8 text-center">
      <span class="hero-queue-list size-10 text-ink-disabled" />
      <p class="text-body text-ink-muted">
        {if @sets?, do: "Escolha um set em Meus sets ou comece outro.", else: "Nenhum set ainda."}
      </p>
      <button
        id="set-create-first"
        type="button"
        phx-click="new_set"
        class="booth-press rounded-md bg-primary-deep px-3 py-2 text-body-sm font-semibold text-white"
      >
        Novo set
      </button>
      <.criteria_button />
    </div>
    """
  end

  defp rail_width(open_panels) do
    if MapSet.size(open_panels) == 0,
      do: "w-full desk:w-11",
      else: "w-full desk:w-80 2xl:desk:w-[clamp(25rem,18vw,35rem)]"
  end

  defp console_subtitle(nil), do: "ajuste o peso de cada critério"
  defp console_subtitle(from), do: "a partir de #{from}"

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :subtitle, :string, default: nil
  attr :icon, :string, required: true
  attr :open_panels, :any, required: true
  slot :action
  slot :inner_block, required: true

  # With every panel closed the rail is a strip of icons; opening one widens it.
  defp collapsible(assigns) do
    assigns =
      assign(assigns,
        open: MapSet.member?(assigns.open_panels, assigns.id),
        compact?: MapSet.size(assigns.open_panels) == 0
      )

    ~H"""
    <button
      :if={@compact?}
      id={"set-panel-toggle-#{@id}"}
      type="button"
      phx-click="toggle_panel"
      phx-value-panel={@id}
      phx-value-open="true"
      aria-expanded="false"
      aria-controls={"set-panel-#{@id}"}
      title={@title}
      class="booth-feedback booth-press inline-flex min-h-9 items-center gap-2 rounded-md px-2.5 text-body-sm text-ink-secondary hover:bg-white/5 hover:text-ink desk:size-9 desk:justify-center desk:px-0"
    >
      <span class={[@icon, "size-4 shrink-0"]} aria-hidden="true" />
      <span class="desk:sr-only">{@title}</span>
    </button>
    <div :if={@compact?} id={"set-panel-#{@id}"} hidden></div>
    <section :if={!@compact?} class="overflow-hidden rounded-xl border border-white/8 bg-surface">
      <header class={[
        "flex items-center justify-between gap-2 bg-surface-2",
        @open && "border-b border-white/6"
      ]}>
        <button
          id={"set-panel-toggle-#{@id}"}
          type="button"
          phx-click="toggle_panel"
          phx-value-panel={@id}
          phx-value-open={to_string(not @open)}
          aria-expanded={to_string(@open)}
          aria-controls={"set-panel-#{@id}"}
          class="booth-feedback booth-press flex min-w-0 flex-1 items-center gap-2 px-4 py-2.5 text-left hover:bg-white/5"
        >
          <span class={[
            "hero-chevron-down size-4 shrink-0 text-ink-muted motion-safe:transition-transform motion-safe:duration-150 motion-safe:ease-out",
            !@open && "-rotate-90"
          ]} />
          <span class="min-w-0">
            <span class="block text-body-sm font-semibold text-ink">{@title}</span>
            <span :if={@subtitle} class="block truncate text-caption text-ink-faint">{@subtitle}</span>
          </span>
        </button>
        <div :if={@open and @action != []} class="shrink-0 pr-3">{render_slot(@action)}</div>
      </header>
      <div id={"set-panel-#{@id}"} hidden={not @open} class={@open && "booth-context"}>
        {if @open, do: render_slot(@inner_block)}
      </div>
    </section>
    """
  end

  attr :set_id, :string, required: true
  attr :presets, :list, required: true
  attr :params, :map, required: true
  attr :max_tracks, :integer, required: true
  attr :folders, :list, required: true
  attr :other_sets, :list, required: true
  attr :set_details, :map, required: true
  attr :planning?, :boolean, default: false

  @arc_shapes [
    {"wave", "Onda · acompanha a duração"},
    {"rise", "Subindo"},
    {"fall", "Descendo"},
    {"peak", "Montanha"},
    {"steady", "Constante"}
  ]

  # Every select marks its current option: redrawn without one, it goes blank and
  # submits nothing. The last reference may be the set now open, which is not listed.
  defp plan_form(assigns) do
    reference = Enum.find(assigns.other_sets, &(&1.id == assigns.params["reference_set_id"]))
    assigns = assign(assigns, arc_shapes: @arc_shapes, reference_id: reference && reference.id)

    ~H"""
    <form id="plan-set-form" phx-change="plan_changed" phx-submit="plan_set" class="space-y-3 p-4">
      <input type="hidden" name="set_id" value={@set_id} />
      <label class="block space-y-1">
        <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">Preset</span>
        <select name="preset" class={plan_input()}>
          <option :for={p <- @presets} value={p.key} selected={p.key == @params["preset"]}>
            {p.name}
          </option>
        </select>
        <span class="block text-caption text-ink-muted">Escolha um preset e ajuste os controles.</span>
      </label>

      <div class="grid grid-cols-2 gap-2 @min-[22rem]:grid-cols-[minmax(0,1.25fr)_minmax(0,1fr)_minmax(0,1fr)]">
        <label class="col-span-2 min-w-0 space-y-1 @min-[22rem]:col-span-1">
          <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">Medir por</span>
          <select name="mode" class={plan_input()}>
            <option value="duration" selected={@params["mode"] != "tracks"}>Duração</option>
            <option value="tracks" selected={@params["mode"] == "tracks"}>Faixas</option>
          </select>
        </label>
        <label class="space-y-1">
          <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">Minutos</span>
          <input
            type="number"
            name="duration_minutes"
            value={@params["duration_minutes"]}
            min="15"
            max="720"
            class={plan_input()}
          />
        </label>
        <label class="space-y-1">
          <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">Faixas</span>
          <input
            type="number"
            name="track_count"
            value={@params["track_count"]}
            min="2"
            max={@max_tracks}
            class={plan_input()}
          />
        </label>
      </div>

      <label :if={@other_sets != []} class="block space-y-1">
        <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
          Set de referência
        </span>
        <select name="reference_set_id" class={plan_input()}>
          <option value="" selected={@reference_id == nil}>— biblioteca toda</option>
          <option
            :for={s <- @other_sets}
            value={s.id}
            selected={s.id == @reference_id}
          >
            {SetChoices.label(s, @set_details)}
          </option>
        </select>
        <span class="block text-[10px] text-ink-faint/70">
          Usa só as músicas desse set como base — sets menores e refinados.
          Com ele ligado, os estilos marcados abaixo entram <em>também</em> da biblioteca toda.
        </span>
      </label>

      <fieldset class="space-y-1">
        <legend class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
          Estilos <span class="text-ink-faint/60 normal-case">— tudo em "—" = todos por igual</span>
        </legend>
        <div class="grid gap-x-3 gap-y-1.5 @min-[30rem]:grid-cols-2">
          <label
            :for={f <- @folders}
            class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-2 text-caption text-ink-secondary"
            title="Principal = peso cheio · Se muito boa = entra só quando se destaca (nota, ouro, encaixe no arco)"
          >
            <span class="min-w-0 [overflow-wrap:anywhere]">{f.display_name}</span>
            <select
              name={"style_tier[#{f.key}]"}
              class="h-8 rounded-md border border-white/8 bg-input px-2 text-[11px] focus:border-primary/50 focus:outline-none"
            >
              <option value="" selected={@params["style_tier"][f.key] in [nil, ""]}>—</option>
              <option value="primary" selected={@params["style_tier"][f.key] == "primary"}>
                Principal
              </option>
              <option value="secondary" selected={@params["style_tier"][f.key] == "secondary"}>
                Se muito boa
              </option>
            </select>
          </label>
        </div>
      </fieldset>

      <div class="grid grid-cols-3 gap-2">
        <label class="space-y-1">
          <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">BPM mín</span>
          <input
            type="number"
            name="bpm_min"
            value={@params["bpm_min"]}
            min="0"
            max="250"
            placeholder="—"
            class={plan_input()}
          />
        </label>
        <label class="space-y-1">
          <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">BPM máx</span>
          <input
            type="number"
            name="bpm_max"
            value={@params["bpm_max"]}
            min="0"
            max="250"
            placeholder="—"
            class={plan_input()}
          />
        </label>
        <label
          class="space-y-1"
          title="Corta só faixas que você avaliou ABAIXO disso — sem nota, passa"
        >
          <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">Nota mín</span>
          <input
            type="number"
            name="min_rating"
            value={@params["min_rating"]}
            min="0"
            max="10"
            placeholder="—"
            class={plan_input()}
          />
        </label>
      </div>

      <div class="grid grid-cols-[1fr_1fr] items-end gap-2">
        <label class="space-y-1">
          <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">Arco de energia</span>
          <select name="arc_shape" class={plan_input()}>
            <option
              :for={{val, label} <- @arc_shapes}
              value={val}
              selected={val == @params["arc_shape"]}
            >
              {label}
            </option>
          </select>
        </label>
        <label
          class="space-y-1"
          title="Garante pelo menos 1 música ouro a cada N faixas — tempera o set sem exigir ouro em tudo"
        >
          <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
            Ouro garantido
          </span>
          <select name="gold_every" class={plan_input()}>
            <option value="" selected={@params["gold_every"] in [nil, ""]}>—</option>
            <option :for={n <- ~w(8 5 3)} value={n} selected={@params["gold_every"] == n}>
              ≥1 a cada {n}
            </option>
          </select>
        </label>
      </div>

      <div class="flex flex-wrap gap-x-4 gap-y-1">
        <label class="flex items-center gap-2 text-caption text-ink-secondary">
          <input
            type="checkbox"
            name="avoid_artist_repeat"
            value="true"
            checked={@params["avoid_artist_repeat"] == "true"}
            class="accent-primary"
          /> Não repetir artista
        </label>
        <label
          class="flex items-center gap-2 text-caption text-ink-secondary"
          title="As notas que você deu puxam a escolha — influencia, não exclui quem não tem nota"
        >
          <input
            type="checkbox"
            name="prioritize_rating"
            value="true"
            checked={@params["prioritize_rating"] == "true"}
            class="accent-primary"
          /> Priorizar bem avaliadas
        </label>
        <label
          class="flex items-center gap-2 text-caption text-ink-secondary"
          title="Só as mais instrumentais do acervo (menos vozes) — exige análise Soundcharts"
        >
          <input
            type="checkbox"
            name="less_vocals"
            value="true"
            checked={@params["less_vocals"] == "true"}
            class="accent-primary"
          /> Menos vozes (instrumental)
        </label>
        <label
          class="flex items-center gap-2 text-caption text-ink-secondary"
          title="Encadeia tons compatíveis (Camelot) faixa a faixa — desligado por padrão: em playlists longas prende tudo num tom só"
        >
          <input
            type="checkbox"
            name="match_keys"
            value="true"
            checked={@params["match_keys"] == "true"}
            class="accent-primary"
          /> Casar tons (harmonia)
        </label>
      </div>

      <fieldset :if={@other_sets != []} class="space-y-1">
        <legend class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
          Não repetir música com
        </legend>
        <div class="max-h-24 space-y-1 overflow-y-auto rounded-md border border-white/8 bg-input px-2 py-1.5">
          <label
            :for={s <- @other_sets}
            id={"plan-exclude-#{s.id}"}
            class="flex items-start gap-1.5 text-caption text-ink-secondary"
          >
            <input
              type="checkbox"
              name="exclude_set_ids[]"
              value={s.id}
              checked={s.id in (@params["exclude_set_ids"] || [])}
              class="shrink-0 accent-primary"
            />
            <span class="min-w-0 [overflow-wrap:anywhere]">
              {s.name}<span :if={detail = @set_details[s.id]} class="block text-ink-muted">{detail}</span>
            </span>
          </label>
        </div>
      </fieldset>

      <%!-- Enter in any field submits with the first button: it must never replace the set. --%>
      <div class="flex items-center gap-2 pt-1">
        <button
          name="fill_mode"
          value="append"
          disabled={@planning?}
          class="booth-feedback booth-press flex-1 rounded-md border border-white/12 bg-input px-3 py-1.5 text-body-sm font-semibold text-ink-secondary hover:border-primary/40 hover:text-ink disabled:opacity-40"
        >
          Adicionar
        </button>
        <button
          name="fill_mode"
          value="replace"
          disabled={@planning?}
          class="booth-feedback booth-press flex-1 rounded-md bg-primary-deep px-3 py-1.5 text-body-sm font-semibold text-white hover:bg-primary-deep/90 disabled:opacity-40"
        >
          {if @planning?, do: "Planejando…", else: "Refazer"}
        </button>
      </div>
    </form>
    """
  end

  defp plan_input,
    do:
      "h-8 w-full min-w-0 rounded-md border border-white/8 bg-input px-2 py-1.5 text-body-sm focus:border-primary/50 focus:outline-none"

  attr :series, :list, required: true

  defp arc_chart(assigns) do
    series = assigns.series
    n = length(series)
    bpms = series |> Enum.map(& &1.bpm) |> Enum.filter(&is_number/1)
    {bmin, bmax} = if bpms == [], do: {0.0, 1.0}, else: {Enum.min(bpms), Enum.max(bpms)}
    bpm_paths = arc_bpm_paths(series, n, bmin, bmax)

    assigns =
      assign(assigns,
        n: n,
        energy_pts: arc_energy_pts(series, n),
        bpm_paths: bpm_paths,
        bpm_pts: List.flatten(bpm_paths),
        bpm_missing: n - length(bpms),
        bpm_scale: arc_bpm_scale(bpms, bmin, bmax)
      )

    ~H"""
    <details
      :if={@n >= 2}
      id="set-arc-chart"
      class="mt-4 max-w-3xl rounded-lg border border-white/8 bg-surface"
    >
      <summary class="booth-feedback cursor-pointer px-3 py-2 text-body-sm font-semibold text-ink-secondary hover:text-ink">
        Arco do set <span class="ml-1 font-normal text-ink-muted">Energia e BPM</span>
      </summary>
      <div class="booth-panel border-t border-white/8 px-3 pb-3 pt-2">
        <div class="mb-2 flex flex-wrap items-center justify-end gap-x-3 gap-y-1">
          <div class="flex items-center gap-3 text-[10px] text-ink-faint">
            <span class="flex items-center gap-1">
              <span class="inline-block size-2 rounded-full bg-primary-deep"></span>pico
            </span>
            <span class="flex items-center gap-1">
              <span class="inline-block size-2 rounded-full bg-green"></span>respiro
            </span>
            <span class="flex items-center gap-1">
              <span class="inline-block size-2 rounded-full bg-ink-faint"></span>abertura/queda
            </span>
          </div>
        </div>
        <div class="grid grid-cols-1 gap-x-5 gap-y-2 sm:grid-cols-2">
          <div>
            <div class="flex items-baseline justify-between gap-2 text-caption text-ink-muted">
              <span>Energia</span>
              <span data-arc-scale="energy" class="font-mono tabular-nums">0–100%</span>
            </div>
            <svg
              viewBox="0 0 320 92"
              width="100%"
              preserveAspectRatio="xMidYMid meet"
              role="img"
              aria-label="Arco de energia por faixa"
            >
              <line
                :for={y <- [12, 47, 82]}
                x1="10"
                x2="310"
                y1={y}
                y2={y}
                class="stroke-white/10"
                stroke-dasharray="2 3"
              />
              <polyline
                points={arc_poly(@energy_pts)}
                fill="none"
                class="stroke-primary-deep"
                stroke-width="1.5"
                stroke-linejoin="round"
              />
              <circle :for={d <- @energy_pts} cx={d.x} cy={d.y} r="2.4" class={arc_color(d.role)}>
                <title>{d.label}</title>
              </circle>
            </svg>
          </div>
          <div>
            <div class="flex items-baseline justify-between gap-2 text-caption text-ink-muted">
              <span>Andamento</span>
              <span data-arc-scale="bpm" class="font-mono tabular-nums">{@bpm_scale}</span>
            </div>
            <svg
              viewBox="0 0 320 92"
              width="100%"
              preserveAspectRatio="xMidYMid meet"
              role="img"
              aria-label="BPM por faixa"
            >
              <line
                :for={y <- [12, 47, 82]}
                x1="10"
                x2="310"
                y1={y}
                y2={y}
                class="stroke-white/10"
                stroke-dasharray="2 3"
              />
              <polyline
                :for={path <- @bpm_paths}
                :if={length(path) > 1}
                points={arc_poly(path)}
                fill="none"
                class="stroke-green"
                stroke-width="1.5"
                stroke-linejoin="round"
              />
              <circle :for={d <- @bpm_pts} cx={d.x} cy={d.y} r="2.4" class={arc_color(d.role)}>
                <title>{d.label}</title>
              </circle>
            </svg>
            <p :if={@bpm_missing > 0} data-arc-missing-bpm class="text-caption text-ink-muted">
              <span class="font-mono tabular-nums">{@bpm_missing}</span> sem BPM
            </p>
          </div>
        </div>
        <div class="mt-1 flex items-center justify-between gap-2 text-caption text-ink-faint">
          <span>Início</span>
          <span class="font-mono tabular-nums">{@n} faixas</span>
          <span>Fim</span>
        </div>
      </div>
    </details>
    """
  end

  defp arc_energy_pts(series, n) do
    series
    |> Enum.with_index()
    |> Enum.map(fn {p, i} ->
      %{
        x: arc_px(i, n),
        y: Float.round(82.0 - arc_clamp(p.energy) * 70.0, 1),
        role: p.role,
        label: "#{arc_role(p.role)} · energia #{round(p.energy * 100)}%"
      }
    end)
  end

  defp arc_bpm_paths(series, n, bmin, bmax) do
    series
    |> Enum.with_index()
    |> Enum.map(fn
      {%{bpm: bpm} = p, i} when is_number(bpm) ->
        %{
          x: arc_px(i, n),
          y: Float.round(82.0 - arc_norm(bpm, bmin, bmax) * 70.0, 1),
          role: p.role,
          label: "#{round(bpm)} BPM"
        }

      _ ->
        nil
    end)
    |> Enum.chunk_by(&is_nil/1)
    |> Enum.reject(&is_nil(hd(&1)))
  end

  defp arc_bpm_scale([], _bmin, _bmax), do: "Sem BPM"
  defp arc_bpm_scale(_bpms, bpm, bpm), do: "#{round(bpm)} BPM"
  defp arc_bpm_scale(_bpms, bmin, bmax), do: "#{round(bmin)}–#{round(bmax)} BPM"

  defp arc_px(_i, n) when n <= 1, do: 160.0
  defp arc_px(i, n), do: Float.round(10.0 + i / (n - 1) * 300.0, 1)

  defp arc_norm(bpm, bmin, bmax) when is_number(bpm) and bmax > bmin,
    do: arc_clamp((bpm - bmin) / (bmax - bmin))

  defp arc_norm(_bpm, _bmin, _bmax), do: 0.5

  defp arc_clamp(v) when v < 0.0, do: 0.0
  defp arc_clamp(v) when v > 1.0, do: 1.0
  defp arc_clamp(v), do: v

  defp arc_poly(pts), do: Enum.map_join(pts, " ", &"#{&1.x},#{&1.y}")

  # The arc's semantics in palette tokens, as `fill-*` utilities: the hand-written
  # hexes were exactly `primary-deep`, `green` and `ink-faint`.
  defp arc_color("pico"), do: "fill-primary-deep"
  defp arc_color("respiro"), do: "fill-green"
  defp arc_color(_), do: "fill-ink-faint"

  defp arc_role("pico"), do: "Pico"
  defp arc_role("respiro"), do: "Respiro"
  defp arc_role("abertura"), do: "Abertura"
  defp arc_role("queda"), do: "Queda"
  defp arc_role(_), do: "Faixa"

  attr :active, :string, default: nil
  attr :set_id, :string, required: true

  defp section_fill(assigns) do
    ~H"""
    <form
      id="section-fill"
      phx-change="set_section"
      phx-submit="fill"
      class="space-y-2 p-4"
    >
      <input type="hidden" name="set_id" value={@set_id} />
      <div class="flex flex-wrap items-end gap-2">
        <label class="min-w-0 flex-[1_1_12rem] space-y-1">
          <span class="block text-caption font-semibold text-ink-faint">Seção</span>
          <select name="role" aria-label="Seção a preencher" class={plan_input()}>
            <option value="" selected={is_nil(@active)}>Automático (harmonia + estilo)</option>
            <option :for={s <- Mixing.sections()} value={s.key} selected={s.key == @active}>
              {s.label}
            </option>
          </select>
        </label>
        <label class="w-16 shrink-0 space-y-1">
          <span class="block text-caption font-semibold text-ink-faint">Faixas</span>
          <input
            type="number"
            name="count"
            value="4"
            min="1"
            max="20"
            aria-label="Quantas faixas preencher"
            class={plan_input()}
          />
        </label>
        <button class="booth-feedback booth-press shrink-0 rounded-md bg-primary-deep px-3 py-1.5 text-body-sm font-semibold text-white">
          Preencher
        </button>
      </div>
      <p class="text-caption text-ink-faint">
        Adiciona a quantidade escolhida de faixas com a intensidade da seção.
      </p>
    </form>
    """
  end

  @fader_dims [:style, :harmony, :bpm, :intensity, :rating]

  attr :weights, :map, required: true
  attr :filters, :map, required: true
  attr :folders, :list, required: true
  attr :nonce, :integer, default: 0

  defp console_body(assigns) do
    assigns = assign(assigns, :dims, @fader_dims)

    ~H"""
    <div>
      <div class="flex flex-wrap items-start justify-center gap-x-2 gap-y-4 px-3 py-3 @min-[22rem]:justify-between">
        <.fader
          :for={dim <- @dims}
          dim={dim}
          label={fader_label(dim)}
          value={@weights[dim]}
          nonce={@nonce}
        />
      </div>

      <div class="flex flex-wrap items-center gap-x-4 gap-y-2.5 border-t border-white/6 px-4 py-3">
        <button
          phx-click="toggle_harmonic"
          aria-pressed={to_string(@filters.harmonic_only)}
          class={[
            "booth-feedback inline-flex items-center gap-1.5 rounded-md px-2.5 py-1.5 text-[12px] font-semibold",
            @filters.harmonic_only && "bg-info/15 text-info border border-info/40",
            !@filters.harmonic_only &&
              "border border-white/8 text-ink-muted hover:text-ink"
          ]}
        >
          <span
            class={[
              "size-3.5",
              if(@filters.harmonic_only, do: "hero-lock-closed", else: "hero-lock-open")
            ]}
            aria-hidden="true"
          /> Travar tom
        </button>

        <form
          id="console-filters"
          phx-change="set_filters"
          class="flex flex-wrap items-center gap-2"
        >
          <label class="flex items-center gap-1.5 text-caption text-ink-muted">
            BPM
            <input
              type="number"
              name="bpm_min"
              value={@filters.bpm_min && round(@filters.bpm_min)}
              min="0"
              placeholder="min"
              phx-debounce="300"
              aria-label="BPM mínimo dos candidatos"
              class="w-16 rounded-md border border-white/8 bg-input px-2 py-1 font-mono text-body-sm focus:border-primary/50 focus:outline-none"
            />
            <span class="text-ink-faint">–</span>
            <input
              type="number"
              name="bpm_max"
              value={@filters.bpm_max && round(@filters.bpm_max)}
              min="0"
              placeholder="max"
              phx-debounce="300"
              aria-label="BPM máximo dos candidatos"
              class="w-16 rounded-md border border-white/8 bg-input px-2 py-1 font-mono text-body-sm focus:border-primary/50 focus:outline-none"
            />
          </label>
          <label class="flex items-center gap-1.5 text-caption text-ink-muted">
            Nota mín.
            <input
              type="number"
              name="min_rating"
              value={@filters.min_rating}
              min="0"
              max="10"
              placeholder="0"
              phx-debounce="300"
              class="w-14 rounded-md border border-white/8 bg-input px-2 py-1 font-mono text-body-sm focus:border-primary/50 focus:outline-none"
            />
          </label>
        </form>

        <div class="flex flex-wrap items-center gap-1.5">
          <span class="text-caption text-ink-faint">Excluir estilos:</span>
          <button
            :for={f <- @folders}
            phx-click="toggle_exclude_style"
            phx-value-key={f.key}
            aria-pressed={to_string(f.key in @filters.exclude_styles)}
            class={[
              "booth-feedback inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[11px] font-semibold",
              f.key in @filters.exclude_styles && "bg-coral/15 text-coral border border-coral/40",
              f.key not in @filters.exclude_styles &&
                "border border-white/8 text-ink-muted hover:text-ink"
            ]}
          >
            <span
              :if={f.key in @filters.exclude_styles}
              class="hero-x-mark-mini size-3"
              aria-hidden="true"
            /> {f.display_name}
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr :track, :map, required: true
  attr :ambiguous_ids, :any, required: true

  defp recording_path(assigns) do
    ~H"""
    <p
      :if={MapSet.member?(@ambiguous_ids, @track.id)}
      class="recording-path mt-0.5 break-words font-mono text-caption text-ink-muted [overflow-wrap:anywhere]"
    >
      {@track.rel_path}
    </p>
    """
  end

  defp recording_label(track, ambiguous_ids) do
    if MapSet.member?(ambiguous_ids, track.id),
      do: "#{title(track)} — #{track.rel_path}",
      else: title(track)
  end

  attr :candidates, :list, required: true
  attr :ambiguous_ids, :any, required: true
  attr :set_id, :string, required: true
  attr :weights, :map, required: true
  attr :empty?, :boolean, required: true
  attr :section, :string, default: nil
  attr :playing_id, :string, default: nil

  defp candidate_list(assigns) do
    assigns = assign(assigns, :header, candidate_header(assigns.empty?, assigns.section))

    ~H"""
    <div class="p-4">
      <p class="mb-2 text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
        {@header}
      </p>
      <div :if={@candidates != []} class="space-y-1">
        <div
          :for={c <- @candidates}
          id={"set-candidate-#{c.track.id}"}
          class={[
            "grid grid-cols-[auto_auto_minmax(0,1fr)] items-center gap-x-2 gap-y-1.5 rounded-lg border px-2.5 py-2",
            (c.track.id == @playing_id && "border-primary/40 bg-primary/15") || "border-white/6"
          ]}
        >
          <.play_button
            src={~p"/audio/#{c.track.id}"}
            track_id={c.track.id}
            preview={true}
            size={28}
            playing?={c.track.id == @playing_id}
          />
          <.cover src={cover_src(c.track)} artist={c.track.tag_artist} size={30} />
          <div class="min-w-0">
            <.link
              navigate={track_detail_path(c.track.id, @set_id)}
              class="block break-words text-body-sm font-medium text-ink hover:text-primary hover:underline [overflow-wrap:anywhere]"
            >
              {title(c.track)}
            </.link>
            <p class="break-words text-caption text-ink-muted">{c.track.tag_artist || "—"}</p>
            <.recording_path track={c.track} ambiguous_ids={@ambiguous_ids} />
            <.composition_bar breakdown={c.breakdown} weights={@weights} />
          </div>
          <div class="col-span-3 flex flex-wrap items-center gap-2 border-t border-white/6 pt-1.5">
            <.folder_badge :if={c.track.genre_folder} folder={c.track.genre_folder} />
            <span
              class="font-mono text-body-sm font-semibold text-ink-secondary"
              title="Pontuação de compatibilidade"
            >
              {round(c.score)}
            </span>
            <.camelot_seal value={c.camelot} />
            <span class="font-mono text-body-sm text-primary">{round(c.bpm || 0)}
            <span class="sr-only">BPM</span></span>
            <button
              phx-click="append"
              phx-value-set_id={@set_id}
              phx-value-track={c.track.id}
              aria-label={"Adicionar #{recording_label(c.track, @ambiguous_ids)}"}
              class="ml-auto shrink-0 rounded-md bg-primary/15 px-2.5 py-1 text-[12px] font-semibold text-primary hover:bg-primary/25"
            >
              Adicionar
            </button>
          </div>
        </div>
      </div>
      <p :if={@candidates == [] and @empty?} class="text-body-sm text-ink-faint">
        Sem candidatos — comece pela busca abaixo.
      </p>
      <p :if={@candidates == [] and not @empty?} class="text-body-sm text-ink-faint">
        Nenhum candidato com esses filtros — afrouxe os filtros.
      </p>
    </div>
    """
  end

  attr :query, :string, required: true
  attr :focus?, :boolean, default: false
  attr :ambiguous_ids, :any, required: true
  attr :set_id, :string, required: true
  attr :results, :list, required: true
  attr :positions, :map, required: true
  attr :playing_id, :string, default: nil
  attr :replacing, :any, default: nil

  defp search_box(assigns) do
    ~H"""
    <div class="p-4">
      <div
        :if={@replacing}
        id="set-replacing"
        role="status"
        class="mb-3 flex items-start justify-between gap-2 rounded-md border border-amber/30 bg-amber/10 px-2 py-1.5 text-body-sm text-ink-secondary"
      >
        <span class="min-w-0 [overflow-wrap:anywhere]">
          Trocando a gravação da posição
          <span class="font-mono tabular-nums">{@replacing.position}</span>
          · {title(@replacing.track)}. A escolhida entra no mesmo lugar, com a mesma seção e passagem.
        </span>
        <button
          type="button"
          phx-click="replace_cancel"
          class="booth-feedback shrink-0 rounded-sm font-semibold text-primary-soft underline"
        >
          Cancelar
        </button>
      </div>
      <form id="track-search" phx-change="search" phx-submit="search">
        <label for="track-search-input" class="mb-2 block text-body-sm text-ink-secondary">
          Título ou artista
        </label>
        <div class="flex items-center gap-2">
          <input
            id="track-search-input"
            phx-hook=".SetSearchInput"
            type="search"
            phx-mounted={if @focus?, do: JS.focus()}
            name="q"
            value={@query}
            phx-debounce="250"
            placeholder="Buscar faixa por título ou artista…"
            aria-label="Buscar faixa por título ou artista"
            aria-describedby={
              if(String.trim(@query) == "",
                do: "set-search-hint",
                else: @results == [] && "set-search-empty"
              )
            }
            class="min-w-0 flex-1 rounded-md border border-white/8 bg-input px-3 py-2 text-body focus:border-primary/50 focus:outline-none"
          />
          <button
            :if={@query != ""}
            id="set-search-clear"
            type="button"
            aria-label="Limpar busca de faixas"
            phx-click={
              JS.push("search", value: %{q: ""})
              |> JS.dispatch("beatgrid:clear-set-search", to: "#track-search-input")
              |> JS.focus(to: "#track-search-input")
            }
            class="booth-feedback booth-press inline-flex min-h-8 shrink-0 items-center rounded-sm px-1 text-body-sm text-ink-secondary hover:text-ink"
          >Limpar</button>
        </div>
      </form>
      <p :if={String.trim(@query) == ""} id="set-search-hint" class="mt-2 text-body-sm text-ink-muted">
        Digite parte do título ou do artista. Ouça a prévia antes de adicionar ao set.
      </p>
      <p
        :if={@results == [] and String.trim(@query) != ""}
        id="set-search-empty"
        role="status"
        class="mt-2 text-body-sm text-ink-muted"
      >
        Nenhuma faixa encontrada. Tente outro título ou artista, ou limpe a busca.
      </p>
      <div :if={@results != []} id="search-results" class="mt-2 space-y-1">
        <div
          :for={t <- @results}
          id={"set-search-#{t.id}"}
          class="grid grid-cols-[auto_auto_minmax(0,1fr)] items-center gap-x-2 gap-y-1.5 rounded-lg px-2 py-1.5 hover:bg-surface-2"
        >
          <.play_button
            src={~p"/audio/#{t.id}"}
            track_id={t.id}
            preview={true}
            size={28}
            playing?={t.id == @playing_id}
          />
          <.cover src={cover_src(t)} artist={t.tag_artist} size={30} />
          <div class="min-w-0">
            <.link
              navigate={track_detail_path(t.id, @set_id)}
              class="block break-words text-body-sm font-medium text-ink hover:text-primary hover:underline [overflow-wrap:anywhere]"
            >
              {title(t)}
            </.link>
            <p class="break-words text-caption text-ink-muted">{t.tag_artist || "—"}</p>
            <.recording_path track={t} ambiguous_ids={@ambiguous_ids} />
          </div>
          <div class="col-span-3 flex flex-wrap items-center gap-2 border-t border-white/6 pt-1.5">
            <.camelot_seal value={camelot(t)} />
            <% position = @positions[t.id] %>
            <button
              id={"set-search-action-#{t.id}"}
              type="button"
              phx-click={
                cond do
                  position ->
                    JS.dispatch("beatgrid:locate-set-position", to: "#set-position-#{t.id}")

                  @replacing ->
                    "replace"

                  true ->
                    "append"
                end
              }
              phx-value-set_id={@set_id}
              phx-value-track={t.id}
              aria-controls={position && "set-position-#{t.id}"}
              aria-label={
                cond do
                  position ->
                    "Ver no set, posição #{position}, #{recording_label(t, @ambiguous_ids)}"

                  @replacing ->
                    "Trocar por #{recording_label(t, @ambiguous_ids)}"

                  true ->
                    "Adicionar #{recording_label(t, @ambiguous_ids)}"
                end
              }
              class={[
                "booth-feedback ml-auto inline-flex min-h-7 shrink-0 items-center gap-1.5 rounded-md px-2.5 py-1 text-body font-semibold",
                if(position,
                  do: "bg-white/5 text-ink-secondary hover:bg-white/10",
                  else: "bg-primary/15 text-primary hover:bg-primary/25"
                )
              ]}
            >
              <%= if position do %>
                <span class="hero-check-mini size-3" aria-hidden="true" />
                <span class="text-ink-muted">Ver no set</span>
                <span class="font-mono tabular-nums">{position}</span>
              <% else %>
                {if @replacing, do: "Trocar por esta", else: "Adicionar"}
              <% end %>
            </button>
          </div>
        </div>
      </div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".SetSearchInput">
      export default {
        mounted() {
          // LiveView preserves the value of focused inputs during a patch.
          // Clear the field before returning focus to it.
          this.clearSearch = () => { this.el.value = "" }
          this.el.addEventListener("beatgrid:clear-set-search", this.clearSearch)
        },
        destroyed() {
          this.el.removeEventListener("beatgrid:clear-set-search", this.clearSearch)
        },
      }
    </script>
    """
  end

  attr :folders, :list, required: true

  defp criteria_modal(assigns) do
    ~H"""
    <div
      id="set-criteria-overlay"
      data-dismiss={JS.push("hide_criteria") |> JS.focus(to: "#open-set-criteria")}
      phx-window-keydown={JS.exec("data-dismiss")}
      phx-key="Escape"
      class="fixed inset-0 z-50 flex items-center justify-center p-4"
    >
      <div
        class="absolute inset-0 bg-black/60"
        phx-click={JS.exec("data-dismiss", to: "#set-criteria-overlay")}
      >
      </div>
      <.focus_wrap
        id="set-criteria"
        role="dialog"
        aria-modal="true"
        aria-labelledby="set-criteria-title"
        phx-mounted={JS.focus(to: "#close-set-criteria")}
        class="relative max-h-[85vh] w-full max-w-2xl overflow-y-auto rounded-xl border border-white/10 bg-surface p-5"
      >
        <div class="booth-sheet">
          <div class="mb-4 flex items-center justify-between">
            <h2 id="set-criteria-title" class="text-heading font-semibold">Critérios de montagem</h2>
            <button
              id="close-set-criteria"
              phx-click={JS.exec("data-dismiss", to: "#set-criteria-overlay")}
              aria-label="Fechar critérios"
              class="inline-grid size-8 place-items-center rounded-md text-ink-muted hover:text-ink"
            ><span class="hero-x-mark size-4" aria-hidden="true"></span></button>
          </div>
          <p class="mb-1 text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
            Seções (arco de energia)
          </p>
          <div class="mb-4 space-y-1">
            <div
              :for={s <- Mixing.sections()}
              class="grid grid-cols-[5rem_minmax(0,1fr)_2.5rem] items-center gap-2 rounded-lg bg-base px-2.5 py-1.5 sm:grid-cols-[5rem_minmax(0,1fr)_2.5rem_12rem]"
            >
              <span class="text-body-sm font-semibold text-primary">{s.label}</span>
              <div class="h-1.5 rounded-full bg-white/5">
                <div
                  class="h-full rounded-full bg-green"
                  style={"width:#{round(s.target_intensity * 100)}%"}
                >
                </div>
              </div>
              <span class="text-right font-mono text-caption tabular-nums text-ink-muted">
                {round(s.target_intensity * 100)}%
              </span>
              <span class="hidden text-caption text-ink-faint sm:inline">{s.hint}</span>
            </div>
          </div>

          <h3
            id="set-affinity-heading"
            class="mb-1 text-[10px] font-semibold uppercase tracking-wider text-ink-faint"
          >
            Afinidade de estilos
          </h3>
          <div
            id="set-affinity-scroll"
            role="region"
            aria-labelledby="set-affinity-heading"
            tabindex="0"
            class="overflow-x-auto rounded-sm"
          >
            <table class="min-w-full border-collapse text-[11px]">
              <thead>
                <tr>
                  <th scope="col" class="p-1"><span class="sr-only">Estilo de origem</span></th>
                  <th
                    :for={c <- @folders}
                    scope="col"
                    aria-label={c.display_name}
                    title={c.display_name}
                    class="p-1 text-ink-faint"
                  >
                    {short(c.display_name)}
                  </th>
                </tr>
              </thead>
              <tbody>
                <tr :for={r <- @folders}>
                  <th scope="row" class="whitespace-nowrap p-1 text-right font-normal text-ink-muted">
                    {r.display_name}
                  </th>
                  <td
                    :for={c <- @folders}
                    class="p-1 text-center"
                    title={"#{r.display_name} × #{c.display_name}"}
                  >
                    <.affinity_mark tier={StyleAffinity.tier(r.key, c.key)} />
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
          <div class="mt-2 flex flex-wrap gap-x-3 gap-y-1">
            <.affinity_mark :for={tier <- [:combina, :cuidado, :evitar]} tier={tier} legend?={true} />
          </div>
        </div>
      </.focus_wrap>
    </div>
    """
  end

  attr :tier, :atom, required: true
  attr :legend?, :boolean, default: false

  defp affinity_mark(assigns) do
    {icon, tone, label} = affinity(assigns.tier)
    assigns = assign(assigns, icon: icon, tone: tone, label: label)

    ~H"""
    <span class="inline-flex items-center gap-1 text-caption text-ink-secondary">
      <span class={[@icon, @tone, "size-3.5 shrink-0"]} aria-hidden="true" />
      <span class={!@legend? && "sr-only"}>{@label}</span>
    </span>
    """
  end

  attr :toast, :any, required: true

  defp toast(assigns) do
    ~H"""
    <div class={[
      "mt-4 flex items-center justify-between gap-3 rounded-lg border px-3 py-2.5",
      if(match?({:ok, _, _}, @toast),
        do: "border-green/30 bg-green/10",
        else: "border-coral/35 bg-coral/10"
      )
    ]}>
      <p
        role={if(match?({:ok, _, _}, @toast), do: "status", else: "alert")}
        class="min-w-0 text-body-sm text-ink [overflow-wrap:anywhere]"
      >
        {toast_message(@toast)}
      </p>
      <button
        phx-click="dismiss_toast"
        aria-label="Fechar aviso"
        class="grid size-8 shrink-0 place-items-center rounded-md text-ink-muted hover:text-ink"
      ><span class="hero-x-mark size-4" aria-hidden="true" /></button>
    </div>
    """
  end

  defp toast_message({:ok, rel, %{skipped: skipped, uses_file_uri?: uses_file_uri?}}) do
    message = toast_message({:ok, rel, skipped})

    if uses_file_uri?,
      do:
        message <>
          ". Para tocar faixas com quebra de linha no caminho, use um player que abra links locais, como o VLC.",
      else: message
  end

  defp toast_message({:ok, rel, 0}), do: "Set exportado para #{rel}"

  defp toast_message({:ok, rel, 1}),
    do: "Set exportado para #{rel} · 1 faixa ausente ficou de fora"

  defp toast_message({:ok, rel, skipped}),
    do: "Set exportado para #{rel} · #{skipped} faixas ausentes ficaram de fora"

  defp toast_message({:error, _}), do: "Falha ao exportar o set."
end
