defmodule BeatgridWeb.LibraryLive do
  @moduledoc "Biblioteca — the filterable track table."
  use BeatgridWeb, :live_view
  alias BeatgridWeb.RecordOpening

  import BeatgridWeb.UI
  import BeatgridWeb.UI.Format, only: [key_relation: 2, signed_tempo: 1]

  alias Beatgrid.Analysis
  alias Beatgrid.Library
  alias Beatgrid.Library.{GenreFolders, Health, NameSync, TempoReference, Tracks}
  alias Beatgrid.Loudness
  alias Beatgrid.Markers
  alias Beatgrid.Operations
  alias Beatgrid.Organization
  alias Beatgrid.Playback
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Rescue
  alias Beatgrid.Review
  alias Beatgrid.Sets
  alias Beatgrid.Soundcharts.Camelot
  alias Beatgrid.VocalReview
  alias Beatgrid.Workers.{MoveBatchWorker, ReviewApplyWorker, UndoBatchWorker}
  alias BeatgridWeb.LibraryNavigation

  # "Parecidas" widens the energy window by ±this many points (0–100) around the
  # reference track's effective energy.
  @energy_window 12

  @confidences [{"alta", :high}, {"média", :medium}, {"baixa", :low}]

  # Batch fixes: what the button says, and what the queued notice calls the work.
  @fixes [
    {"gain", "Aplicar ganho", "Ganho"},
    {"lyrics", "Transcrever letra", "Transcrição de letra"},
    {"markers", "Detectar marcadores", "Detecção de marcadores"},
    {"analysis", "Reanalisar BPM e tom", "Análise de BPM e tom"},
    {"integrity", "Conferir arquivo", "Conferência de arquivo"}
  ]
  @fix_actions Enum.map(@fixes, &elem(&1, 0))

  # Rows loaded per DB page; the rest stream in on scroll (no load-everything query).
  @per_page 100

  # Camelot wheel geometry, computed once. Two concentric rings (A inner / B outer),
  # 12 wedges each, number `n` centered at `n*30°` clockwise from the top.
  @wheel_cx 140
  @wheel_cy 140

  @impl true
  def mount(%{"importar" => "1"}, _session, socket),
    do: {:ok, redirect(socket, to: ~p"/importados?origem=local")}

  def mount(_params, _session, socket) do
    if connected?(socket) do
      Library.subscribe_import()
      Tracks.subscribe_ratings()
      Operations.subscribe()
      Playback.subscribe()
      Review.subscribe()
    end

    np = Playback.now_playing()

    {:ok,
     socket
     |> assign(
       page_title: "Biblioteca",
       folders: GenreFolders.list(),
       filters: %{},
       library_path: "/",
       library_location: "/",
       previous_version: 0,
       filters_open?: false,
       desktop_filters_open?: true,
       filter_section: "collection",
       sort: {:artist, :asc},
       selected: MapSet.new(),
       selection_health: %{},
       quarantine_confirm: nil,
       row_menu: nil,
       folder_menu: nil,
       tag_menu: nil,
       health: %{},
       health_counts: nil,
       health_scope: %{},
       reference: nil,
       seams: %{},
       open_seam: nil,
       suggestions: %{},
       job_toast: nil,
       set_toast: nil,
       sets: [],
       tom_wheel_open: false,
       move_toast: nil,
       playing_track_id: np.track_id,
       all_tags: Tracks.all_tags()
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    filters = LibraryNavigation.filters(params)
    sort = LibraryNavigation.sort(params)
    focus = LibraryNavigation.focus(params)
    section = LibraryNavigation.view(params)
    path = LibraryNavigation.path(filters, sort, nil, section)
    location = if focus, do: LibraryNavigation.focus_path(path, focus), else: path

    # A presentation-only patch keeps streamed pages, their selection and the scroll position.
    view_only? =
      section != socket.assigns.filter_section and is_nil(filters[:ref]) and
        match?(%{filters: ^filters, sort: ^sort, return_focus: ^focus}, socket.assigns)

    # The reference belongs to Mixagem; back in Acervo it lets the whole list go.
    reference = if section == "mix", do: load_reference(filters[:ref])

    socket =
      assign(socket,
        filters: filters,
        reference: reference,
        open_seam: nil,
        sort: sort,
        filter_section: section,
        library_path: path,
        library_location: location
      )

    socket = if socket.assigns.health_counts, do: socket, else: refresh_counts(socket)
    {:noreply, if(view_only?, do: socket, else: load_tracks(socket, focus))}
  end

  @impl true
  def handle_event("toggle_genre", %{"key" => key}, socket) do
    {:noreply,
     socket
     |> update_filter(:genre_folder, toggle(socket.assigns.filters[:genre_folder], key))
     |> patch_library()}
  end

  def handle_event("toggle_confidence", %{"level" => level}, socket) do
    {:noreply,
     socket
     |> update_filter(:confidence, toggle(socket.assigns.filters[:confidence], level))
     |> patch_library()}
  end

  def handle_event("toggle_unclassified", _params, socket) do
    {:noreply,
     socket
     |> update_filter(:unclassified, toggle(socket.assigns.filters[:unclassified], true))
     |> patch_library()}
  end

  def handle_event("toggle_problem", %{"problem" => problem}, socket) do
    {:noreply,
     socket
     |> update_filter(:problema, toggle(socket.assigns.filters[:problema], problem))
     |> patch_library()}
  end

  def handle_event("toggle_tag", %{"tag" => tag}, socket) do
    {:noreply,
     socket
     |> update_filter(:tag, toggle(socket.assigns.filters[:tag], tag))
     |> patch_library()}
  end

  # Clicking a column header sorts by that field — toggling asc/desc when it's
  # already the active field, otherwise starting ascending. `by` is
  # client-supplied, so it's whitelisted before touching atoms.
  def handle_event("sort", %{"by" => by}, socket) do
    case LibraryNavigation.sort_field(by) do
      nil ->
        {:noreply, socket}

      field ->
        {cur_field, cur_dir} = socket.assigns.sort
        dir = if cur_field == field, do: flip_dir(cur_dir), else: :asc
        {:noreply, socket |> assign(sort: {field, dir}) |> patch_library()}
    end
  end

  def handle_event("sort", _params, socket), do: {:noreply, socket}

  def handle_event("filter", params, socket) do
    filters =
      for key <- ~w(search rating_min rating_max bpm_min bpm_max energy_min energy_max)a,
          {:ok, value} <- [Map.fetch(params, Atom.to_string(key))],
          reduce: socket.assigns.filters do
        current -> put_filter(current, key, value)
      end

    {:noreply, socket |> assign(filters: filters) |> patch_library()}
  end

  def handle_event("remove_filter", %{"filter" => group}, socket) do
    case Enum.find(active_filter_items(socket.assigns.filters, socket.assigns.folders), fn
           {key, _, _} -> key == group
         end) do
      {_, keys, _} ->
        {:noreply, socket |> update(:filters, &Map.drop(&1, keys)) |> patch_library()}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("toggle_library_filters", _params, socket) do
    {:noreply,
     assign(socket, filters_open?: not socket.assigns.filters_open?, tom_wheel_open: false)}
  end

  def handle_event("toggle_desktop_filters", _params, socket) do
    {:noreply,
     assign(socket,
       desktop_filters_open?: not socket.assigns.desktop_filters_open?,
       tom_wheel_open: false
     )}
  end

  def handle_event("switch_filter_section", %{"section" => section}, socket)
      when section in ["collection", "mix"] and section != socket.assigns.filter_section do
    %{filters: filters, sort: sort, return_focus: focus} = socket.assigns
    to = LibraryNavigation.path(filters, sort, focus, section)

    {:noreply,
     socket
     |> assign(tom_wheel_open: false, row_menu: nil, folder_menu: nil, tag_menu: nil)
     |> push_patch(to: to, replace: true)}
  end

  def handle_event("switch_filter_section", _params, socket), do: {:noreply, socket}

  def handle_event("toggle_tom_wheel", _params, socket),
    do: {:noreply, assign(socket, tom_wheel_open: not socket.assigns.tom_wheel_open)}

  def handle_event("close_tom_wheel", _params, socket),
    do: {:noreply, assign(socket, tom_wheel_open: false)}

  # A wedge toggles. The native picker reports an absolute selection, including
  # a repeated value after a LiveView form recovery.
  def handle_event("set_camelot", %{"code" => code}, socket) do
    change_key_filter(socket, toggle(socket.assigns.filters[:camelot], code))
  end

  def handle_event("choose_camelot", %{"code" => code}, socket),
    do: change_key_filter(socket, code)

  def handle_event("toggle_camelot_compatible", _params, socket) do
    value = if socket.assigns.filters[:camelot_compatible] == true, do: nil, else: true
    {:noreply, socket |> update_filter(:camelot_compatible, value) |> patch_library()}
  end

  def handle_event("clear_filters", _params, socket) do
    {:noreply, socket |> assign(filters: %{}) |> patch_library()}
  end

  def handle_event("toggle_gold_filter", _params, socket) do
    current = socket.assigns.filters[:gold]

    {:noreply,
     socket |> update_filter(:gold, if(current, do: nil, else: true)) |> patch_library()}
  end

  # --- per-row ⋯ menu ---

  def handle_event("row_menu_toggle", %{"id" => id}, socket) do
    {:noreply,
     assign(socket,
       row_menu: toggle(socket.assigns.row_menu, id),
       folder_menu: nil,
       tag_menu: nil
     )}
  end

  # The Nota cell opens the same menu, whose score takes the focus.
  def handle_event("rating_open", %{"id" => id}, socket),
    do: handle_event("row_menu_toggle", %{"id" => id}, socket)

  def handle_event(
        "rate_track",
        %{"track_id" => id, "n" => value},
        %{assigns: %{row_menu: id}} = socket
      ),
      do: {:noreply, rate_loaded(socket, id, value)}

  def handle_event("rate_track", _params, socket), do: {:noreply, socket}

  # The row under the keyboard cursor: one key, one score.
  def handle_event("rate_key", %{"id" => id, "n" => value}, socket),
    do: {:noreply, rate_loaded(socket, id, value)}

  # --- marking a row in place: Ouro and tags ---

  def handle_event("set_gold", %{"id" => id, "gold" => value}, socket)
      when value in ["true", "false"] do
    {:noreply, mark(socket, id, &Tracks.update(&1, %{gold_manual: value == "true"}))}
  end

  # A candidate is confirmed; any other state flips the way the track page does.
  def handle_event("toggle_gold", %{"id" => id}, socket) do
    {:noreply,
     mark(socket, id, fn track ->
       case Library.gold(track) do
         {true, :raro_candidato} -> Tracks.update(track, %{gold_manual: true})
         _other -> Library.toggle_gold(track)
       end
     end)}
  end

  def handle_event("tag_menu_toggle", %{"id" => id}, socket) do
    {:noreply,
     assign(socket,
       tag_menu: toggle(socket.assigns.tag_menu, id),
       row_menu: nil,
       folder_menu: nil
     )}
  end

  def handle_event("close_tag_menu", _params, socket),
    do: {:noreply, assign(socket, tag_menu: nil)}

  def handle_event("add_tag", %{"track_id" => id, "tag" => tag}, socket) do
    case String.trim(tag) do
      "" -> {:noreply, socket}
      tag -> {:noreply, socket |> assign(tag_menu: nil) |> retag(id, &Enum.uniq(&1 ++ [tag]))}
    end
  end

  def handle_event("remove_tag", %{"track_id" => id, "tag" => tag}, socket),
    do: {:noreply, retag(socket, id, &(&1 -- [tag]))}

  def handle_event("toggle_defect", %{"id" => id}, socket),
    do: {:noreply, mark(socket, id, &Tracks.toggle_defect/1)}

  # --- a pending suggestion decided on its row (same apply path as Revisão) ---

  def handle_event("accept_suggestion", %{"id" => id}, socket) do
    case visible_suggestion(socket, id) do
      nil -> {:noreply, socket}
      suggestion -> {:noreply, apply_suggestions(socket, [suggestion.id])}
    end
  end

  def handle_event("reject_suggestion", %{"id" => id}, socket) do
    case visible_suggestion(socket, id) do
      nil ->
        {:noreply, socket}

      suggestion ->
        {:ok, _rejected} = Review.reject(suggestion)
        {:noreply, socket |> refresh_counts() |> refresh_scope() |> refresh_rating_window()}
    end
  end

  def handle_event("accept_filtered_suggestions", _params, socket) do
    waiting = pending_suggestions(Tracks.library_ids(base_filters(socket)))

    ids =
      case socket.assigns.filters[:problema] do
        "move_pending" -> Enum.map(waiting.moves, & &1.id)
        "rename_pending" -> Enum.map(waiting.renames, & &1.id)
        _other -> []
      end

    {:noreply, apply_suggestions(socket, ids)}
  end

  def handle_event("close_row_menu", _params, socket),
    do: {:noreply, assign(socket, row_menu: nil)}

  # The inline folder picker on the "Pasta" column — opening it closes the ⋯ menu
  # so only one popover is ever open. It reuses `move_track` to do the move.
  def handle_event("folder_menu_toggle", %{"id" => id}, socket) do
    {:noreply,
     assign(socket,
       folder_menu: toggle(socket.assigns.folder_menu, id),
       row_menu: nil,
       tag_menu: nil
     )}
  end

  def handle_event("close_folder_menu", _params, socket),
    do: {:noreply, assign(socket, folder_menu: nil)}

  def handle_event("move_track", %{"track_id" => id, "to" => folder_key}, socket) do
    socket = assign(socket, row_menu: nil, folder_menu: nil)
    suggestion = get_in(socket.assigns.suggestions, [id, :move])
    known? = Enum.any?(socket.assigns.folders, &(&1.key == folder_key))

    case Tracks.get(id) do
      nil ->
        {:noreply, socket}

      # "Outra…": the suggestion takes the chosen folder and goes through the apply.
      track when not is_nil(suggestion) and known? and track.genre_folder != folder_key ->
        {:ok, edited} = Review.edit(suggestion, folder_key)
        {:noreply, apply_suggestions(socket, [edited.id])}

      track ->
        {:noreply, move_now(socket, track, folder_key)}
    end
  end

  # "Parecidas": reuse the screen by pre-filling filters around the track —
  # compatible key, an energy window, and the same folder.
  def handle_event("similar_to", %{"track_id" => id}, socket) do
    socket = assign(socket, row_menu: nil)

    with track when not is_nil(track) <- Enum.find(socket.assigns.tracks, &(&1.id == id)),
         filters when map_size(filters) > 0 <- similar_filters(track) do
      {:noreply, socket |> assign(filters: filters) |> patch_library()}
    else
      _ -> {:noreply, socket}
    end
  end

  # The reference: everything that mixes with one record, in tempo order around it.
  def handle_event("refer", %{"id" => id}, socket) do
    case load_reference(LibraryNavigation.focus(%{"focus" => id})) do
      nil ->
        {:noreply, put_flash(socket, :error, "Sem BPM não há referência. Analise a faixa antes.")}

      %{id: id} ->
        filters = socket.assigns.filters |> Map.drop([:search]) |> Map.put(:ref, id)
        {:noreply, socket |> patch_reference(filters, {:bpm, :asc}, id)}
    end
  end

  def handle_event("open_seam", %{"id" => id}, socket) do
    case socket.assigns.reference do
      %{id: ref} when ref != id ->
        if visible_id(id, socket.assigns.tracks),
          do: {:noreply, assign(socket, open_seam: id)},
          else: {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("close_seam", _, socket), do: {:noreply, assign(socket, open_seam: nil)}

  def handle_event("seam_probe", _, socket) do
    if Playback.sounding?() do
      {:reply, %{allowed: false},
       put_flash(socket, :error, "A cabine está tocando. Pare a cabine para ouvir aqui.")}
    else
      {:reply, %{allowed: true}, socket}
    end
  end

  def handle_event("release_reference", _params, socket) do
    %{filters: filters} = socket.assigns
    {:noreply, patch_reference(socket, Map.delete(filters, :ref), {:artist, :asc}, filters[:ref])}
  end

  def handle_event("reference_span", %{"span" => span}, socket),
    do: {:noreply, retune(socket, :span, span)}

  def handle_event("reference_any_key", %{"any" => any}, socket),
    do: {:noreply, retune(socket, :any_key, any)}

  # --- selection: a checkbox on every row, Shift+click for a range ---

  def handle_event("toggle_select", %{"id" => id}, socket) do
    selected = socket.assigns.selected

    cond do
      not Enum.any?(socket.assigns.tracks, &(&1.id == id)) ->
        {:noreply, socket}

      MapSet.member?(selected, id) ->
        {:noreply, put_selection(socket, MapSet.delete(selected, id))}

      true ->
        {:noreply, put_selection(socket, MapSet.put(selected, id))}
    end
  end

  def handle_event("select_range", %{"from" => from, "to" => to}, socket) do
    ids = Enum.map(socket.assigns.tracks, & &1.id)

    with a when is_integer(a) <- Enum.find_index(ids, &(&1 == from)),
         b when is_integer(b) <- Enum.find_index(ids, &(&1 == to)) do
      range = ids |> Enum.slice(min(a, b)..max(a, b)) |> MapSet.new()
      {:noreply, put_selection(socket, MapSet.union(socket.assigns.selected, range))}
    else
      _unknown -> {:noreply, socket}
    end
  end

  # Scroll reached the bottom — append the next DB page (guarded so it no-ops once
  # everything matching the filters is loaded). Events are processed sequentially,
  # so a rapid double-fire just loads consecutive pages, never duplicates.
  def handle_event("load_more", _params, socket) do
    if socket.assigns.has_more? do
      page = socket.assigns.page + 1

      more =
        Tracks.library(
          Map.merge(base_filters(socket), %{limit: @per_page, offset: (page - 1) * @per_page})
        )

      tracks = Enum.uniq_by(socket.assigns.tracks ++ more, & &1.id)

      {:noreply,
       socket
       |> assign(tracks: tracks, page: page, has_more?: page * @per_page < socket.assigns.total)
       |> assign_row_facts(tracks)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("load_previous", _params, socket) do
    if socket.assigns.first_page > 1 do
      page = socket.assigns.first_page - 1

      previous =
        Tracks.library(
          Map.merge(base_filters(socket), %{limit: @per_page, offset: (page - 1) * @per_page})
        )

      tracks = Enum.uniq_by(previous ++ socket.assigns.tracks, & &1.id)

      {:noreply,
       socket
       |> assign(
         tracks: tracks,
         first_page: page,
         previous_version: socket.assigns.previous_version + 1
       )
       |> assign_row_facts(tracks)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("select_all", _params, socket) do
    # All ids matching the current filters (across every page), not just the loaded rows.
    selected = MapSet.new(Tracks.library_ids(base_filters(socket)))
    {:noreply, put_selection(socket, selected)}
  end

  def handle_event("clear_selection", _params, socket),
    do: {:noreply, put_selection(socket, MapSet.new())}

  # A big selection means many disk renames — the move runs in a background
  # worker (durable, visible in /jobs) and {:tracks_moved, _} pops the toast.
  def handle_event("move_selected", %{"folder" => folder_key}, socket)
      when folder_key not in [nil, ""] do
    socket = retain_matching_selection(socket, base_filters(socket))

    case MapSet.to_list(socket.assigns.selected) do
      [] ->
        {:noreply, socket}

      ids ->
        {:ok, _job} = MoveBatchWorker.enqueue(ids, folder_key)

        {:noreply,
         socket |> assign(move_toast: {:moving, length(ids)}) |> put_selection(MapSet.new())}
    end
  end

  def handle_event("move_selected", _params, socket), do: {:noreply, socket}

  # The picked tracks enter a set in the order the list shows them. A new set opens, to be named.
  def handle_event("set_selected", %{"set" => choice}, socket) when choice != "" do
    filters = base_filters(socket)
    socket = retain_matching_selection(socket, filters)
    ids = MapSet.to_list(socket.assigns.selected)

    {:noreply, if(ids == [], do: socket, else: add_to_set(socket, choice, ordered(filters, ids)))}
  end

  def handle_event("set_selected", _params, socket), do: {:noreply, socket}

  def handle_event(
        "undo_set",
        _params,
        %{assigns: %{set_toast: %{undone?: false} = toast}} = socket
      ) do
    Enum.each(toast.added, &Sets.remove(toast.set, &1))
    {:noreply, assign(socket, set_toast: %{toast | undone?: true})}
  end

  def handle_event("undo_set", _params, socket), do: {:noreply, socket}

  def handle_event("dismiss_set_toast", _params, socket),
    do: {:noreply, assign(socket, set_toast: nil)}

  def handle_event("rate_selected", %{"rating" => rating}, socket) do
    case Integer.parse(rating) do
      {n, ""} when n in 0..10 ->
        socket = retain_matching_selection(socket, base_filters(socket))
        {:ok, _count} = Tracks.rate_many(MapSet.to_list(socket.assigns.selected), n)
        {:noreply, load_tracks(socket)}

      _invalid ->
        {:noreply, socket}
    end
  end

  # Each fix enqueues on its existing queue through the owning context. Gain
  # keeps its backup and its batch, which Manutenção undoes.
  def handle_event("fix_selected", %{"action" => action}, socket) when action in @fix_actions do
    socket = retain_matching_selection(socket, base_filters(socket))
    ids = MapSet.to_list(socket.assigns.selected)

    case enqueue_fix(action, ids) do
      {:ok, queued} ->
        {:noreply, assign(socket, job_toast: %{action: action, queued: queued})}

      {:error, _error} ->
        {:noreply, put_flash(socket, :error, "Não foi possível enfileirar a tarefa.")}
    end
  end

  def handle_event("fix_selected", _params, socket), do: {:noreply, socket}

  def handle_event("dismiss_job_toast", _params, socket),
    do: {:noreply, assign(socket, job_toast: nil)}

  def handle_event("tag_selected", %{"tag" => tag}, socket) do
    socket = retain_matching_selection(socket, base_filters(socket))
    {:ok, tagged} = Tracks.tag_many(MapSet.to_list(socket.assigns.selected), tag)

    {:noreply,
     socket
     |> assign(all_tags: Tracks.all_tags())
     |> put_flash(:info, "Tag “#{String.trim(tag)}” em #{track_count(tagged)}.")
     |> load_tracks()}
  end

  # Quarantine moves files out of the library: it names every track before it acts.
  def handle_event("quarantine_ask", _params, socket) do
    socket = retain_matching_selection(socket, base_filters(socket))

    titles =
      for track <- selected_tracks(socket), do: track.tag_title || track.filename

    {:noreply, assign(socket, quarantine_confirm: titles)}
  end

  def handle_event("quarantine_cancel", _params, socket),
    do: {:noreply, assign(socket, quarantine_confirm: nil)}

  def handle_event(
        "quarantine_selected",
        _params,
        %{assigns: %{quarantine_confirm: [_ | _]}} = socket
      ) do
    socket = retain_matching_selection(socket, base_filters(socket))
    batch_id = Uniq.UUID.uuid7()
    results = Enum.map(selected_tracks(socket), &Library.quarantine_by_hand(&1, batch_id))
    moved = Enum.count(results, &match?({:ok, _}, &1))

    {:noreply,
     socket
     |> put_selection(MapSet.new())
     |> put_flash(:info, quarantine_notice(moved, length(results) - moved))
     |> load_tracks()}
  end

  def handle_event("quarantine_selected", _params, socket), do: {:noreply, socket}

  def handle_event("undo_move", _params, socket) do
    case socket.assigns.move_toast do
      {kind, _done, _failed, batch_id} when kind in [:moved, :applied] ->
        {:ok, _job} = UndoBatchWorker.enqueue(batch_id)
        {:noreply, assign(socket, move_toast: {:undoing, batch_id})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("dismiss_move_toast", _params, socket),
    do: {:noreply, assign(socket, move_toast: nil)}

  @impl true
  def handle_info({:import_progress, %{status: :done}}, socket),
    do: {:noreply, load_tracks(socket)}

  def handle_info({:import_progress, _progress}, socket), do: {:noreply, socket}

  # The background batch move finished — swap the "movendo…" toast for the
  # Desfazer one and refresh the rows.
  def handle_info({:tracks_moved, %{moved: moved, failed: failed, batch_id: batch_id}}, socket) do
    {:noreply,
     socket
     |> assign(move_toast: {:moved, moved, failed, batch_id})
     |> load_tracks()}
  end

  def handle_info(
        {:batch_undone, %{batch_id: batch_id, failed: failed}},
        %{assigns: %{move_toast: {:undoing, batch_id}}} = socket
      )
      when failed > 0,
      do: {:noreply, incomplete_undo(socket)}

  def handle_info({:batch_undone, %{batch_id: batch_id}}, socket) do
    toast =
      case socket.assigns.move_toast do
        {:undoing, ^batch_id} -> nil
        {:moved, _, _, ^batch_id} -> nil
        {:applied, _, _, ^batch_id} -> nil
        other -> other
      end

    {:noreply, socket |> assign(move_toast: toast) |> load_tracks()}
  end

  def handle_info(
        {:batch_undo_failed, %{batch_id: batch_id}},
        %{assigns: %{move_toast: {:undoing, batch_id}}} = socket
      ),
      do: {:noreply, incomplete_undo(socket)}

  def handle_info({:batch_undo_failed, _other}, socket), do: {:noreply, load_tracks(socket)}

  def handle_info({:ratings_changed, _ids}, %{assigns: %{return_focus: nil}} = socket),
    do: {:noreply, refresh_rating_window(socket)}

  def handle_info({:ratings_changed, _ids}, socket), do: {:noreply, load_tracks(socket)}

  def handle_info({:now_playing, np}, socket) do
    {:noreply, assign(socket, playing_track_id: np.track_id)}
  end

  # The apply this screen asked for reports here; one started in Revisão only refreshes rows.
  def handle_info({:review_applied, %{applied: applied, failed: failed, batch_id: batch}}, socket) do
    toast =
      case socket.assigns.move_toast do
        {:applying, _count} -> {:applied, applied, failed, batch}
        other -> other
      end

    {:noreply, socket |> assign(move_toast: toast) |> load_tracks()}
  end

  def handle_info({:review_apply_failed, _failure}, socket) do
    case socket.assigns.move_toast do
      {:applying, _count} ->
        {:noreply,
         socket
         |> assign(move_toast: nil)
         |> put_flash(:error, "A aplicação das sugestões falhou. Confira em Revisão.")
         |> load_tracks()}

      _other ->
        {:noreply, load_tracks(socket)}
    end
  end

  def handle_info({event, _payload}, socket)
      when event in [:reevaluate_progress, :re_resolve_done],
      do: {:noreply, socket}

  defp move_now(socket, track, folder_key) do
    case Library.move_to_folder(track, folder_key) do
      {:ok, _moved, batch_id} ->
        socket |> assign(move_toast: {:moved, 1, 0, batch_id}) |> load_tracks()

      {:error, :already_there} ->
        socket

      {:error, :unsafe_folder} ->
        put_flash(socket, :error, "A pasta deste gênero é inválida. Escolha outro gênero.")

      {:error, :unknown_folder} ->
        put_flash(socket, :error, "Pasta desconhecida.")

      {:error, _reason} ->
        put_flash(socket, :error, "Não foi possível mover o arquivo.")
    end
  end

  defp apply_suggestions(socket, []), do: socket

  defp apply_suggestions(socket, ids) do
    {:ok, _job} = ReviewApplyWorker.enqueue(ids)
    assign(socket, move_toast: {:applying, length(ids)})
  end

  defp visible_suggestion(socket, id) do
    Enum.find_value(socket.assigns.suggestions, fn {_track_id, waiting} ->
      Enum.find([waiting.move, waiting.rename], &(&1 && &1.id == id))
    end)
  end

  # Only what Revisão lists (and can apply): Claude's classifications and renames.
  defp pending_suggestions([]), do: %{moves: [], renames: []}

  defp pending_suggestions(track_ids) do
    %{
      moves: Organization.list_by(status: :pending, source: :claude, track_ids: track_ids),
      renames: NameSync.list_by(status: :pending, track_ids: track_ids)
    }
  end

  defp enqueue_fix("gain", ids) do
    {:ok, queued, _batch_id} = Loudness.enqueue_apply_for(ids)
    {:ok, queued}
  end

  defp enqueue_fix("lyrics", ids),
    do: [ids: ids, status: :present] |> Tracks.list_by() |> VocalReview.enqueue_tracks()

  defp enqueue_fix("markers", ids), do: Markers.enqueue_tracks(ids)
  defp enqueue_fix("analysis", ids), do: Analysis.enqueue_tracks(ids)
  defp enqueue_fix("integrity", ids), do: Rescue.enqueue_checks(ids)

  defp ordered(filters, ids), do: Tracks.library(Map.put(filters, :ids, ids))

  defp add_to_set(socket, "new", tracks) do
    case Sets.create_filled("Novo set", tracks) do
      {:ok, set} -> push_navigate(socket, to: ~p"/set/#{set.id}")
      {:error, _reason} -> put_flash(socket, :error, "Não foi possível criar o set.")
    end
  end

  defp add_to_set(socket, id, tracks) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{} = set <- Sets.get(uuid),
         {:ok, added} <- Sets.append_many(set, tracks) do
      toast = %{
        set: set,
        added: added,
        already: length(tracks) - length(added),
        undone?: false
      }

      socket |> assign(set_toast: toast) |> put_selection(MapSet.new())
    else
      _ -> put_flash(socket, :error, "Esse set não existe mais. Escolha outro.")
    end
  end

  defp selected_tracks(socket),
    do: Tracks.list_by(ids: MapSet.to_list(socket.assigns.selected), status: :present)

  defp quarantine_notice(moved, 0),
    do: "#{track_count(moved)} em _Quarantine. Nada foi apagado."

  defp quarantine_notice(moved, failed),
    do: "#{track_count(moved)} em _Quarantine; #{failed} não saíram do lugar. Nada foi apagado."

  defp selecting?(socket), do: MapSet.size(socket.assigns.selected) > 0

  # The batch bar counts what each fix would touch, so the selection carries its health.
  defp put_selection(socket, selected) do
    health =
      selected
      |> MapSet.to_list()
      |> Health.for_tracks()
      |> Enum.flat_map(&elem(&1, 1))
      |> Enum.frequencies()

    assign(socket,
      selected: selected,
      sets: if(MapSet.size(selected) > 0, do: Sets.list(), else: []),
      selection_health: health,
      quarantine_confirm: nil,
      row_menu: nil
    )
  end

  defp rate_loaded(socket, id, value) do
    case Enum.find_index(socket.assigns.tracks, &(&1.id == id)) do
      index when is_integer(index) ->
        if selecting?(socket),
          do: socket,
          else: rate_row(socket, Enum.at(socket.assigns.tracks, index), index, value)

      _not_loaded ->
        socket
    end
  end

  # One curation write on a loaded row, then the window as the filters now see it.
  # The write starts from the track as stored: the row may predate a change made
  # in the booth or on the track page.
  defp mark(socket, id, change) do
    with %{} <- Enum.find(socket.assigns.tracks, &(&1.id == id)),
         %{} = track <- Tracks.get(id),
         {:ok, marked} <- change.(track) do
      socket |> refresh_health(track, marked) |> refresh_rating_window()
    else
      nil -> socket
      {:error, _reason} -> put_flash(socket, :error, "Não foi possível salvar a marcação.")
    end
  end

  defp retag(socket, id, change) do
    socket
    |> mark(id, &Tracks.update(&1, %{tags: change.(&1.tags || [])}))
    |> assign(all_tags: Tracks.all_tags())
  end

  # Of everything a row mark writes, only the defect tag is a health fact. Ratings,
  # Ouro and other tags reuse the counts and the filter scope of the last load.
  defp refresh_health(socket, before, marked) do
    if defect_marked?(before) == defect_marked?(marked),
      do: socket,
      else: socket |> refresh_counts() |> refresh_scope()
  end

  defp defect_marked?(track), do: Enum.any?(track.tags || [], &Health.defect_tag?/1)

  # Only the collection shows the problem filters. Invalidate on edits in
  # Mixagem so the first switch back still gets fresh totals.
  defp refresh_counts(%{assigns: %{filter_section: "mix"}} = socket),
    do: assign(socket, health_counts: nil)

  defp refresh_counts(socket) do
    # Keep space for the counters in the initial document without diagnosing
    # the entire catalogue twice before the first key can reach the server.
    assign(socket, health_counts: if(connected?(socket), do: Health.counts()))
  end

  # Health judges the present library in memory: resolve the filter and the sort
  # once per load and let every paged read of this window reuse them.
  defp refresh_scope(socket) do
    filters = Map.put(socket.assigns.filters, :sort, socket.assigns.sort)
    assign(socket, health_scope: Tracks.health_scope(filters))
  end

  defp assign_row_facts(socket, tracks) do
    health = Health.for_tracks(tracks)

    waiting =
      for {id, problems} <- health,
          :move_pending in problems or :rename_pending in problems,
          do: id

    found = pending_suggestions(waiting)
    blank = %{move: nil, rename: nil}

    suggestions =
      Enum.reduce(found.renames, Map.new(found.moves, &{&1.track_id, %{blank | move: &1}}), fn
        rename, acc ->
          Map.update(acc, rename.track_id, %{blank | rename: rename}, &%{&1 | rename: rename})
      end)

    reference = socket.assigns.reference
    seams = if reference, do: Sets.seams(reference.track, tracks), else: %{}

    assign(socket,
      health: health,
      suggestions: suggestions,
      seams: seams,
      open_seam: visible_id(socket.assigns.open_seam, tracks)
    )
  end

  defp rate_row(socket, track, index, value) do
    with {:ok, rating} <- parse_rating(value),
         {:ok, _} <- Tracks.set_rating(track.id, rating, origin: :library) do
      title = track.tag_title || track.filename

      message =
        if is_nil(rating),
          do: "Nota removida de #{title}.",
          else: "Nota #{rating} salva para #{title}."

      socket |> refresh_rated_row(track.id, index) |> put_flash(:info, message)
    else
      {:error, %{code: :track_unavailable}} ->
        socket
        |> refresh_rated_row(track.id, index)
        |> put_flash(:error, "Faixa indisponível na biblioteca.")

      _invalid ->
        put_flash(socket, :error, "Escolha uma nota de 0 a 10 ou Sem nota.")
    end
  end

  # A rating can reorder this track or remove it from the active filters. Keep
  # the current slice and, when the row leaves it, continue at its former slot.
  defp refresh_rated_row(socket, id, index) do
    socket = refresh_rating_window(socket)
    tracks = socket.assigns.tracks
    next = Enum.find(tracks, &(&1.id == id)) || Enum.at(tracks, min(index, length(tracks) - 1))

    socket
    |> assign(row_menu: nil)
    |> push_event("library-rating-focus", %{id: next && next.id})
  end

  defp refresh_rating_window(socket) do
    filters = base_filters(socket)
    total = Tracks.count_library(filters)
    last_page = div(max(total - 1, 0), @per_page) + 1
    first = min(socket.assigns.first_page, last_page)
    page = min(socket.assigns.page, last_page)
    tracks = window_rows(filters, first, page)
    return_focus = visible_id(socket.assigns.return_focus, tracks)
    assign_window(socket, filters, total, {tracks, first, page, return_focus})
  end

  # Keep a restored window across refreshes, but reset ordinary visits to the
  # first page and open at most two pages for a new return position.
  defp load_tracks(socket) do
    range = {socket.assigns.first_page, socket.assigns.page}
    socket |> refresh_counts() |> load_tracks(socket.assigns.return_focus, range)
  end

  defp load_tracks(socket, focus, range \\ nil) do
    socket = refresh_scope(socket)
    filters = base_filters(socket)
    total = Tracks.count_library(filters)
    assign_window(socket, filters, total, library_window(filters, focus, range))
  end

  defp assign_window(socket, filters, total, {tracks, first_page, page, return_focus}) do
    socket
    |> retain_matching_selection(filters)
    |> assign(
      tracks: tracks,
      total: total,
      page: page,
      first_page: first_page,
      return_focus: return_focus,
      row_menu: visible_id(socket.assigns.row_menu, tracks),
      folder_menu: visible_id(socket.assigns.folder_menu, tracks),
      tag_menu: visible_id(socket.assigns.tag_menu, tracks),
      has_more?: page * @per_page < total
    )
    |> assign_row_facts(tracks)
  end

  defp visible_id(nil, _tracks), do: nil
  defp visible_id(id, tracks), do: if(Enum.any?(tracks, &(&1.id == id)), do: id)

  defp library_window(filters, nil, _range), do: {first_page(filters), 1, 1, nil}

  defp library_window(filters, focus, range) do
    case Tracks.library_position(focus, filters) do
      nil -> library_window(filters, nil, nil)
      position -> focused_window(filters, focus, focus_range(div(position, @per_page) + 1, range))
    end
  end

  # Refresh only the already-open range if the anchor still belongs there. If
  # its rank moved outside (e.g. an import added earlier tracks), re-anchor to
  # the bounded two-page window instead of loading every page before it.
  defp focus_range(page, {first, last}) when page >= first and page <= last, do: {first, last}
  defp focus_range(page, _range), do: {max(1, page - 1), page}

  defp focused_window(filters, focus, {first, page}) do
    tracks = window_rows(filters, first, page)

    # A concurrent move/delete can invalidate the rank between the two reads.
    # Never scroll/focus a different track in its place.
    if Enum.any?(tracks, &(&1.id == focus)),
      do: {tracks, first, page, focus},
      else: library_window(filters, nil, nil)
  end

  defp window_rows(filters, first, last) do
    Tracks.library(
      Map.merge(filters, %{offset: (first - 1) * @per_page, limit: (last - first + 1) * @per_page})
    )
  end

  defp first_page(filters), do: window_rows(filters, 1, 1)

  # The batch controls label the current result scope. Keep matching selected
  # ids from every page, not just the rows currently loaded on screen.
  defp retain_matching_selection(socket, filters) do
    selected = socket.assigns.selected

    if MapSet.size(selected) == 0 do
      socket
    else
      retained =
        filters
        |> Map.put(:ids, MapSet.to_list(selected))
        |> Tracks.library_ids()
        |> MapSet.new()

      dropped = MapSet.size(selected) - MapSet.size(retained)
      socket |> put_selection(retained) |> selection_notice(dropped)
    end
  end

  defp selection_notice(socket, 0), do: socket

  defp selection_notice(socket, 1),
    do: put_flash(socket, :info, "1 faixa saiu da seleção por não estar mais nos resultados.")

  defp selection_notice(socket, n),
    do:
      put_flash(
        socket,
        :info,
        "#{n} faixas saíram da seleção por não estarem mais nos resultados."
      )

  # Replacing the list location keeps the current result shareable and restores
  # it after opening a track without putting every keystroke in browser history.
  # The record asked about stays in the middle of the screen while the list changes around it.
  defp patch_reference(socket, filters, sort, focus) do
    push_patch(socket,
      to: LibraryNavigation.path(filters, sort, focus, "mix"),
      replace: true
    )
  end

  defp retune(%{assigns: %{filters: filters, sort: sort}} = socket, key, value),
    do: patch_reference(socket, Map.put(filters, key, value), sort, filters[:ref])

  defp patch_library(socket) do
    filters = LibraryNavigation.filters(socket.assigns.filters)
    to = LibraryNavigation.path(filters, socket.assigns.sort, nil, socket.assigns.filter_section)
    socket = assign(socket, filters: filters, row_menu: nil, folder_menu: nil, tag_menu: nil)

    if to == socket.assigns.library_location,
      do: socket,
      else: push_patch(socket, to: to, replace: true)
  end

  defp base_filters(socket) do
    socket.assigns.filters
    |> Map.merge(reference_scope(socket.assigns.reference, socket.assigns.filters))
    |> Map.put(:sort, socket.assigns.sort)
    |> Map.merge(socket.assigns.health_scope)
  end

  # What mixes with the reference: its tempo give or take a turn of the pitch fader and, unless
  # the DJ lets go of it, its key and the key's neighbors.
  defp reference_scope(nil, _filters), do: %{}

  defp reference_scope(%{bpm: bpm, camelot: camelot}, filters) do
    # Leave the manual range in the URL for Acervo and for releasing the reference.
    tempo = %{bpm_min: nil, bpm_max: nil, bpm_reference: {bpm, reference_span(filters)}}

    if camelot && !filters[:any_key],
      do: Map.merge(tempo, %{camelot: camelot, camelot_compatible: true}),
      else: tempo
  end

  defp reference_span(filters), do: String.to_integer(filters[:span] || "6")

  # The record and its readings; a record that left, or that has no tempo yet, refers to nothing.
  defp load_reference(nil), do: nil

  defp load_reference(id) do
    with [track] <- Tracks.library(%{ids: [id]}),
         %{bpm: bpm} = heard when is_number(bpm) and bpm > 0 <- Library.effective(track) do
      %{id: id, track: track, bpm: bpm, camelot: heard.camelot}
    else
      _ -> nil
    end
  end

  defp change_key_filter(socket, code),
    do: {:noreply, socket |> update_filter(:camelot, code) |> patch_library()}

  defp update_filter(socket, key, val),
    do: assign(socket, filters: put_filter(socket.assigns.filters, key, val))

  defp quality_issue_label("truncated"), do: health_label(:truncated)
  defp quality_issue_label("low_bitrate"), do: "Bitrate baixo"
  defp quality_issue_label(_none), do: nil

  defp toggle(current, val), do: if(current == val, do: nil, else: val)
  defp put_filter(filters, key, val) when val in [nil, ""], do: Map.delete(filters, key)
  defp put_filter(filters, key, val), do: Map.put(filters, key, val)

  # Search is already visible in its input. Ranges and the harmonic match are
  # presented as one criterion each so removing them clears their entire group.
  defp active_filter_items(filters, folders) do
    folder = filters[:genre_folder]
    folder_name = Enum.find_value(folders, folder, &(&1.key == folder && &1.display_name))

    confidence =
      Enum.find_value(@confidences, fn {label, level} ->
        filters[:confidence] == to_string(level) && label
      end)

    for {group, keys, label} <- [
          {"artist", [:artist], named_filter_label("Artista", filters[:artist])},
          {"genre_folder", [:genre_folder], named_filter_label("Pasta", folder_name)},
          {"unclassified", [:unclassified], filters[:unclassified] && "Não classificadas"},
          {"quality_issue", [:quality_issue], quality_issue_label(filters[:quality_issue])},
          {"gold", [:gold], filters[:gold] && "Ouro"},
          {"gain", [:gain], filters[:gain] && "Abaixo do alvo, com folga"},
          {"tag", [:tag], named_filter_label("Tag", filters[:tag])},
          {"confidence", [:confidence], confidence && "Confiança #{confidence}"},
          {"problema", [:problema], problem_filter_label(filters[:problema])},
          {"camelot", [:camelot, :camelot_compatible], camelot_filter_label(filters)},
          {"rating", [:rating_min, :rating_max],
           range_label("Nota", filters[:rating_min], filters[:rating_max])},
          {"energy", [:energy_min, :energy_max],
           range_label("Energia", filters[:energy_min], filters[:energy_max])},
          {"bpm", [:bpm_min, :bpm_max], range_label("BPM", filters[:bpm_min], filters[:bpm_max])}
        ],
        is_binary(label),
        do: {group, keys, label}
  end

  defp problem_filter_label(value) do
    case LibraryNavigation.problem(value) do
      nil -> nil
      problem -> "Pendência: #{health_label(problem)}"
    end
  end

  defp named_filter_label(_name, nil), do: nil
  defp named_filter_label(name, value), do: "#{name}: #{value}"

  defp camelot_filter_label(%{camelot: key, camelot_compatible: true}),
    do: "Tom #{key} + compatíveis"

  defp camelot_filter_label(%{camelot: key}), do: "Tom #{key}"
  defp camelot_filter_label(_filters), do: nil

  defp range_label(_label, nil, nil), do: nil
  defp range_label(label, min, nil), do: "#{label} ≥ #{min}"
  defp range_label(label, nil, max), do: "#{label} ≤ #{max}"
  defp range_label(label, min, max), do: "#{label} #{min}–#{max}"

  defp remove_filter_action(items, group) do
    target =
      case Enum.find(items, fn {key, _, _} -> key != group end) do
        {key, _, _} ->
          "#library-remove-#{key}"

        # The active view stays reachable at every width, including with filters collapsed.
        nil ->
          "#library-filter-sections [aria-pressed=true]"
      end

    JS.push("remove_filter", value: %{filter: group}) |> JS.focus(to: target)
  end

  defp flip_dir(:asc), do: :desc
  defp flip_dir(:desc), do: :asc

  # Filters that surface tracks "near" the reference: harmonically compatible key,
  # an energy band around its effective energy, and the same folder.
  defp similar_filters(track) do
    eff = Library.effective(track)

    %{}
    |> maybe_put(:camelot, eff.camelot)
    |> maybe_put(:camelot_compatible, eff.camelot && true)
    |> maybe_put(:genre_folder, track.genre_folder)
    |> energy_band(eff.energy)
  end

  defp energy_band(filters, energy) when is_number(energy) do
    center = round(energy * 100)

    filters
    |> Map.put(:energy_min, clamp(center - @energy_window))
    |> Map.put(:energy_max, clamp(center + @energy_window))
  end

  defp energy_band(filters, _energy), do: filters

  defp clamp(n), do: n |> max(0) |> min(100)

  defp maybe_put(filters, _key, nil), do: filters
  defp maybe_put(filters, key, value), do: Map.put(filters, key, value)

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        active_filters: active_filter_items(assigns.filters, assigns.folders),
        selecting?: MapSet.size(assigns.selected) > 0
      )

    ~H"""
    <.app_shell viewport flash={@flash} active={:biblioteca} socket={@socket}>
      <%!-- Compact flow retains the record table's internal scroll. At desk size
      the shell already reserves the real player height, so fill its available pane. --%>
      <div
        id="library-workspace"
        class="flex h-[calc(100dvh_-_var(--workspace-player-reserve,0px)_-_3.25rem_-_1px)] mx-auto w-full max-w-[2160px] flex-col md:h-[calc(100dvh_-_var(--workspace-player-reserve,0px))] desk:h-auto desk:min-h-0 desk:flex-1"
      >
        <header class="grid shrink-0 grid-cols-[minmax(0,1fr)_auto] items-center gap-x-2 gap-y-2 border-b border-white/6 bg-rail px-3 py-3 lg:flex lg:flex-wrap lg:gap-3 lg:px-5">
          <div class="flex min-w-0 flex-wrap items-baseline gap-x-2 gap-y-1 sm:gap-x-3">
            <h1 class="text-title font-semibold">Biblioteca</h1>
            <span role="status" class="font-mono text-body-sm text-ink-muted tabular-nums">
              {track_count(@total)}
            </span>
          </div>

          <div
            id="library-filter-sections"
            role="group"
            aria-label="Visualização da biblioteca"
            class="inline-flex shrink-0 items-center gap-0.5 rounded-md border border-white/8 bg-deep p-0.5"
          >
            <button
              :for={{id, label} <- [{"collection", "Acervo"}, {"mix", "Mixagem"}]}
              id={"library-filter-section-#{id}"}
              type="button"
              phx-click="switch_filter_section"
              phx-value-section={id}
              aria-controls={"library-rows library-filter-#{id}"}
              aria-pressed={to_string(@filter_section == id)}
              class={[
                "inline-flex items-center gap-1.5 rounded-sm px-2 py-1.5 text-body-sm font-semibold booth-feedback booth-press",
                if(@filter_section == id,
                  do: "bg-primary/15 text-primary",
                  else: "text-ink-muted hover:text-ink"
                )
              ]}
            >
              <.icon
                name={if id == "mix", do: "hero-adjustments-vertical", else: "hero-rectangle-stack"}
                class="size-3.5"
              /> {label}
            </button>
          </div>

          <form
            id="library-search"
            phx-change="filter"
            phx-submit="filter"
            class="relative min-w-0 lg:ml-auto lg:min-w-56 lg:max-w-3xl lg:flex-1"
          >
            <span
              class="hero-magnifying-glass pointer-events-none absolute left-3 top-1/2 size-4 -translate-y-1/2 text-ink-muted"
              aria-hidden="true"
            />
            <input
              type="search"
              id="library-search-input"
              name="search"
              phx-debounce="250"
              value={@filters[:search] || ""}
              aria-label="Buscar artista, título ou ID da faixa"
              placeholder="Artista ou título…"
              class="w-full rounded-md border border-white/10 bg-input py-2 pl-9 pr-3 text-body placeholder:text-ink-faint"
            />
          </form>

          <.link
            navigate={~p"/importados?origem=local"}
            class="justify-self-end rounded-md border border-white/10 bg-input px-3 py-2 text-body-sm font-semibold text-ink-secondary hover:text-ink"
          >
            Importar
          </.link>

          <div class="flex min-w-0 flex-wrap items-center justify-end gap-1.5 lg:gap-2">
            <button
              id="library-filter-toggle"
              type="button"
              phx-click="toggle_library_filters"
              aria-controls="library-filter-panel"
              aria-expanded={to_string(@filters_open?)}
              class={[
                "inline-flex items-center gap-1 rounded-md border border-white/8 bg-input px-2.5 py-1.5 text-body-sm font-semibold booth-feedback booth-press xl:hidden",
                if(@filters_open?, do: "text-primary", else: "text-ink-muted")
              ]}
            >
              <span class="hero-adjustments-horizontal size-4" aria-hidden="true" /> Filtros
            </button>
            <button
              id="library-desktop-filter-toggle"
              type="button"
              phx-click="toggle_desktop_filters"
              aria-controls="library-filter-panel"
              aria-expanded={to_string(@desktop_filters_open?)}
              class={[
                "hidden items-center gap-1 rounded-md border border-white/8 bg-input px-2.5 py-1.5 text-body-sm font-semibold booth-feedback booth-press xl:inline-flex",
                if(@desktop_filters_open?,
                  do: "border-primary/30 text-primary",
                  else: "text-ink-muted hover:text-ink"
                )
              ]}
            >
              <span class="hero-adjustments-horizontal size-4" aria-hidden="true" /> Filtros
              <.icon
                name={
                  if @desktop_filters_open?,
                    do: "hero-chevron-left-mini",
                    else: "hero-chevron-right-mini"
                }
                class="size-3.5"
              />
            </button>
          </div>
          <div
            :if={@active_filters != []}
            id="library-active-filters"
            role="group"
            aria-label="Filtros ativos"
            class="col-span-2 flex min-w-0 flex-wrap items-center gap-1.5 lg:basis-full"
          >
            <button
              :for={{group, _, label} <- @active_filters}
              id={"library-remove-#{group}"}
              type="button"
              phx-click={remove_filter_action(@active_filters, group)}
              aria-label={"Remover filtro #{label}"}
              class="inline-flex min-h-9 min-w-0 max-w-full items-center gap-2 rounded-sm border border-primary/35 bg-primary/10 px-2 py-1 text-body-sm font-semibold text-ink hover:border-primary/60 hover:bg-primary/20 sm:min-h-7"
            >
              <span class="min-w-0 break-words text-left">{label}</span>
              <span class="hero-x-mark size-4 shrink-0 text-ink-muted" aria-hidden="true" />
            </button>
            <%= if @filters[:problema] && @total > 0 do %>
              <button
                :if={@total > MapSet.size(@selected)}
                id="library-select-filtered"
                type="button"
                phx-click="select_all"
                class={filter_action_class()}
              >
                Selecionar as {@total}
              </button>
              <%= if @filters[:problema] in ~w(move_pending rename_pending) do %>
                <button
                  id="library-accept-filtered"
                  type="button"
                  phx-click="accept_filtered_suggestions"
                  phx-disable-with="Enfileirando…"
                  class={filter_action_class()}
                >
                  Aceitar as sugestões ({@total})
                </button>
                <.link navigate={~p"/revisao"} class={filter_action_class()}>
                  Abrir em Revisão
                </.link>
              <% end %>
            <% end %>
          </div>
        </header>

        <.move_toast :if={@move_toast} toast={@move_toast} />
        <.job_toast :if={@job_toast} toast={@job_toast} />
        <.set_toast :if={@set_toast} toast={@set_toast} />
        <.reference_bar
          :if={@reference}
          reference={@reference}
          filters={@filters}
          count={@total}
          reading={@seams[@reference.id]}
        />
        <datalist id="library-tag-options">
          <option :for={tag <- @all_tags} value={tag} />
        </datalist>

        <div class={[
          "relative flex min-h-0 flex-1 flex-col",
          @filter_section == "mix" && "xl:flex-row"
        ]}>
          <aside
            id="library-filter-panel"
            phx-hook=".FilterSectionMotion"
            data-section={@filter_section}
            aria-label="Filtros da biblioteca"
            class={[
              "max-h-[45dvh] shrink-0 overflow-y-auto overscroll-contain border-b border-white/6 bg-rail px-4 py-3",
              if(@filter_section == "mix",
                do: "xl:max-h-none xl:w-60 xl:border-r xl:border-b-0 xl:py-4",
                else: "xl:px-5 xl:py-1.5"
              ),
              !@filters_open? && "hidden",
              if(@desktop_filters_open?, do: "xl:block", else: "xl:hidden")
            ]}
          >
            <.filters_panel
              filters={@filters}
              folders={@folders}
              tags={@all_tags}
              sort={@sort}
              wheel_open?={@tom_wheel_open}
              reference?={@reference != nil}
              section={@filter_section}
              counts={@health_counts || %{}}
            />
          </aside>

          <%!-- relative: sr-only text is absolute and must scroll with this pane, or it stretches the page. --%>
          <section
            id="library-rows"
            phx-hook=".LibraryReturnPosition"
            data-return-focus={@return_focus}
            data-first-page={@first_page}
            data-previous-version={@previous_version}
            aria-label="Faixas da biblioteca"
            tabindex="0"
            class="relative min-h-0 min-w-0 flex-1 overflow-y-auto overscroll-contain px-2 py-3 sm:px-5 sm:py-4 desk:pb-2 desk:pt-0"
          >
            <button
              :if={@first_page > 1}
              type="button"
              id="library-previous"
              phx-click="load_previous"
              class="w-full py-4 text-center text-body-sm text-ink-muted hover:text-ink"
            >
              Carregar faixas anteriores
            </button>
            <.track_table
              :if={@tracks != []}
              tracks={@tracks}
              mixing?={@filter_section == "mix"}
              sort={@sort}
              selecting?={@selecting?}
              selected={@selected}
              health={@health}
              suggestions={@suggestions}
              row_menu={@row_menu}
              folder_menu={@folder_menu}
              tag_menu={@tag_menu}
              folders={@folders}
              playing_id={@playing_track_id}
              reference={@reference}
              seams={@seams}
              open_seam={@open_seam}
              reach={reference_span(@filters)}
              library_path={@library_path}
              return_focus={@return_focus}
              show_paths?={is_binary(@filters[:search])}
            />
            <button
              :if={@has_more?}
              type="button"
              id="library-sentinel"
              phx-hook=".InfiniteScroll"
              phx-click="load_more"
              class="w-full py-4 text-center text-body-sm text-ink-muted hover:text-ink"
            >
              Carregar mais faixas
            </button>
            <.empty_state :if={@tracks == []} filtered?={@filters != %{}} />
          </section>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".LibraryReturnPosition">
            export default {
              mounted() {
                // Mark only this history entry, before LiveView navigates from a
                // title or menu link. Both Back and reload can then recover the
                // same origin without a global popstate hook or cached rows.
                this.remember = (event) => {
                  if (event.defaultPrevented || event.button !== 0 || event.metaKey ||
                      event.ctrlKey || event.shiftKey || event.altKey) return;
                  const link = event.target.closest("a[data-library-return]");
                  if (!link || (link.target && link.target !== "_self")) return;
                  history.replaceState(history.state, "", link.dataset.libraryReturn);
                };
                this.el.addEventListener("click", this.remember, true);
                this.handleEvent("library-rating-focus", ({id}) => {
                  const trigger = id && document.getElementById(`library-row-trigger-${id}`);
                  (trigger || this.el).focus();
                });
                this.restore();
              },
              beforeUpdate() {
                this.previousVersion = Number(this.el.dataset.previousVersion);
                this.previousFocused = document.activeElement?.id === "library-previous";
                const row = this.el.dataset.returnFocus && document.getElementById(`library-track-${this.el.dataset.returnFocus}`);
                this.anchorOffset = null;
                if (row) {
                  const pane = this.el.getBoundingClientRect();
                  const rect = row.getBoundingClientRect();
                  if (rect.bottom > pane.top && rect.top < pane.bottom) this.anchorOffset = rect.top - pane.top;
                }
              },
              updated() {
                // Prepending pages is deliberate. Start at the newly loaded
                // rows; do not confuse that with a rank change on a background
                // refresh (which should keep a visible anchor in place).
                if (Number(this.el.dataset.previousVersion) !== this.previousVersion) {
                  this.el.scrollTop = 0;
                  if (this.previousFocused && !this.el.querySelector("#library-previous")) {
                    this.el.querySelector("[data-library-return]")?.focus({preventScroll: true});
                  }
                } else if (this.anchorOffset !== null && this.el.dataset.returnFocus === this.restored) {
                  const row = document.getElementById(`library-track-${this.restored}`);
                  if (row) {
                    const offset = row.getBoundingClientRect().top - this.el.getBoundingClientRect().top;
                    if (Math.abs(offset - this.anchorOffset) > 1) this.el.scrollTop += offset - this.anchorOffset;
                  }
                }
                this.restore();
              },
              restore() {
                const id = this.el.dataset.returnFocus;
                if (id === this.restored) return;
                this.restored = id;
                if (this.frame) cancelAnimationFrame(this.frame);
                if (!id) return;
                this.frame = requestAnimationFrame(() => {
                  const title = document.getElementById(`library-title-${id}`);
                  if (!title || !this.el.contains(title)) return;
                  // Keep the row under the sticky header, without scrolling the
                  // document or moving focus whenever an unrelated tick arrives.
                  const row = document.getElementById(`library-track-${id}`);
                  const pane = this.el.getBoundingClientRect();
                  const rect = row.getBoundingClientRect();
                  const offset = this.el.scrollTop + rect.top - pane.top;
                  this.el.scrollTop = offset - Math.max(0, (this.el.clientHeight - rect.height) / 2);
                  title.focus({preventScroll: true});
                });
              },
              destroyed() {
                if (this.frame) cancelAnimationFrame(this.frame);
                this.el.removeEventListener("click", this.remember, true);
              }
            }
          </script>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".RowMenuPlacement">
            export default {
              mounted() {
                this.pane = this.el.closest("#library-rows");
                const anchor = this.el.parentElement;
                const style = getComputedStyle(this.el);
                const limit = parseFloat(style.maxHeight);
                const gap = parseFloat(style.top) - anchor.offsetHeight;

                this.place = () => {
                  const bounds = this.pane.getBoundingClientRect();
                  const rect = anchor.getBoundingClientRect();
                  const below = Math.min(bounds.bottom, window.innerHeight) - rect.bottom - gap;
                  const above = rect.top - Math.max(bounds.top, 0) - gap;
                  const natural = this.el.scrollHeight + this.el.offsetHeight - this.el.clientHeight;
                  const flip = below < Math.min(natural, limit) && above > below;
                  this.el.style.top = flip ? "auto" : "";
                  this.el.style.bottom = flip ? `calc(100% + ${gap}px)` : "";
                  this.el.style.maxHeight = `${Math.max(0, Math.min(limit, flip ? above : below))}px`;
                };

                this.place();
                this.observer = new ResizeObserver(this.place);
                this.observer.observe(this.pane);
                this.pane.addEventListener("scroll", this.place, {passive: true});
              },
              updated() { this.place(); },
              destroyed() {
                this.observer.disconnect();
                this.pane.removeEventListener("scroll", this.place);
              }
            }
          </script>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".LibraryKeys">
            import {glideRows, rowPlaces} from "@/js/glide.js"
            import {mountLibraryWaves} from "@/js/library_waves.js"
            export default {
              mounted() {
                this.pane = this.el.closest("#library-rows");
                this.waves = mountLibraryWaves(this.el, this.pane);
                this.rows = () => Array.from(this.el.querySelectorAll("[data-row]"));
                // The table leaves the page while a search matches nothing; the pane keeps the cursor.
                if (this.pane.libraryCursor) this.setCursor(this.pane.libraryCursor, false);
                this.onKey = (event) => {
                  if (event.defaultPrevented || event.altKey || event.ctrlKey || event.metaKey) return;
                  const target = event.target;
                  // Typing, an open popover or a control with its own keys keeps its keys.
                  if (target.closest("input, select, textarea, [contenteditable], [role=dialog], [role=toolbar]")) return;
                  if (target !== document.body && !this.pane.contains(target)) return;
                  if (this.el.querySelector("[data-popover]")) return;
                  const rows = this.rows();
                  if (!rows.length) return;
                  const key = event.key.toLowerCase();
                  let index = rows.findIndex(row => row.dataset.row === this.cursor);

                  if (key === "j" || key === "k") {
                    // After a scroll the keys go on from what is on screen, not from the top of the list.
                    const seen = this.onScreen(rows);
                    if (seen.length && !seen.includes(rows[index])) index = rows.indexOf(key === "j" ? seen[0] : seen.at(-1));
                    else index = Math.max(0, Math.min(rows.length - 1, index + (key === "j" ? 1 : -1)));
                    // A button left focused in another row would take the next Space for itself.
                    if (!rows[index].contains(target)) target.blur();
                    this.setCursor(rows[index].dataset.row, true);
                    this.readSeam(this.cursor);
                  } else if (key === "p" && this.el.dataset.referenceId && index >= 0) {
                    if (!event.repeat) this.readSeam(this.cursor, true);
                  } else if (key === "escape" && this.el.dataset.referenceId) {
                    this.cancelSeam();
                    this.pushEvent("close_seam", {});
                  } else if (key === "s") {
                    const sets = () => document.querySelector("#batch-set select");
                    if (sets()) sets().focus();
                    else if (index < 0) return;
                    // With nothing picked, the row under the cursor is the pick.
                    else this.pushEvent("toggle_select", {id: this.cursor}, () => requestAnimationFrame(() => sets()?.focus()));
                  } else if (index < 0) {
                    return;
                  } else if (/^[0-9]$/.test(event.key)) {
                    this.pushEvent("rate_key", {id: this.cursor, n: event.key});
                  } else if (key === "g") {
                    this.pushEvent("toggle_gold", {id: this.cursor});
                  } else if (key === "d") {
                    this.pushEvent("toggle_defect", {id: this.cursor});
                  } else if (key === "t") {
                    this.pushEvent("tag_menu_toggle", {id: this.cursor});
                  } else if (key === "r") {
                    if (this.cursor === this.el.dataset.referenceId) this.pushEvent("release_reference", {});
                    else this.pushEvent("refer", {id: this.cursor});
                  } else if (key === "x") {
                    this.pushEvent("toggle_select", {id: this.cursor});
                  } else if (key === "arrowleft" || key === "arrowright") {
                    if (!this.waves.skip(this.cursor, key === "arrowleft" ? -10 : 10)) return;
                  } else if (event.key === " " && !target.closest("button, a")) {
                    rows[index].querySelector(".cover-preview button")?.click();
                  } else {
                    return;
                  }
                  event.preventDefault();
                };
                // Shift+click on a checkbox extends the selection from the last one clicked.
                this.onClick = (event) => {
                  const row = event.target.closest("[data-row]");
                  if (row) this.setCursor(row.dataset.row, false);
                  clearTimeout(this.seamTimer);
                  if (row && this.el.dataset.referenceId && !event.target.closest("a, button, input, .lib-seam")) {
                    this.readSeam(row.dataset.row);
                  }
                  const box = event.target.closest("[data-select]");
                  if (!box) return;
                  if (event.shiftKey && this.anchor && this.anchor !== box.dataset.select) {
                    event.preventDefault();
                    event.stopPropagation();
                    this.pushEvent("select_range", {from: this.anchor, to: box.dataset.select});
                  }
                  this.anchor = box.dataset.select;
                };
                window.addEventListener("keydown", this.onKey);
                this.el.addEventListener("click", this.onClick, true);
              },
              cancelSeam() {
                clearTimeout(this.seamTimer);
                this.el.querySelector(".lib-seam")?.dispatchEvent(new Event("seam:cancel"));
              },
              readSeam(id, play = false) {
                const ref = this.el.dataset.referenceId;
                if (!ref) return;
                const panel = () => document.getElementById("library-seam-" + id);
                const listen = () => panel()?.querySelector('[data-audition="pair"]')?.click();
                if (play && panel()) return listen();
                this.cancelSeam();
                if (!this.liveSocket.isConnected()) return;
                if (id === ref) return this.pushEvent("close_seam", {});
                // Scrolling away cancels a pending preview. A reply already on the
                // wire must not pull the record back under the pointer either.
                const position = this.pane.scrollTop;
                const current = () => this.cursor === id && this.el.dataset.referenceId === ref;
                this.seamTimer = setTimeout(() => {
                  if (!current() || (!play && this.pane.scrollTop !== position)) return;
                  this.pushEvent("open_seam", {id}, () => {
                    if (!panel() || !current()) return;
                    if (this.pane.scrollTop === position) panel().scrollIntoView({block: "nearest"});
                    if (play) listen();
                  });
                }, play ? 0 : 120);
              },
              onScreen(rows) {
                const {bottom} = this.pane.getBoundingClientRect();
                const top = this.el.firstElementChild.getBoundingClientRect().bottom;
                return rows.filter(row => {
                  const box = row.getBoundingClientRect();
                  return box.top >= top - 1 && box.bottom <= bottom + 1;
                });
              },
              setCursor(id, reveal) {
                this.cursor = this.pane.libraryCursor = id;
                // The keys open the wave of their row. Under a mouse the rows stay where they are.
                if (reveal) this.opened = id;
                else if (this.opened !== id) this.opened = null;
                for (const row of this.rows()) {
                  if (row.dataset.row === id) row.dataset.cursor = this.opened ? "open" : "";
                  else delete row.dataset.cursor;
                }
                if (reveal) document.getElementById(`library-track-${id}`)?.scrollIntoView({block: "nearest"});
              },
              // A patch rewrites the rows: put the cursor back on its track.
              beforeUpdate() {
                this.places = rowPlaces(this.rows(), this.pane);
                this.asked = this.el.dataset.reference;
              },
              updated() {
                if (this.cursor) this.setCursor(this.cursor, false);
                this.waves.refresh();
                const {reference, referenceId} = this.el.dataset;
                if (reference === this.asked) return;
                // The record asked about takes the middle and the others gather around it.
                const row = referenceId && document.getElementById(`library-track-${referenceId}`);
                if (row) {
                  this.setCursor(referenceId, false);
                  row.scrollIntoView({block: "center"});
                }
                const before = this.places;
                requestAnimationFrame(() => glideRows(before, rowPlaces(this.rows(), this.pane), this.pane));
              },
              destroyed() {
                this.cancelSeam();
                this.waves.destroy();
                window.removeEventListener("keydown", this.onKey);
                this.el.removeEventListener("click", this.onClick, true);
              }
            }
          </script>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".InfiniteScroll">
            export default {
              mounted() {
                const root = this.el.closest("#library-rows");
                this.observer = new IntersectionObserver((entries) => {
                  if (entries.some((e) => e.isIntersecting)) this.pushEvent("load_more", {});
                }, { root, rootMargin: "400px" });
                this.observer.observe(this.el);
              },
              destroyed() {
                if (this.observer) this.observer.disconnect();
              }
            }
          </script>

          <div
            :if={@tom_wheel_open}
            class="fixed inset-0 z-20 bg-black/40 xl:bg-transparent"
            phx-click="close_tom_wheel"
            aria-hidden="true"
          />
          <.focus_wrap
            :if={@tom_wheel_open}
            id="library-wheel"
            role="dialog"
            aria-modal="true"
            aria-labelledby="library-wheel-title"
            phx-window-keydown="close_tom_wheel"
            phx-key="Escape"
            phx-mounted={JS.focus(to: "#library-wheel-code")}
            phx-remove={JS.focus(to: "#library-wheel-toggle")}
            class="booth-sheet fixed inset-x-3 top-1/2 z-30 mx-auto max-h-[calc(100dvh_-_2rem)] max-w-[324px] -translate-y-1/2 overflow-y-auto rounded-lg border border-white/10 bg-surface p-4 shadow-lg xl:absolute xl:inset-x-auto xl:left-[15.5rem] xl:top-3 xl:max-h-[calc(100%_-_1.5rem)] xl:w-[324px] xl:translate-y-0"
          >
            <div class="mb-2 flex items-center justify-between">
              <h2 id="library-wheel-title" class="text-body-lg font-semibold text-ink">
                Roda harmônica
              </h2>
              <button
                phx-click="close_tom_wheel"
                type="button"
                class="grid size-8 place-items-center rounded-md text-ink-muted hover:text-ink"
                aria-label="Fechar roda harmônica"
              >
                <span class="hero-x-mark size-4" />
              </button>
            </div>
            <.camelot_wheel
              selected={@filters[:camelot]}
              compatible?={@filters[:camelot_compatible] == true}
            />
            <label class="mt-2 flex cursor-pointer items-center gap-2 text-body text-ink-muted">
              <input
                type="checkbox"
                checked={@filters[:camelot_compatible] == true}
                phx-click="toggle_camelot_compatible"
                class="rounded border-white/20 bg-input"
              /> incluir compatíveis
            </label>
          </.focus_wrap>
        </div>

        <p
          :if={@tracks != []}
          id="library-keys"
          class="hidden shrink-0 flex-wrap items-center gap-x-4 gap-y-1 border-t border-white/6 bg-rail px-5 py-1.5 text-caption text-ink-muted lg:flex"
        >
          <span class="sr-only">Atalhos da lista:</span>
          <span
            :for={{keys, action} <- key_legend(@reference)}
            class="inline-flex items-center gap-1.5"
          >
            <kbd class="rounded-xs border border-white/10 bg-input px-1 font-mono text-caption text-ink-secondary">
              {keys}
            </kbd>
            {action}
          </span>
        </p>

        <.batch_bar
          :if={@selecting?}
          count={MapSet.size(@selected)}
          total={@total}
          folders={@folders}
          sets={@sets}
          move_toast={@move_toast}
          health={@selection_health}
          confirm={@quarantine_confirm}
        />
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".FilterSectionMotion">
        export default {
          mounted() {
            this.currentSection = this.el.dataset.section;
            this.endMotion = event => {
              if (event.animationName === "booth-context-in") event.target.classList.remove("booth-context");
            };
            this.el.addEventListener("animationend", this.endMotion);
          },
          updated() {
            const section = this.el.dataset.section;
            if (section === this.currentSection) return;
            this.currentSection = section;
            for (const body of this.el.querySelectorAll(".booth-context")) body.classList.remove("booth-context");

            if (this.el.getClientRects().length &&
                !matchMedia("(prefers-reduced-motion: reduce)").matches) {
              this.el.querySelector("#library-filter-" + section)?.classList.add("booth-context");
            }
          },
          destroyed() {
            this.el.removeEventListener("animationend", this.endMotion);
          }
        }
      </script>
    </.app_shell>
    """
  end

  attr :filters, :map, required: true
  attr :folders, :list, required: true
  attr :tags, :list, default: []

  attr :sort, :any, required: true
  attr :wheel_open?, :boolean, required: true
  attr :section, :string, required: true
  attr :counts, :map, required: true

  attr :reference?, :boolean, default: false, doc: "the reference decides tempo and key"

  defp filters_panel(assigns) do
    assigns =
      assign(assigns,
        confidences: @confidences,
        sort_direction: if(elem(assigns.sort, 1) == :asc, do: "crescente", else: "decrescente")
      )

    ~H"""
    <div class="flex items-center justify-between">
      <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">Filtros</span>
      <button
        :if={@filters != %{}}
        id="library-sidebar-clear"
        type="button"
        phx-click={JS.focus() |> JS.push("clear_filters")}
        phx-remove={
          JS.focus(to: "#library-workspace:has(#library-sidebar-clear:focus) #library-search-input")
        }
        class="text-[11px] text-ink-muted hover:text-ink"
      >
        Limpar
      </button>
    </div>

    <form
      id="library-compact-sort"
      phx-change="sort"
      phx-auto-recover="ignore"
      class={["mt-3 flex items-center gap-2", @section != "mix" && "min-[95rem]:hidden"]}
    >
      <label for="library-sort-field" class="text-body-sm text-ink-muted">Ordenar por</label>
      <select
        id="library-sort-field"
        name="by"
        class="h-8 min-w-0 flex-1 rounded-md border border-white/8 bg-input px-2 py-1 text-body-sm"
      >
        <option
          :for={
            {field, label} <- [
              artist: "Artista",
              folder: "Pasta",
              duration: "Duração",
              bpm: "BPM",
              key: "Tom",
              energy: "Energia",
              rating: "Nota",
              loudness: "Volume",
              state: "Estado"
            ]
          }
          value={field}
          selected={field == elem(@sort, 0)}
        >
          {label}
        </option>
      </select>
      <button
        type="button"
        phx-click="sort"
        phx-value-by={elem(@sort, 0)}
        aria-label={"Inverter ordem #{@sort_direction}"}
        title={"Ordem #{@sort_direction}. Inverter."}
        class="booth-feedback booth-press grid size-8 shrink-0 place-items-center rounded-md border border-white/8 bg-input text-ink-muted hover:text-ink"
      >
        <.icon
          name={if elem(@sort, 1) == :asc, do: "hero-bars-arrow-up", else: "hero-bars-arrow-down"}
          class="size-4"
        />
      </button>
    </form>

    <div
      id="library-filter-collection"
      class={["lib-filters", @section != "collection" && "hidden"]}
    >
      <div role="group" aria-label="Pasta" class="lib-filter-row">
        <span class="lib-filter-name">Pasta</span>
        <button
          :for={folder <- @folders}
          type="button"
          phx-click="toggle_genre"
          phx-value-key={folder.key}
          aria-pressed={to_string(@filters[:genre_folder] == folder.key)}
          class={["lib-filter", chip_class(@filters[:genre_folder] == folder.key)]}
          style={
            @filters[:genre_folder] == folder.key &&
              "--c:#{folder_color(folder.key)};color:var(--color-ink);background:color-mix(in srgb,#{folder_color(folder.key)} 22%,transparent);border-color:color-mix(in srgb,#{folder_color(folder.key)} 60%,transparent)"
          }
        >
          <span class="lib-peak" style={"color:#{folder_color(folder.key)}"} aria-hidden="true" />
          {folder.display_name}
        </button>
        <button
          type="button"
          phx-click="toggle_unclassified"
          aria-pressed={to_string(@filters[:unclassified] == true)}
          class={["lib-filter", chip_class(@filters[:unclassified] == true)]}
        >
          <span class="lib-peak" aria-hidden="true" /> só não classificadas
        </button>
        <button
          type="button"
          phx-click="toggle_gold_filter"
          aria-pressed={to_string(@filters[:gold] == true)}
          class={["lib-filter", chip_class(@filters[:gold] == true)]}
          title="Só faixas Ouro"
        >
          <span class="hero-star-solid size-3 shrink-0 text-gold" aria-hidden="true" /> Ouro
        </button>
      </div>

      <div
        id="library-problems"
        aria-busy={to_string(@counts == %{})}
        role="group"
        aria-label="Pendências"
        class="lib-filter-row"
      >
        <span class="lib-filter-name">Pendências</span>
        <div
          :for={
            {title, severity} <- [Arquivo: :blocking, Preparo: :preparation, Curadoria: :curation]
          }
          class="lib-problem-group"
        >
          <p class="lib-problem-name">{title}</p>
          <button
            :for={problem <- LibraryNavigation.problems()}
            :if={Health.severity(problem) == severity}
            type="button"
            phx-click="toggle_problem"
            phx-value-problem={problem}
            aria-pressed={to_string(@filters[:problema] == to_string(problem))}
            disabled={Map.get(@counts, problem, 0) == 0 and @filters[:problema] != to_string(problem)}
            title={health_hint(problem)}
            class="lib-problem booth-feedback flex w-full items-center justify-between gap-2 rounded-sm border border-transparent px-1.5 py-1 text-left text-body-sm text-ink-secondary hover:bg-white/6 hover:text-ink disabled:text-ink-disabled disabled:hover:bg-transparent aria-pressed:border-primary/60 aria-pressed:bg-primary/20 aria-pressed:text-ink"
          >
            <span class="flex min-w-0 items-center gap-1.5">
              <span
                class="size-1.5 shrink-0 rounded-full"
                style={"background:#{health_color(severity)}"}
                aria-hidden="true"
              />
              {health_label(problem)}
            </span>
            <span class="font-mono tabular-nums text-ink-muted">{Map.get(@counts, problem, "…")}</span>
          </button>
        </div>
      </div>

      <div :if={@tags != []} role="group" aria-label="Tags" class="lib-filter-row">
        <span class="lib-filter-name">Tags</span>
        <button
          :for={tag <- @tags}
          type="button"
          phx-click="toggle_tag"
          phx-value-tag={tag}
          aria-pressed={to_string(@filters[:tag] == tag)}
          class={["lib-filter", chip_class(@filters[:tag] == tag)]}
        >
          {tag}
        </button>
      </div>

      <div role="group" aria-label="Confiança" class="lib-filter-row">
        <span class="lib-filter-name">Confiança</span>
        <button
          :for={{label, level} <- @confidences}
          type="button"
          phx-click="toggle_confidence"
          phx-value-level={level}
          aria-pressed={to_string(@filters[:confidence] == to_string(level))}
          class={["lib-filter", chip_class(@filters[:confidence] == to_string(level))]}
        >
          {label}
        </button>
      </div>
    </div>
    <div id="library-filter-mix" class={@section != "mix" && "hidden"}>
      <div :if={!@reference?} class="mt-4">
        <p class="mb-1.5 text-[10px] font-semibold uppercase tracking-wider text-ink-faint">Tom</p>
        <button
          id="library-wheel-toggle"
          type="button"
          phx-click="toggle_tom_wheel"
          aria-label={"Escolher tom, #{@filters[:camelot] || "qualquer"}"}
          aria-haspopup="dialog"
          aria-expanded={to_string(@wheel_open?)}
          class="flex w-full items-center justify-between rounded-md border border-white/8 bg-input px-2 py-1.5 text-body-sm hover:border-primary/50"
        >
          <span class="flex items-center gap-2 font-mono">
            <span
              :if={@filters[:camelot]}
              class="inline-block size-2.5 rounded-full"
              style={"background:#{camelot_dot(@filters[:camelot])}"}
            />
            {@filters[:camelot] || "Qualquer"}
            <span
              :if={@filters[:camelot] && @filters[:camelot_compatible]}
              class="text-[10px] text-ink-faint"
            >
              + comp.
            </span>
          </span>
          <span class="hero-chevron-down size-3.5 text-ink-faint" />
        </button>
      </div>

      <%!-- The wait lets a whole number land: at the "1" of 140 the list would empty and
           take the selection with it. --%>
      <form
        id="library-filters"
        phx-change="filter"
        phx-submit="filter"
        class="mt-4 max-w-52 space-y-4"
      >
        <div>
          <p class="mb-1.5 text-[10px] font-semibold uppercase tracking-wider text-ink-faint">Nota</p>
          <div class="grid grid-cols-[minmax(0,1fr)_auto_minmax(0,1fr)] items-center gap-1.5">
            <input
              type="number"
              phx-debounce="700"
              name="rating_min"
              min="0"
              max="10"
              aria-label="Nota mínima"
              placeholder="min"
              value={@filters[:rating_min]}
              class="w-full min-w-0 rounded-md border border-white/8 bg-input px-2 py-1 font-mono text-body-sm focus:border-primary/50"
            />
            <span class="text-ink-faint">–</span>
            <input
              type="number"
              phx-debounce="700"
              name="rating_max"
              min="0"
              max="10"
              aria-label="Nota máxima"
              placeholder="max"
              value={@filters[:rating_max]}
              class="w-full min-w-0 rounded-md border border-white/8 bg-input px-2 py-1 font-mono text-body-sm focus:border-primary/50"
            />
          </div>
        </div>

        <div>
          <p class="mb-1.5 text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
            Energia
          </p>
          <div class="grid grid-cols-[minmax(0,1fr)_auto_minmax(0,1fr)] items-center gap-1.5">
            <input
              type="number"
              phx-debounce="700"
              name="energy_min"
              min="0"
              max="100"
              aria-label="Energia mínima"
              placeholder="min"
              value={@filters[:energy_min]}
              class="w-full min-w-0 rounded-md border border-white/8 bg-input px-2 py-1 font-mono text-body-sm focus:border-primary/50"
            />
            <span class="text-ink-faint">–</span>
            <input
              type="number"
              phx-debounce="700"
              name="energy_max"
              min="0"
              max="100"
              aria-label="Energia máxima"
              placeholder="max"
              value={@filters[:energy_max]}
              class="w-full min-w-0 rounded-md border border-white/8 bg-input px-2 py-1 font-mono text-body-sm focus:border-primary/50"
            />
          </div>
        </div>

        <div :if={!@reference?}>
          <p class="mb-1.5 text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
            Faixa de BPM
          </p>
          <div class="grid grid-cols-[minmax(0,1fr)_auto_minmax(0,1fr)] items-center gap-1.5">
            <input
              type="number"
              phx-debounce="700"
              name="bpm_min"
              aria-label="BPM mínimo"
              placeholder="min"
              value={@filters[:bpm_min]}
              class="w-full min-w-0 rounded-md border border-white/8 bg-input px-2 py-1 font-mono text-body-sm focus:border-primary/50"
            />
            <span class="text-ink-faint">–</span>
            <input
              type="number"
              phx-debounce="700"
              name="bpm_max"
              aria-label="BPM máximo"
              placeholder="max"
              value={@filters[:bpm_max]}
              class="w-full min-w-0 rounded-md border border-white/8 bg-input px-2 py-1 font-mono text-body-sm focus:border-primary/50"
            />
          </div>
        </div>
      </form>
    </div>
    """
  end

  # Bind the derived values in the keyed comprehension. Local HEEx assignments
  # make every row dirty even when only one comparison opens.
  defp table_rows(tracks, path, suggestions, reference, reach, open_seam) do
    for track <- tracks do
      pitch =
        reference && TempoReference.nearest(Library.effective(track).bpm, reference.bpm, reach)

      waiting = Map.get(suggestions, track.id, %{move: nil, rename: nil})

      {track, LibraryNavigation.focus_path(path, track.id), waiting,
       track.tag_title || track.filename, pitch, open_seam == track.id}
    end
  end

  attr :tracks, :list, required: true
  attr :mixing?, :boolean, required: true
  attr :library_path, :string, required: true
  attr :return_focus, :string, default: nil
  attr :show_paths?, :boolean, default: false
  attr :sort, :any, required: true
  attr :selecting?, :boolean, required: true
  attr :selected, :any, required: true
  attr :health, :map, required: true
  attr :suggestions, :map, required: true
  attr :row_menu, :string, required: true
  attr :folder_menu, :string, required: true
  attr :tag_menu, :string, required: true
  attr :folders, :list, required: true
  attr :playing_id, :string, default: nil
  attr :reference, :map, default: nil
  attr :seams, :map, required: true
  attr :open_seam, :string, default: nil
  attr :reach, :integer, default: 6, doc: "percent of tempo each side of the reference"

  defp track_table(assigns) do
    ~H"""
    <div
      id="library-table"
      phx-hook=".LibraryKeys"
      data-reference={@reference && "#{@reference.id}/#{length(@tracks)}/#{@reach}"}
      data-reference-id={@reference && @reference.id}
      class={[
        @mixing? && "library-mix-table",
        @reference && "library-ref-table",
        @selecting? && "has-selection"
      ]}
    >
      <div class="lib-grid sticky top-0 z-10 grid items-center gap-2 border-b border-white/6 bg-base px-1.5 py-2 text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
        <span></span>
        <span></span>
        <div class="flex min-w-0 gap-3">
          <div><.sort_header field={:artist} label="Faixa" sort={@sort} /></div>
          <div :if={!@mixing?} class="hidden lg:block">
            <.sort_header field={:folder} label="Pasta" sort={@sort} />
          </div>
        </div>
        <span class="lib-release">Álbum</span>
        <div :if={@reference} class="lib-fader lib-fader-scale" aria-hidden="true">
          <span>−{@reach}%</span><span>0</span><span>+{@reach}%</span>
        </div>
        <div :if={@reference} class="lib-gap lib-gap-head" title="Batidas sem voz">
          <span>Vão</span><span>Ela sai</span><span>A outra entra</span>
        </div>
        <span :if={@mixing?} class="lib-length text-right">Dur.</span>
        <div :if={!@mixing?} class="lib-sound lib-ruler">
          <span :for={minute <- 0..3} style={"left:#{minute * 20}%"} aria-hidden="true">
            {minute}:00
          </span>
          <div class="lib-length">
            <.sort_header field={:duration} label="Duração" sort={@sort} align="right" />
          </div>
        </div>
        <.sort_header field={:bpm} label="BPM" sort={@sort} align="right" />
        <.sort_header field={:key} label="Tom" sort={@sort} />
        <span class={if @mixing?, do: "lib-mix-energy", else: "hidden libwide:block"}>
          <.sort_header
            field={:energy}
            label={if @mixing?, do: "Energia", else: "En."}
            sort={@sort}
            align={if @mixing?, do: "left", else: "right"}
          />
        </span>
        <div :if={!@mixing?} class="hidden lg:block">
          <.sort_header field={:rating} label="Nota" sort={@sort} align="right" />
        </div>
        <span class="hidden libwide:block">
          <.sort_header field={:loudness} label="Vol. dB" sort={@sort} align="right" />
        </span>
        <div :if={!@mixing?} class="hidden lg:block">
          <.sort_header field={:state} label="Estado" sort={@sort} align="right" />
        </div>
        <span :if={@mixing?} class="lib-mix-related">Faixas parecidas</span>
        <span></span>
      </div>
      <div
        :for={
          {track, return_path, waiting, title, pitch, open?} <-
            table_rows(@tracks, @library_path, @suggestions, @reference, @reach, @open_seam)
        }
        :key={track.id}
        id={"library-track-#{track.id}"}
        data-row={track.id}
        class={[
          "lib-grid lib-row grid items-center gap-2 rounded-md px-1.5 py-1",
          cond do
            track.id == @playing_id -> "bg-primary/15 ring-1 ring-primary/40"
            @reference && track.id == @reference.id -> "lib-ref-row"
            row_selected?(@selected, track.id) -> "bg-primary/10"
            true -> "hover:bg-surface-2"
          end
        ]}
      >
        <button
          type="button"
          phx-click="toggle_select"
          phx-value-id={track.id}
          data-select={track.id}
          aria-pressed={to_string(row_selected?(@selected, track.id))}
          class="lib-check flex items-center justify-center"
          aria-label={"Selecionar #{title}"}
          title="Selecionar. Shift+clique marca o intervalo."
        >
          <span class={[
            "flex size-[18px] items-center justify-center rounded-[5px] border booth-feedback",
            row_selected?(@selected, track.id) && "border-primary bg-primary-deep text-white",
            !row_selected?(@selected, track.id) && "border-white/20 hover:border-white/40"
          ]}>
            <span
              :if={row_selected?(@selected, track.id)}
              class="hero-check-mini size-3"
              aria-hidden="true"
            />
          </span>
        </button>
        <.cover_play
          src={cover_src(track)}
          artist={track.tag_artist}
          size={28}
          play_src={~p"/audio/#{track.id}"}
          track_id={track.id}
          preview={true}
          playing?={track.id == @playing_id}
        />
        <div class="relative min-w-0">
          <div class="flex min-w-0 items-center gap-1.5">
            <.link
              id={"library-title-#{track.id}"}
              data-library-return={return_path}
              navigate={track_path(track.id, return_path)}
              class={[
                "line-clamp-2 min-w-0 break-words text-body-lg font-semibold leading-tight text-ink hover:text-primary hover:underline",
                track.id == @return_focus && "library-return-anchor"
              ]}
              title={title}
            >
              {title}
            </.link>
            <RecordOpening.source track={track} />
            <.gold_control track={track} title={title} />
            <span
              :if={track.source_playlist == "recorte"}
              role="img"
              aria-label="Recorte — gravada por você a partir de um set importado"
              title="Recorte — gravada por você a partir de um set importado"
              class="inline-flex shrink-0 items-center rounded-full bg-primary/15 px-1.5 py-px text-primary-soft"
            >
              <span class="hero-scissors size-3" aria-hidden="true" />
            </span>
          </div>
          <%!-- The artist keeps its width up to the line, less the room of "+ tag";
          the tags take what is left (`.lib-tags`). --%>
          <div class="flex min-w-0 items-center gap-1.5">
            <p
              :if={track.tag_artist not in [nil, ""]}
              class="lib-artist max-w-[calc(100%-2.75rem)] shrink-0 truncate text-body-sm text-ink-muted"
              title={track.tag_artist}
            >
              {track.tag_artist}
            </p>
            <p :if={track.tag_artist in [nil, ""]} class="shrink-0 text-body-sm text-amber">
              sem artista
            </p>
            <.folder_cell
              :if={!@mixing? and is_nil(waiting.move)}
              track={track}
              open?={@folder_menu == track.id}
              folders={@folders}
            />
            <div :if={track.tags not in [nil, []]} class="lib-tags">
              <span
                :for={tag <- track.tags}
                class={[
                  "rounded-xs px-1 text-caption",
                  if(Health.defect_tag?(tag),
                    do: "-order-1 shrink-0 bg-coral/15 text-coral-soft",
                    else: "max-w-28 truncate bg-white/6 text-ink-secondary"
                  )
                ]}
                data-defect={Health.defect_tag?(tag)}
                title={"Tag #{tag}"}
              >
                {tag}
              </span>
            </div>
            <button
              type="button"
              id={"library-tag-trigger-#{track.id}"}
              phx-click="tag_menu_toggle"
              phx-value-id={track.id}
              aria-expanded={to_string(@tag_menu == track.id)}
              aria-label={"Tags de #{title}"}
              class="lib-reveal shrink-0 rounded-xs px-1 text-caption text-ink-muted hover:bg-white/8 hover:text-ink"
            >
              + tag
            </button>
          </div>
          <%!-- Rows under the desk width have no state column: the gravest problem
          takes a line of its own so a flagged track never looks healthy. --%>
          <div
            :if={Map.get(@health, track.id, []) != []}
            class="mt-0.5 flex lg:hidden"
            data-health-compact
          >
            <.health_chips
              problems={Map.get(@health, track.id, [])}
              max={1}
              click="toggle_problem"
            />
          </div>
          <.tag_menu :if={@tag_menu == track.id} track={track} title={title} />
          <.folder_cell
            :if={!@mixing? and waiting.move != nil}
            track={track}
            open?={@folder_menu == track.id}
            folders={@folders}
            suggestion={waiting.move}
          />
          <.suggestion_offer
            :if={waiting.rename}
            suggestion={waiting.rename}
            label="Renomear para"
            title={title}
          >
            <span class="min-w-0 font-mono text-ink-secondary [overflow-wrap:anywhere]">
              {waiting.rename.to_filename}
            </span>
          </.suggestion_offer>
        </div>
        <span
          class="lib-release min-w-0 truncate text-body text-ink-secondary"
          title={track.tag_album}
        >
          {track.tag_album}
        </span>
        <.tempo_fader :if={pitch} pitch={pitch} />
        <BeatgridWeb.Seam.gap
          :if={@reference}
          reference={@reference}
          track={track}
          reading={@seams[track.id]}
          open={open?}
        />
        <span
          :if={@mixing?}
          class="lib-length text-right font-mono text-body-sm tabular-nums text-ink-secondary"
        >
          {length_label(track)}
        </span>
        <.row_wave :if={!@mixing?} track={track} />
        <span class="lib-tempo text-right font-mono text-body text-primary">
          <span :if={pitch && elem(pitch, 0) != :original} class="text-ink-secondary">
            {if elem(pitch, 0) == :half, do: "½", else: "2×"}
          </span>
          {bpm(track)}
        </span>
        <div :if={@reference} class="flex min-w-0 items-center gap-2">
          <.camelot_seal value={camelot(track)} />
          <span class="truncate text-caption text-ink-muted">
            {key_relation(@reference.camelot, camelot(track))}
          </span>
        </div>
        <.camelot_seal :if={!@reference} value={camelot(track)} />
        <.row_energy value={energy_pct(track)} mixing?={@mixing?} />
        <div :if={!@mixing?} class="hidden text-right lg:block">
          <button
            type="button"
            phx-click="rating_open"
            phx-value-id={track.id}
            disabled={@selecting?}
            aria-label={
              if is_integer(track.rating),
                do: "Nota #{track.rating} de #{title}. Mudar.",
                else: "Dar nota a #{title}"
            }
            title="Dar nota. Com a linha marcada, as teclas 0 a 9 também dão."
            class="booth-feedback min-h-6 min-w-7 rounded-sm text-right"
          >
            <.rating_badge :if={is_integer(track.rating)} value={track.rating} />
            <span :if={!is_integer(track.rating)} class="lib-reveal text-caption text-ink-muted">
              nota
            </span>
          </button>
        </div>
        <div class="hidden text-right libwide:block">
          <span
            :if={track.loudness_lufs}
            class="text-ink-secondary font-mono text-caption tabular-nums"
            title={format_lufs(track.loudness_lufs)}
          >
            {gain_value(track)}
          </span>
        </div>
        <%!-- One line of chips keeps the row at its height: one chip where the
        column is narrow, two in the wide list. --%>
        <div :if={!@mixing?} class="lib-state hidden min-w-0 justify-end lg:flex">
          <span
            :for={{max, shown} <- [{1, "libwide:hidden"}, {2, "hidden libwide:inline-flex"}]}
            class={shown}
          >
            <.health_chips
              problems={Map.get(@health, track.id, [])}
              max={max}
              click="toggle_problem"
            />
          </span>
        </div>
        <button
          :if={@mixing?}
          type="button"
          phx-click="similar_to"
          phx-value-track_id={track.id}
          disabled={similar_filters(track) == %{}}
          aria-label={"Buscar faixas parecidas com #{title}"}
          class="lib-mix-related booth-press items-center gap-1.5 justify-self-start rounded-sm py-1 px-1.5 text-body-sm font-medium text-ink-secondary hover:bg-white/6 hover:text-ink disabled:text-ink-disabled"
        >
          <span class="hero-arrows-right-left size-3.5 shrink-0" aria-hidden="true" /> Parecidas
        </button>
        <button
          :if={@mixing?}
          type="button"
          phx-click="refer"
          phx-value-id={track.id}
          aria-pressed={to_string(@reference != nil and @reference.id == track.id)}
          aria-label={"Ver o que casa com #{title}"}
          title="Ver o que casa com ela (R)"
          class="lib-refer booth-feedback booth-press size-7 place-items-center rounded-md text-ink-muted hover:bg-white/6 hover:text-ink aria-pressed:text-primary-soft"
        >
          <span class="hero-viewfinder-circle size-4" aria-hidden="true" />
        </button>
        <.row_menu
          track={track}
          mixing?={@mixing?}
          open?={@row_menu == track.id}
          selecting?={@selecting?}
          folders={@folders}
          return_path={return_path}
        />
        <BeatgridWeb.Seam.comparison
          :if={@reference && open?}
          outgoing={@reference.track}
          incoming={track}
          reading={@seams[track.id]}
        />
        <p
          :if={@show_paths?}
          class="col-start-3 col-end-[-1] min-w-0 break-words font-mono text-body-sm leading-relaxed text-ink-secondary [overflow-wrap:anywhere]"
        >
          {track.rel_path}
        </p>
      </div>
    </div>
    """
  end

  attr :reference, :map, required: true
  attr :filters, :map, required: true
  attr :count, :integer, required: true

  attr :reading, :any, required: true

  defp reference_bar(assigns) do
    ~H"""
    <div
      id="library-reference"
      role="group"
      aria-label="Referência"
      class="flex shrink-0 flex-wrap items-center gap-x-4 gap-y-2 border-b border-white/6 bg-primary/10 px-3 py-2 text-body lg:px-5"
    >
      <p class="min-w-0 flex-1 text-ink-secondary [overflow-wrap:anywhere]">
        O que casa com
        <span class="font-semibold text-ink">{@reference.track.tag_title || @reference.track.filename}</span>
        <span class="whitespace-nowrap font-mono text-body-sm tabular-nums">
          {round(@reference.bpm)} BPM{@reference.camelot && " · #{@reference.camelot}"}
        </span>
        <span :if={@reading && is_nil(@reading.out_beats)} class="block text-body-sm text-ink-muted">Sem medida da última voz da referência.</span>
      </p>
      <span role="status" class="font-mono text-body-sm tabular-nums text-ink-secondary">
        {max(@count - 1, 0)} {if @count == 2, do: "faixa", else: "faixas"}
      </span>
      <div role="group" aria-label="Alcance do pitch" class="lib-segments">
        <button
          :for={span <- ~w(6 10 16)}
          type="button"
          phx-click="reference_span"
          phx-value-span={span}
          aria-pressed={to_string((@filters[:span] || "6") == span)}
        >
          ±{span}%
        </button>
      </div>
      <div :if={@reference.camelot} role="group" aria-label="Tom" class="lib-segments">
        <button
          type="button"
          phx-click="reference_any_key"
          phx-value-any="false"
          aria-pressed={to_string(!@filters[:any_key])}
        >
          Casa no tom
        </button>
        <button
          type="button"
          phx-click="reference_any_key"
          phx-value-any="true"
          aria-pressed={to_string(@filters[:any_key] == true)}
        >
          Qualquer tom
        </button>
      </div>
      <button
        type="button"
        phx-click="release_reference"
        class="booth-feedback rounded-sm px-1.5 py-1 text-body-sm font-semibold text-primary-soft hover:underline"
      >
        Soltar
      </button>
    </div>
    """
  end

  attr :pitch, :any, required: true

  defp tempo_fader(%{pitch: {pulse, delta, position}} = assigns) do
    assigns =
      assign(assigns,
        pulse: pulse,
        label: signed_tempo(round(delta)),
        at: position |> max(-1.0) |> min(1.0) |> Float.round(3)
      )

    ~H"""
    <div class="lib-fader" style={"--at:#{@at}"}>
      <span class="lib-fader-label">
        {@label}<span class="block text-caption text-ink-muted">BPM</span><span class="sr-only">{case @pulse do
          :half -> " em relação à metade do andamento da referência"
          :double -> " em relação ao dobro do andamento da referência"
          :original -> " em relação à referência"
        end}</span>
      </span>
      <span class="lib-fader-lane" aria-hidden="true"></span>
    </div>
    """
  end

  # The ruler of every wave in the table (RULER_MS in library_waves.js).
  @ruler_ms 300_000

  attr :track, :map, required: true

  # The recording itself in the row, in its folder's color. The hook draws it; the length is
  # text, at the point where the sound ends.
  defp row_wave(assigns) do
    ~H"""
    <div
      class="lib-sound"
      style={[
        "--at:#{min(1.0, (@track.duration_ms || 0) / ruler_ms())};",
        if(@track.genre_folder, do: "color:#{folder_color(@track.genre_folder)}", else: "")
      ]}
    >
      <div
        id={"library-wave-#{@track.id}"}
        phx-update="ignore"
        class="lib-wave"
        aria-hidden="true"
        data-src={"/audio/#{@track.id}"}
        data-levels={wave_path(@track)}
        data-ms={@track.duration_ms || 0}
        data-marks={wave_marks(@track)}
      >
      </div>
      <span class="lib-length">{length_label(@track)}</span>
    </div>
    """
  end

  defp ruler_ms, do: @ruler_ms

  defp wave_marks(track) do
    Jason.encode!(
      for %{"ms" => ms, "type" => type} = mark <- track.cue_points || [],
          do: %{ms: ms, type: type, label: mark["label"]}
    )
  end

  defp length_label(%{duration_ms: ms}) when is_integer(ms) and ms > 0, do: format_ms(ms)
  defp length_label(_track), do: nil

  # The suggested gain as the bare number; the unit lives in the column header.
  defp gain_value(track) do
    track.loudness_lufs
    |> Loudness.gain_db(track.true_peak_dbtp)
    |> format_gain()
    |> String.replace_suffix(" dB", "")
  end

  defp key_legend(reference) do
    [
      {"J K", "linha"},
      {"0–9", "nota"},
      {"G", "Ouro"},
      {"T", "tag"},
      {"D", "com defeito"},
      {"X", "seleciona"},
      {"R", "o que casa"},
      {"S", "pôr no set"},
      {"Espaço", "prévia"}
    ] ++ if(reference, do: [{"P", "ouvir a emenda"}], else: [])
  end

  defp filter_action_class,
    do:
      "inline-flex min-h-9 items-center rounded-sm border border-white/10 bg-input px-2 py-1 text-body-sm font-semibold text-ink-secondary hover:text-ink sm:min-h-7"

  defp offer_button_class(:accept),
    do:
      "booth-feedback booth-press rounded-xs border border-primary/40 bg-primary/15 px-1.5 py-0.5 text-caption font-semibold text-primary hover:bg-primary/25"

  defp offer_button_class(:plain),
    do:
      "booth-feedback booth-press rounded-xs border border-white/10 bg-input px-1.5 py-0.5 text-caption font-semibold text-ink-secondary hover:text-ink"

  # Ouro on the row: a candidate asks its question with two answers; a confirmed
  # star undoes with a click. A track that is not Ouro shows nothing (G marks it).
  attr :track, :map, required: true
  attr :title, :string, required: true

  defp gold_control(assigns) do
    {gold?, reason} = Library.gold(assigns.track)
    assigns = assign(assigns, gold?: gold?, candidate?: reason == :raro_candidato)

    ~H"""
    <span
      :if={@candidate?}
      role="group"
      aria-label={"Ouro a confirmar em #{@title}"}
      class="inline-flex shrink-0 items-center gap-0.5"
    >
      <button
        type="button"
        phx-click="set_gold"
        phx-value-id={@track.id}
        phx-value-gold="true"
        aria-label={"Confirmar Ouro de #{@title}"}
        title="Candidata a Ouro. Confirmar."
        class="booth-feedback booth-press inline-flex items-center gap-0.5 rounded-xs bg-amber/15 px-1 py-px text-caption font-semibold text-amber hover:bg-gold/20 hover:text-gold"
      >
        <span class="hero-star-solid size-3" aria-hidden="true" /><span aria-hidden="true">?</span>
      </button>
      <button
        type="button"
        phx-click="set_gold"
        phx-value-id={@track.id}
        phx-value-gold="false"
        aria-label={"#{@title} não é Ouro"}
        title="Não é Ouro."
        class="booth-feedback booth-press inline-flex items-center rounded-xs px-0.5 py-px text-ink-muted hover:bg-white/8 hover:text-ink"
      >
        <span class="hero-x-mark-mini size-3" aria-hidden="true" />
      </button>
    </span>
    <button
      :if={@gold? and not @candidate?}
      type="button"
      phx-click="toggle_gold"
      phx-value-id={@track.id}
      aria-pressed="true"
      aria-label={"Ouro. Tirar o selo de #{@title}"}
      title="Ouro. Clique para tirar o selo."
      class="booth-feedback booth-press inline-flex shrink-0 items-center rounded-full bg-gold/20 px-1.5 py-px text-gold"
    >
      <span class="hero-star-solid size-3" aria-hidden="true" />
    </button>
    """
  end

  attr :track, :map, required: true
  attr :title, :string, required: true

  defp tag_menu(assigns) do
    ~H"""
    <div
      class="fixed inset-0 z-30"
      phx-click="close_tag_menu"
      phx-window-keydown="close_tag_menu"
      phx-key="Escape"
      aria-hidden="true"
    >
    </div>
    <div
      id={"library-tag-actions-#{@track.id}"}
      data-popover
      role="group"
      aria-label={"Tags de #{@title}"}
      phx-mounted={JS.focus_first()}
      phx-remove={JS.focus(to: "#library-tag-trigger-#{@track.id}")}
      class="booth-disclosure absolute left-0 top-full z-40 mt-1 w-60 max-w-[calc(100vw-2rem)] rounded-lg border border-white/10 bg-surface p-2 shadow-xl shadow-black/40"
    >
      <form id={"library-tag-form-#{@track.id}"} phx-submit="add_tag" class="flex gap-1.5">
        <input type="hidden" name="track_id" value={@track.id} />
        <input
          type="text"
          name="tag"
          list="library-tag-options"
          autocomplete="off"
          aria-label="Nova tag"
          placeholder="Nova tag…"
          class="min-w-0 flex-1 rounded-md border border-white/10 bg-input px-2 py-1 text-body-sm placeholder:text-ink-faint"
        />
        <button
          type="submit"
          class="booth-press rounded-md bg-primary-deep px-2 text-body-sm font-semibold text-white"
        >
          Adicionar
        </button>
      </form>
      <div :if={@track.tags not in [nil, []]} class="mt-2 flex flex-wrap gap-1">
        <button
          :for={tag <- @track.tags}
          type="button"
          phx-click="remove_tag"
          phx-value-track_id={@track.id}
          phx-value-tag={tag}
          aria-label={"Remover tag #{tag}"}
          class="inline-flex items-center gap-1 rounded-xs bg-white/6 px-1.5 py-0.5 text-caption text-ink-secondary hover:text-ink"
        >
          {tag} <span class="hero-x-mark-mini size-3" aria-hidden="true" />
        </button>
      </div>
    </div>
    """
  end

  # A pending suggestion on its row. Nothing moves until Aceitar is clicked, and
  # the click goes through the same apply job as Revisão.
  attr :suggestion, :map, required: true
  attr :label, :string, required: true
  attr :title, :string, required: true
  attr :other, :string, default: nil, doc: "track id whose folder picker 'Outra…' opens"
  slot :inner_block, required: true

  defp suggestion_offer(assigns) do
    ~H"""
    <div
      role="group"
      aria-label={"#{@label}: sugestão para #{@title}"}
      data-suggestion={@suggestion.id}
      class="mt-0.5 flex min-w-0 flex-wrap items-center gap-1 text-caption text-ink-muted"
    >
      <span>{@label}</span>
      {render_slot(@inner_block)}
      <button
        type="button"
        phx-click="accept_suggestion"
        phx-value-id={@suggestion.id}
        phx-disable-with="…"
        class={offer_button_class(:accept)}
      >
        Aceitar
      </button>
      <button
        type="button"
        phx-click="reject_suggestion"
        phx-value-id={@suggestion.id}
        class={offer_button_class(:plain)}
      >
        Recusar
      </button>
      <button
        :if={@other}
        type="button"
        phx-click="folder_menu_toggle"
        phx-value-id={@other}
        class={offer_button_class(:plain)}
      >
        Outra…
      </button>
    </div>
    """
  end

  # The "Pasta" column: the current folder (or a subtle placeholder when unfiled)
  # as a button that opens a compact popover to move the track — right where the
  # folder is shown, reusing the same `move_track` the ⋯ menu uses. A backdrop
  # closes it on an outside click. Nothing extra shows until you click, so rows
  # stay clean.
  attr :track, :map, required: true
  attr :open?, :boolean, required: true
  attr :folders, :list, required: true
  attr :suggestion, :map, default: nil

  defp folder_cell(assigns) do
    ~H"""
    <div class="lib-folder relative hidden shrink-0">
      <.folder_offer
        :if={@suggestion && is_nil(@track.genre_folder)}
        suggestion={@suggestion}
        track={@track}
        open?={@open?}
      />
      <button
        :if={is_nil(@suggestion) || @track.genre_folder}
        type="button"
        id={"library-folder-trigger-#{@track.id}"}
        phx-click="folder_menu_toggle"
        phx-value-id={@track.id}
        aria-expanded={to_string(@open?)}
        aria-controls={@open? && "library-folder-actions-#{@track.id}"}
        aria-label={"Mudar pasta de #{@track.tag_title || @track.filename} (#{folder_label(@track.genre_folder)})"}
        class="group/fld inline-flex min-h-6 max-w-full items-center gap-1 rounded-sm text-left"
        title={if @track.genre_folder, do: "Mudar a pasta", else: "Sem pasta. Escolher uma."}
      >
        <.folder_badge :if={@track.genre_folder} folder={@track.genre_folder} />
        <span :if={is_nil(@track.genre_folder)} class="lib-reveal text-caption text-ink-muted">
          pasta
        </span>
        <span
          class="hero-chevron-down size-3 shrink-0 text-ink-faint opacity-0 group-hover/fld:opacity-100 group-focus-visible/fld:opacity-100 group-aria-expanded/fld:opacity-100"
          aria-hidden="true"
        />
      </button>
      <.suggestion_offer
        :if={@suggestion && @track.genre_folder}
        suggestion={@suggestion}
        label="→"
        title={@track.tag_title || @track.filename}
        other={@track.id}
      >
        <.folder_badge folder={@suggestion.to_genre_folder} />
        <span
          :if={is_number(@suggestion.confidence)}
          class="font-mono tabular-nums"
          title="Confiança da sugestão"
        >
          {round(@suggestion.confidence * 100)}%
        </span>
      </.suggestion_offer>
      <%= if @open? do %>
        <div
          class="fixed inset-0 z-30"
          phx-click="close_folder_menu"
          phx-window-keydown="close_folder_menu"
          phx-key="Escape"
          aria-hidden="true"
        >
        </div>
        <div
          id={"library-folder-actions-#{@track.id}"}
          data-popover
          role="group"
          aria-label="Mover para outra pasta"
          phx-hook=".RowMenuPlacement"
          phx-mounted={JS.focus_first()}
          phx-remove={JS.focus(to: "#library-folder-trigger-#{@track.id}")}
          class="booth-disclosure absolute left-0 top-7 z-40 max-h-64 w-48 overflow-auto rounded-lg border border-white/10 bg-surface py-1 shadow-xl shadow-black/40"
        >
          <p class="px-3 pt-1.5 pb-1 text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
            Mover para
          </p>
          <button
            :for={folder <- @folders}
            :if={folder.key != @track.genre_folder}
            type="button"
            phx-click="move_track"
            phx-value-track_id={@track.id}
            phx-value-to={folder.key}
            class="flex w-full items-center gap-2 px-3 py-1.5 text-left text-body-sm text-ink-secondary hover:bg-white/6 hover:text-ink"
          >
            <span
              class="size-2 shrink-0 rounded-full"
              style={"background:#{folder_color(folder.key)}"}
            />
            <span class="min-w-0 break-words [overflow-wrap:anywhere]">{folder.display_name}</span>
          </button>
        </div>
      <% end %>
    </div>
    """
  end

  # A track with no folder yet shows the suggested one in its place, on the same two
  # lines as the title, so the row keeps its height. The badge opens the other folders.
  attr :suggestion, :map, required: true
  attr :track, :map, required: true
  attr :open?, :boolean, required: true

  defp folder_offer(assigns) do
    assigns = assign(assigns, :title, assigns.track.tag_title || assigns.track.filename)

    ~H"""
    <div
      role="group"
      aria-label={"Pasta sugerida para #{@title}"}
      data-suggestion={@suggestion.id}
      class="min-w-0"
    >
      <button
        type="button"
        id={"library-folder-trigger-#{@track.id}"}
        phx-click="folder_menu_toggle"
        phx-value-id={@track.id}
        aria-expanded={to_string(@open?)}
        aria-controls={@open? && "library-folder-actions-#{@track.id}"}
        aria-label={"Escolher outra pasta para #{@title} (sugerida: #{folder_label(@suggestion.to_genre_folder)})"}
        title="Pasta sugerida. Clique para escolher outra."
        class="flex max-w-full rounded-sm border border-dashed border-white/25 text-left hover:border-white/50"
      >
        <.folder_badge folder={@suggestion.to_genre_folder} />
      </button>
      <span class="mt-0.5 flex items-center gap-2 text-caption">
        <span
          :if={is_number(@suggestion.confidence)}
          class="font-mono tabular-nums text-ink-muted"
          title="Confiança da sugestão"
        >
          {round(@suggestion.confidence * 100)}%
        </span>
        <button
          type="button"
          phx-click="accept_suggestion"
          phx-value-id={@suggestion.id}
          phx-disable-with="…"
          class="booth-feedback rounded-xs font-semibold text-primary hover:underline"
        >
          Aceitar
        </button>
        <button
          type="button"
          phx-click="reject_suggestion"
          phx-value-id={@suggestion.id}
          class="booth-feedback rounded-xs font-semibold text-ink-secondary hover:underline"
        >
          Recusar
        </button>
      </span>
    </div>
    """
  end

  defp track_path(id, return_path), do: ~p"/track/#{id}?#{%{library: return_path}}"

  # The per-row ⋯ popover: move-to-folder, "Parecidas", and open. A full-screen
  # backdrop (rendered only when open) closes it on an outside click.
  attr :track, :map, required: true
  attr :open?, :boolean, required: true
  attr :folders, :list, required: true
  attr :return_path, :string, required: true
  attr :selecting?, :boolean, required: true
  attr :mixing?, :boolean, required: true

  defp row_menu(assigns) do
    ~H"""
    <div class="relative flex justify-end">
      <button
        type="button"
        id={"library-row-trigger-#{@track.id}"}
        phx-click="row_menu_toggle"
        phx-value-id={@track.id}
        aria-expanded={to_string(@open?)}
        aria-controls={@open? && "library-row-actions-#{@track.id}"}
        class={[
          "flex size-7 items-center justify-center rounded-md booth-feedback",
          @open? && "bg-white/10 text-ink",
          !@open? && "text-ink-muted hover:bg-white/8 hover:text-ink"
        ]}
        title="Ações"
        aria-label={"Ações de #{@track.tag_title || @track.filename}"}
      >
        <span class="hero-ellipsis-horizontal size-4" aria-hidden="true" />
      </button>
      <%= if @open? do %>
        <div
          class="fixed inset-0 z-30"
          phx-click="close_row_menu"
          phx-window-keydown="close_row_menu"
          phx-key="Escape"
          aria-hidden="true"
        >
        </div>
        <div
          id={"library-row-actions-#{@track.id}"}
          data-popover
          role="group"
          aria-label={"Ações de #{@track.tag_title || @track.filename}"}
          phx-hook=".RowMenuPlacement"
          phx-mounted={
            if @selecting?,
              do: JS.focus_first(),
              else: JS.focus(to: "#library-row-actions-#{@track.id} [phx-value-n][aria-pressed=true]")
          }
          phx-remove={JS.focus(to: "#library-row-trigger-#{@track.id}")}
          class="booth-disclosure absolute right-0 top-8 z-40 max-h-64 w-60 max-w-[calc(100vw-2rem)] overflow-y-auto overscroll-contain rounded-lg border border-white/10 bg-surface py-1 shadow-xl shadow-black/40"
        >
          <div :if={!@selecting?} class="mb-1 border-b border-white/8 px-2 py-2">
            <p class="mb-1 text-caption font-semibold text-ink-secondary">Nota</p>
            <.rating_control compact event="rate_track" track_id={@track.id} value={@track.rating} />
          </div>
          <div class="lg:hidden">
            <p class="px-3 pt-1.5 pb-1 text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
              Mover para
            </p>
            <button
              :for={folder <- @folders}
              :if={folder.key != @track.genre_folder}
              type="button"
              phx-click="move_track"
              phx-value-track_id={@track.id}
              phx-value-to={folder.key}
              class="flex w-full items-center gap-2 px-3 py-1.5 text-left text-body-sm text-ink-secondary hover:bg-white/6 hover:text-ink"
            >
              <span
                class="size-2 shrink-0 rounded-full"
                style={"background:#{folder_color(folder.key)}"}
              />
              <span class="min-w-0 break-words [overflow-wrap:anywhere]">{folder.display_name}</span>
            </button>
            <div class="my-1 border-t border-white/8"></div>
          </div>
          <button
            type="button"
            phx-click="similar_to"
            phx-value-track_id={@track.id}
            disabled={similar_filters(@track) == %{}}
            class={[
              "flex w-full items-center px-3 py-1.5 text-left text-body-sm text-ink-secondary hover:bg-white/6 hover:text-ink",
              @mixing? && "lg:hidden"
            ]}
          >
            Buscar faixas parecidas
          </button>
          <button
            type="button"
            phx-click="refer"
            phx-value-id={@track.id}
            class="flex w-full items-center px-3 py-1.5 text-left text-body-sm text-ink-secondary hover:bg-white/6 hover:text-ink"
          >
            Ver o que casa com ela
          </button>
          <.link
            data-library-return={@return_path}
            navigate={track_path(@track.id, @return_path)}
            class="flex w-full items-center px-3 py-1.5 text-body-sm text-ink-secondary hover:bg-white/6 hover:text-ink"
          >
            Abrir ficha
          </.link>
        </div>
      <% end %>
    </div>
    """
  end

  # A clickable column header. The active column shows its direction arrow and
  # brightens; the rest reveal a faint ↕ affordance on hover.
  attr :field, :atom, required: true
  attr :label, :string, required: true
  attr :sort, :any, required: true
  attr :align, :string, default: "left"

  defp sort_header(assigns) do
    {active_field, dir} = assigns.sort
    active? = active_field == assigns.field

    assigns =
      assign(assigns,
        active?: active?,
        direction: if(dir == :asc, do: "crescente", else: "decrescente"),
        arrow:
          if(active?,
            do: if(dir == :asc, do: "hero-chevron-up-mini", else: "hero-chevron-down-mini"),
            else: "hero-arrows-up-down"
          )
      )

    ~H"""
    <button
      type="button"
      phx-click="sort"
      phx-value-by={@field}
      aria-label={
        if @active?, do: "#{@label}, ordem #{@direction}. Inverter.", else: "Ordenar por #{@label}"
      }
      class={[
        "group flex w-full min-w-0 items-center gap-1 uppercase tracking-wider booth-feedback",
        @align == "right" && "justify-end",
        @active? && "text-ink",
        !@active? && "text-ink-faint hover:text-ink-muted"
      ]}
    >
      <span class={@align == "right" && "order-last"}>{@label}</span>
      <span
        aria-hidden="true"
        class={[
          @arrow,
          "size-3 shrink-0",
          @active? && "text-primary opacity-100",
          !@active? && "opacity-0 group-hover:opacity-60 group-focus-visible:opacity-100"
        ]}
      />
    </button>
    """
  end

  attr :filtered?, :boolean, required: true

  defp empty_state(assigns) do
    ~H"""
    <div
      id={if @filtered?, do: "library-empty-filtered", else: "library-empty"}
      phx-remove={
        JS.focus(to: "#library-workspace:has(#library-empty-clear:focus) #library-search-input")
      }
      class="flex flex-col items-center justify-center gap-3 px-4 py-16 text-center"
    >
      <span :if={!@filtered?} class="hero-musical-note size-8 text-ink-faint" aria-hidden="true" />
      <p class="text-body text-ink-muted">
        {if @filtered?,
          do: "Nenhuma faixa com esses filtros.",
          else: "Ainda não há faixas na biblioteca."}
      </p>
      <button
        :if={@filtered?}
        id="library-empty-clear"
        type="button"
        phx-click={JS.focus() |> JS.push("clear_filters")}
        class="rounded-md border border-white/10 bg-input px-3 py-2 text-body-sm text-ink hover:bg-white/8"
      >
        Limpar filtros
      </button>
      <.link
        :if={!@filtered?}
        navigate={~p"/importados?origem=local"}
        class="rounded-md bg-primary-deep px-3 py-2 text-body-sm font-semibold text-white"
      >
        Importar arquivos
      </.link>
      <.link
        :if={!@filtered?}
        id="library-empty-links"
        navigate={~p"/importados"}
        class="text-body-sm font-semibold text-primary hover:underline"
      >
        Importar do YouTube ou do Spotify
      </.link>
    </div>
    """
  end

  # Confirmation bar around a move: "movendo…" while the worker runs, then the
  # result carrying the batch_id behind a "Desfazer", then "desfazendo…".
  attr :toast, :any, required: true

  defp incomplete_undo(socket) do
    socket
    |> assign(move_toast: nil)
    |> put_flash(:error, "Não consegui desfazer a movimentação inteira. Confira as pastas.")
    |> load_tracks()
  end

  defp move_toast(assigns) do
    {label, undoable} =
      case assigns.toast do
        {:moving, n} ->
          {"Movimentação solicitada · #{track_count(n)}", false}

        {:undoing, _batch_id} ->
          {"Desfazendo o último lote…", false}

        {:applying, n} ->
          {"#{queued_label(n)} na fila para aplicar." <> quiet_note(), false}

        {:applied, n, failed, _batch_id} ->
          {suggestion_label(n) <> " no disco." <> not_applied_label(failed), n > 0}

        {:moved, n, failed, _batch_id} ->
          {moved_label(n, failed), n > 0}
      end

    assigns = assign(assigns, label: label, undoable: undoable)

    ~H"""
    <div class="flex shrink-0 items-center justify-between gap-3 border-b border-primary/30 bg-primary/10 px-3 py-2 lg:px-5">
      <p class="text-body-sm text-ink">
        {@label}
      </p>
      <div class="flex items-center gap-3">
        <button
          :if={@undoable}
          phx-click="undo_move"
          class="rounded-md border border-primary/40 bg-primary/15 px-2.5 py-1 text-body-sm font-semibold text-primary hover:bg-primary/25"
        >
          Desfazer
        </button>
        <button
          phx-click="dismiss_move_toast"
          aria-label="Fechar aviso"
          class="text-body-sm text-ink-muted hover:text-ink"
        >
          <span class="hero-x-mark-mini size-3.5" aria-hidden="true" />
        </button>
      </div>
    </div>
    """
  end

  defp queued_label(1), do: "1 sugestão"
  defp queued_label(n), do: "#{n} sugestões"

  defp suggestion_label(1), do: "1 sugestão aplicada"
  defp suggestion_label(n), do: "#{n} sugestões aplicadas"

  defp not_applied_label(0), do: ""
  defp not_applied_label(1), do: " 1 falhou e continua em Revisão."
  defp not_applied_label(n), do: " #{n} falharam e continuam em Revisão."

  # Quiet mode holds suggestion application while a set plays; say so instead of looking stuck.
  defp quiet_note, do: if(QuietMode.active?(), do: " Roda quando o set parar.", else: "")

  attr :toast, :map, required: true

  defp job_toast(assigns) do
    {_action, _button, work} = List.keyfind(@fixes, assigns.toast.action, 0)

    text =
      case assigns.toast.queued do
        0 -> "#{work}: nada novo para enfileirar nesta seleção."
        n -> "#{work} na fila para #{track_count(n)}."
      end

    assigns = assign(assigns, text: text, gain?: assigns.toast.action == "gain")

    ~H"""
    <div
      id="library-job-toast"
      role="status"
      class="flex shrink-0 flex-wrap items-center justify-between gap-3 border-b border-primary/30 bg-primary/10 px-3 py-2 lg:px-5"
    >
      <p class="text-body-sm text-ink">
        {@text}
        <span :if={@gain? and @toast.queued > 0}>
          O original de cada arquivo fica em _Backups/Gain e o lote se desfaz em Manutenção.
        </span>
      </p>
      <div class="flex items-center gap-3">
        <.link
          :if={@gain? and @toast.queued > 0}
          navigate={~p"/manutencao"}
          class="text-body-sm font-semibold text-primary hover:underline"
        >
          Manutenção
        </.link>
        <.link navigate={~p"/jobs"} class="text-body-sm font-semibold text-primary hover:underline">
          Fila de tarefas
        </.link>
        <button
          phx-click="dismiss_job_toast"
          aria-label="Fechar aviso"
          class="text-body-sm text-ink-muted hover:text-ink"
        >
          <span class="hero-x-mark-mini size-3.5" aria-hidden="true" />
        </button>
      </div>
    </div>
    """
  end

  attr :toast, :map, required: true

  defp set_toast(assigns) do
    ~H"""
    <div
      id="library-set-toast"
      role="status"
      class="flex shrink-0 flex-wrap items-center justify-between gap-3 border-b border-primary/30 bg-primary/10 px-3 py-2 lg:px-5"
    >
      <p class="text-body-sm text-ink">
        {cond do
          @toast.undone? -> "#{track_count(length(@toast.added))} fora de"
          @toast.added == [] -> "Nada novo em"
          true -> "#{track_count(length(@toast.added))} em"
        end} “{@toast.set.name}”.
        <span :if={@toast.already > 0 and !@toast.undone?} class="text-ink-secondary">
          {track_count(@toast.already)} já {if @toast.already == 1, do: "estava", else: "estavam"} lá.
        </span>
      </p>
      <div class="flex items-center gap-3">
        <button
          :if={@toast.added != [] and !@toast.undone?}
          type="button"
          phx-click="undo_set"
          class="rounded-md border border-primary/40 bg-primary/15 px-2.5 py-1 text-body-sm font-semibold text-primary hover:bg-primary/25"
        >
          Desfazer
        </button>
        <.link
          navigate={~p"/set/#{@toast.set.id}"}
          class="text-body-sm font-semibold text-primary hover:underline"
        >
          Abrir set
        </.link>
        <button
          phx-click="dismiss_set_toast"
          aria-label="Fechar aviso"
          class="text-body-sm text-ink-muted hover:text-ink"
        >
          <span class="hero-x-mark-mini size-3.5" aria-hidden="true" />
        </button>
      </div>
    </div>
    """
  end

  # Bottom action bar while anything is selected: fix, mark, use in a set, quarantine.
  attr :count, :integer, required: true
  attr :total, :integer, required: true
  attr :folders, :list, required: true
  attr :sets, :list, required: true
  attr :move_toast, :any, required: true
  attr :health, :map, required: true
  attr :confirm, :list, default: nil

  defp batch_bar(assigns) do
    accepts = %{
      "gain" => Map.get(assigns.health, :gain_pending, 0),
      "lyrics" => Map.get(assigns.health, :no_lyrics, 0)
    }

    fixes =
      for {action, label, _work} <- @fixes,
          do: {action, label, Map.get(accepts, action, assigns.count)}

    assigns = assign(assigns, fixes: fixes)

    ~H"""
    <div
      id="library-batch-bar"
      class="booth-disclosure shrink-0 border-t border-primary/30 bg-primary/10 px-3 py-2 lg:px-5"
    >
      <div
        :if={@confirm}
        id="library-quarantine-confirm"
        role="alertdialog"
        aria-labelledby="library-quarantine-title"
        phx-mounted={JS.focus_first()}
        class="mb-2 rounded-md border border-coral/30 bg-surface p-3"
      >
        <p id="library-quarantine-title" class="text-body font-semibold text-ink">
          Mover {track_count(length(@confirm))} para a quarentena?
        </p>
        <p class="mt-1 text-body-sm text-ink-secondary">
          Os arquivos vão para _Quarantine e saem da Biblioteca. Nada é apagado.
        </p>
        <ul class="mt-2 max-h-28 overflow-y-auto text-body-sm text-ink-secondary">
          <li :for={title <- @confirm} class="truncate">{title}</li>
        </ul>
        <div class="mt-2 flex flex-wrap gap-2">
          <button
            type="button"
            phx-click="quarantine_selected"
            phx-disable-with="Movendo…"
            class="booth-press rounded-md border border-coral/50 bg-coral/15 px-2.5 py-1 text-body-sm font-semibold text-coral-soft hover:bg-coral/25"
          >
            Mover para a quarentena
          </button>
          <button
            type="button"
            phx-click="quarantine_cancel"
            class="rounded-md border border-white/10 bg-input px-2.5 py-1 text-body-sm text-ink-secondary hover:text-ink"
          >
            Cancelar
          </button>
        </div>
      </div>
      <div class="flex flex-wrap items-center gap-x-4 gap-y-2">
        <span role="status" class="text-body font-semibold tabular-nums text-primary-soft">
          {@count} {if @count == 1, do: "selecionada", else: "selecionadas"}
        </span>
        <button
          :if={@total > @count}
          type="button"
          phx-click="select_all"
          class="rounded-md border border-white/8 bg-input px-2.5 py-1 text-body-sm text-ink-secondary hover:text-ink"
        >
          Selecionar as {@total}
        </button>

        <div
          role="group"
          aria-label="Corrigir a seleção"
          class="flex flex-wrap items-center gap-1.5"
        >
          <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
            Corrigir
          </span>
          <button
            :for={{action, label, accepts} <- @fixes}
            type="button"
            phx-click="fix_selected"
            phx-value-action={action}
            data-confirm={
              warning = action == "gain" && Loudness.mp3_loss_warning()
              warning && "Aplicar o ganho em #{track_count(accepts)}? #{warning}"
            }
            phx-disable-with="Enfileirando…"
            disabled={accepts == 0}
            class="booth-feedback booth-press inline-flex h-8 items-center gap-1.5 rounded-md border border-white/10 bg-input px-2 text-body-sm text-ink-secondary hover:text-ink disabled:text-ink-disabled"
          >
            {label} <span class="font-mono tabular-nums text-ink-muted">{accepts}</span>
          </button>
        </div>

        <div role="group" aria-label="Marcar a seleção" class="flex flex-wrap items-center gap-2">
          <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
            Marcar
          </span>
          <form
            id="batch-move"
            phx-submit={JS.push("move_selected") |> JS.focus(to: "#library-search-input")}
            class="flex min-w-0 items-center gap-1.5"
          >
            <select
              id="batch-folder"
              name="folder"
              required
              aria-label="Pasta de destino"
              class="h-8 max-w-40 rounded-md border border-white/10 bg-input px-2 py-1 text-body-sm focus:border-primary/50"
            >
              <option value="">Mover para…</option>
              <option :for={folder <- @folders} value={folder.key}>{folder.display_name}</option>
            </select>
            <button
              type="submit"
              phx-disable-with="Enfileirando…"
              class="booth-feedback booth-press inline-flex h-8 items-center gap-1 rounded-md bg-primary-deep px-2.5 text-body-sm font-semibold text-white"
            >
              <.icon name="hero-folder-arrow-down" class="size-4" /> Mover {track_count(@count)}
            </button>
          </form>
          <form id="batch-tag" phx-submit="tag_selected" class="flex items-center gap-1.5">
            <input
              type="text"
              name="tag"
              list="library-tag-options"
              autocomplete="off"
              required
              aria-label="Tag para a seleção"
              placeholder="Tag…"
              class="h-8 w-28 rounded-md border border-white/10 bg-input px-2 py-1 text-body-sm placeholder:text-ink-faint"
            />
            <button
              type="submit"
              class="booth-feedback booth-press h-8 rounded-md border border-white/10 bg-input px-2 text-body-sm text-ink-secondary hover:text-ink"
            >
              Marcar
            </button>
          </form>
          <form id="batch-rate" phx-change="rate_selected">
            <select
              name="rating"
              aria-label="Nota para a seleção"
              class="h-8 rounded-md border border-white/10 bg-input px-2 py-1 font-mono text-body-sm focus:border-primary/50"
            >
              <option value="">Nota…</option>
              <option :for={n <- 0..10} value={n}>{n}</option>
            </select>
          </form>
        </div>

        <form
          id="batch-set"
          phx-submit={JS.push("set_selected") |> JS.focus(to: "#library-rows")}
          class="flex min-w-0 items-center gap-1.5"
        >
          <select
            name="set"
            required
            aria-label="Set que recebe a seleção"
            class="h-8 max-w-40 rounded-md border border-white/10 bg-input px-2 py-1 text-body-sm focus:border-primary/50"
          >
            <option value="">Pôr no set…</option>
            <option value="new">Novo set</option>
            <option :for={set <- @sets} value={set.id}>{set.name}</option>
          </select>
          <button
            type="submit"
            class="booth-feedback booth-press h-8 rounded-md border border-white/10 bg-input px-2 text-body-sm text-ink-secondary hover:text-ink"
          >
            Pôr
          </button>
        </form>

        <button
          type="button"
          phx-click="quarantine_ask"
          class="h-8 rounded-md border border-coral/30 px-2.5 text-body-sm text-coral-soft hover:bg-coral/15"
        >
          Quarentena…
        </button>

        <button
          :if={@move_toast}
          phx-click="undo_move"
          class="rounded-md border border-primary/40 bg-primary/15 px-2.5 py-1 text-body-sm font-semibold text-primary hover:bg-primary/25"
        >
          Desfazer
        </button>

        <button
          phx-click="clear_selection"
          class="ml-auto rounded-md border border-white/10 bg-input px-2.5 py-1 text-body-sm text-ink-muted hover:text-ink"
        >
          Limpar seleção
        </button>
      </div>
    </div>
    """
  end

  defp chip_class(active?) do
    [
      "max-w-full break-words rounded-sm border px-2 py-1.5 text-left text-[11px] font-semibold [overflow-wrap:anywhere] booth-feedback",
      active? && "border-primary/60 bg-primary/20 text-ink",
      !active? && "border-white/8 bg-input text-ink-muted hover:border-white/20"
    ]
  end

  # The row grid: an optional leading checkbox column in select mode, the cover,
  # the data columns, and a trailing ⋯ action column.
  defp row_selected?(selected, id), do: MapSet.member?(selected, id)

  defp bpm(track), do: effective_bpm(track)
  defp camelot(track), do: effective_camelot(track)

  # --- Camelot wheel (Tom filter) ---------------------------------------------

  attr :selected, :string, default: nil
  attr :compatible?, :boolean, default: false

  defp camelot_wheel(assigns) do
    neighbors = wheel_neighbors(assigns.selected, assigns.compatible?)
    assigns = assign(assigns, wedges: camelot_wedges(), neighbors: neighbors)

    ~H"""
    <form id="library-wheel-choice" phx-change="choose_camelot">
      <select
        id="library-wheel-code"
        name="code"
        aria-label="Tom Camelot"
        class="h-8 w-full rounded-md border border-white/8 bg-input px-2 py-1.5 font-mono text-body text-ink"
      >
        <option value="" selected={is_nil(@selected)}>Qualquer tom</option>
        <option :for={w <- @wedges} value={w.code} selected={w.code == @selected}>{w.code}</option>
      </select>
    </form>
    <svg
      viewBox="0 0 280 280"
      class="mx-auto w-full max-w-[300px]"
      aria-hidden="true"
      focusable="false"
    >
      <path
        :for={w <- @wedges}
        d={w.d}
        fill={w.fill}
        opacity={wedge_opacity(w.code, @selected, @neighbors)}
        stroke={wedge_stroke(w.code, @selected, @neighbors)}
        stroke-width={wedge_stroke_width(w.code, @selected, @neighbors)}
        stroke-dasharray={wedge_dash(w.code, @neighbors)}
        class="camelot-wedge cursor-pointer"
        phx-click="set_camelot"
        phx-value-code={w.code}
      />
      <text
        :for={w <- @wedges}
        x={w.lx}
        y={w.ly}
        text-anchor="middle"
        dominant-baseline="central"
        font-size="11"
        fill={if(w.code == @selected, do: "#fff", else: "rgba(255,255,255,.72)")}
        class="pointer-events-none font-mono"
      >
        {w.code}
      </text>
      <text
        x="140"
        y="136"
        text-anchor="middle"
        dominant-baseline="central"
        font-size="26"
        class="pointer-events-none fill-ink font-mono"
      >
        {@selected}
      </text>
      <text
        x="140"
        y="160"
        text-anchor="middle"
        font-size="11"
        fill="#7d818c"
        class="pointer-events-none"
      >
        {wheel_caption(@selected, @compatible?)}
      </text>
    </svg>
    """
  end

  defp wheel_caption(nil, _), do: "qualquer"
  defp wheel_caption(_code, true), do: "+ compatíveis"
  defp wheel_caption(_code, false), do: "tom"

  defp wedge_opacity(code, code, _neighbors), do: "1"

  defp wedge_opacity(code, _selected, neighbors) do
    if MapSet.member?(neighbors, code), do: "0.85", else: "0.4"
  end

  defp wedge_stroke(code, code, _neighbors), do: "#eef0f5"

  defp wedge_stroke(code, _selected, neighbors) do
    if MapSet.member?(neighbors, code), do: "rgba(238,240,245,.55)", else: "none"
  end

  defp wedge_stroke_width(code, code, _neighbors), do: "2"

  defp wedge_stroke_width(code, _selected, neighbors) do
    if MapSet.member?(neighbors, code), do: "1", else: "0"
  end

  defp wedge_dash(code, neighbors), do: if(MapSet.member?(neighbors, code), do: "2 2")

  # Compatible-key set (excluding the selected one) when "incluir compatíveis" is on.
  defp wheel_neighbors(nil, _), do: MapSet.new()
  defp wheel_neighbors(_code, false), do: MapSet.new()

  defp wheel_neighbors(code, true) do
    code |> Camelot.neighbors() |> MapSet.new() |> MapSet.delete(code)
  end

  # The 24 wedges with precomputed SVG paths + label positions + muted-rainbow fills.
  defp camelot_wedges do
    for {letter, ri, ro, lr} <- [{"A", 56, 90, 73}, {"B", 94, 132, 113}], n <- 1..12 do
      deg = rem(n, 12) * 30
      {lx, ly} = wheel_point(lr, deg)

      %{
        code: "#{n}#{letter}",
        d: sector_path(ri, ro, deg - 13.5, deg + 13.5),
        lx: lx,
        ly: ly,
        fill: "hsl(#{rem((n - 1) * 30, 360)} #{wheel_sat(letter)}% #{wheel_light(letter)}%)"
      }
    end
  end

  defp wheel_sat("A"), do: 38
  defp wheel_sat("B"), do: 42
  defp wheel_light("A"), do: 44
  defp wheel_light("B"), do: 52

  # Dot color in the trigger button for the current code (just its number's hue).
  defp camelot_dot(code) do
    n = code |> String.trim_trailing("A") |> String.trim_trailing("B") |> String.to_integer()
    "hsl(#{rem((n - 1) * 30, 360)} 45% 52%)"
  end

  # Annular sector between radii `ri`/`ro` from `a1`° to `a2`° (0° = top, clockwise).
  defp sector_path(ri, ro, a1, a2) do
    {x1, y1} = wheel_point(ro, a1)
    {x2, y2} = wheel_point(ro, a2)
    {x3, y3} = wheel_point(ri, a2)
    {x4, y4} = wheel_point(ri, a1)
    "M#{x1} #{y1} A#{ro} #{ro} 0 0 1 #{x2} #{y2} L#{x3} #{y3} A#{ri} #{ri} 0 0 0 #{x4} #{y4} Z"
  end

  defp wheel_point(r, deg) do
    rad = deg * :math.pi() / 180

    {Float.round(@wheel_cx + r * :math.sin(rad), 2),
     Float.round(@wheel_cy - r * :math.cos(rad), 2)}
  end

  defp energy_pct(%{soundcharts_song: %{energy: e}}) when is_number(e), do: round(e * 100)
  defp energy_pct(_track), do: nil

  attr :value, :integer, default: nil
  attr :mixing?, :boolean, required: true

  defp row_energy(assigns) do
    ~H"""
    <div
      class={if @mixing?, do: "lib-mix-energy", else: "hidden text-right libwide:block"}
      aria-label={if @value, do: "Energia #{@value}%", else: "Energia indisponível"}
    >
      <%= if is_integer(@value) do %>
        <span :if={@mixing?} class="block h-1 flex-1 overflow-hidden rounded-full bg-white/8">
          <span class="block h-full rounded-full bg-green" style={"width:#{@value}%"} />
        </span>
        <span class="font-mono text-body-sm tabular-nums text-ink-secondary">
          {@value}{if @mixing?, do: "%"}
        </span>
      <% end %>
    </div>
    """
  end
end
