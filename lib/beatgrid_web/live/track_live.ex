defmodule BeatgridWeb.TrackLive do
  @moduledoc "Detalhe da faixa — metadata, rating, tags, note, harmonic next track."
  use BeatgridWeb, :live_view

  import BeatgridWeb.UI
  import BeatgridWeb.RecommendationComponents, only: [rec_row: 1]

  alias Beatgrid.Analysis
  alias Beatgrid.Library
  alias Beatgrid.Library.{GenreFolders, Marker, Tracks}
  alias Beatgrid.Loudness
  alias Beatgrid.Mixes
  alias Beatgrid.Mixing
  alias Beatgrid.Operations
  alias Beatgrid.Playback
  alias Beatgrid.Repertoire
  alias Beatgrid.Sets
  alias Beatgrid.Workers.{AnalyzeWorker, EnrichWorker, MarkerAnalyzeWorker, RecommendWorker}
  alias Beatgrid.YouTube
  alias BeatgridWeb.{LibraryNavigation, TrackNavigation}
  alias Phoenix.LiveView.JS

  # The only fields the inline pencils may edit. `phx-value-field` is client-supplied,
  # so edit_field whitelists against this before any String.to_existing_atom.
  @editable_fields ~w(title artist album year genre bpm key filename)

  # Extensions we treat as a "real" audio extension when the user renames a file —
  # anything else (or a name with no extension) keeps the original extension.
  @audio_exts ~w(.mp3 .m4a .flac .wav .aac .ogg)

  @impl true
  def mount(%{"id" => id} = params, _session, socket) do
    if connected?(socket), do: Tracks.subscribe_ratings()
    origin = track_origin(params)

    case fetch_track(id) do
      nil ->
        {:ok,
         socket |> put_flash(:error, "Faixa não encontrada.") |> push_navigate(to: origin.path)}

      track ->
        {:ok,
         socket
         |> assign(
           origin: origin,
           neighbors: library_neighbors(origin, track.id),
           planner: planner_action(origin, track.id),
           track: track,
           folders: GenreFolders.list(),
           versions: Tracks.same_song_versions_of(track),
           gain_backup: Operations.latest_gain_backup(track.id),
           next: Mixing.rank(prev: track, exclude: [track.id], limit: 8),
           tag_draft: "",
           rating_error: nil,
           editing_field: nil,
           all_tags: Tracks.all_tags(),
           rename_undo: nil,
           analyzing?: false,
           enriching?: false,
           recs: load_recs(track.id),
           recommending?: false,
           toast: nil,
           playing_track_id: Playback.now_playing().track_id,
           page_title: title(track)
         )
         |> maybe_auto_analyze()}
    end
  end

  defp load_recs(track_id),
    do:
      Repertoire.list_recommendations(
        track_id: track_id,
        source: :match,
        statuses: [:new, :imported]
      )

  # Auto-run local analysis the first time a track is opened without it. Runs in
  # the background (AnalyzeWorker), so it survives navigation; the `unique`
  # constraint dedupes if a job is already in flight. Connected mount only, so we
  # subscribe + enqueue once over the websocket — not during the dead render.
  # Subscribe unconditionally on connected mount (cheap) so re-analyze ticks land.
  defp maybe_auto_analyze(socket) do
    track = socket.assigns.track

    if connected?(socket) do
      Analysis.subscribe()
      YouTube.subscribe_enrich()
      Repertoire.subscribe()
      Playback.subscribe()
      Playback.subscribe_markers()

      if is_nil(track.analyzed_at) and not needs_recovery?(track),
        do: enqueue_analyze(socket),
        else: socket
    else
      socket
    end
  end

  defp enqueue_analyze(socket) do
    {:ok, _job} = AnalyzeWorker.enqueue(socket.assigns.track.id)
    assign(socket, analyzing?: true)
  end

  @impl true
  def handle_event("set_rating", params, socket) do
    with {:ok, value} <- parse_rating(params["n"]),
         {:ok, _} <- Tracks.set_rating(socket.assigns.track.id, value, origin: :track_detail) do
      {:noreply, socket |> reload() |> assign(rename_undo: nil, rating_error: nil)}
    else
      {:error, %{code: :track_unavailable}} ->
        {:noreply,
         socket
         |> put_flash(:error, "Faixa não encontrada.")
         |> push_navigate(to: socket.assigns.origin.path)}

      :error ->
        {:noreply,
         assign(socket, :rating_error, "Nota inválida. Escolha um valor de 0 a 10 ou Sem nota.")}
    end
  end

  def handle_event("toggle_gold", _params, socket) do
    {:ok, _} = Library.toggle_gold(socket.assigns.track)
    {:noreply, reload(socket)}
  end

  # Change the track's genre folder. This is a PHYSICAL move on disk (undoable via
  # the operations log) + a genre-tag write, not just a DB field — so it reuses
  # `Library.move_to_folder`. The empty placeholder and a no-op reselection are
  # ignored; failures surface as a toast without leaving a half-moved file.
  def handle_event("change_folder", %{"folder" => key}, socket)
      when key in ["", nil] do
    {:noreply, socket}
  end

  def handle_event("change_folder", %{"folder" => key}, socket) do
    track = socket.assigns.track

    if key == track.genre_folder do
      {:noreply, socket}
    else
      case Library.move_to_folder(track, key) do
        {:ok, _moved, _batch_id} ->
          {:noreply,
           socket |> reload() |> assign(toast: {:ok, "Movida para #{folder_label(key)}."})}

        {:error, :already_there} ->
          {:noreply, socket}

        {:error, :unknown_folder} ->
          {:noreply, assign(socket, toast: {:error, "Pasta desconhecida."})}

        {:error, _reason} ->
          {:noreply, assign(socket, toast: {:error, "Não foi possível mover o arquivo."})}
      end
    end
  end

  def handle_event("add_tag", %{"tag" => tag}, socket) do
    tag = String.trim(tag)

    if tag == "" do
      {:noreply, socket}
    else
      tags = Enum.uniq((socket.assigns.track.tags || []) ++ [tag])

      {:noreply,
       socket |> save(%{tags: tags}) |> assign(tag_draft: "", all_tags: Tracks.all_tags())}
    end
  end

  def handle_event("remove_tag", %{"tag" => tag}, socket) do
    {:noreply,
     socket
     |> save(%{tags: (socket.assigns.track.tags || []) -- [tag]})
     |> assign(all_tags: Tracks.all_tags())}
  end

  def handle_event("save_note", %{"note" => note}, socket) do
    {:noreply, save(socket, %{personal_note: note})}
  end

  # --- inline field editing ---

  def handle_event("edit_field", %{"field" => field}, socket) when field in @editable_fields do
    {:noreply, assign(socket, editing_field: String.to_existing_atom(field))}
  end

  def handle_event("edit_field", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_edit", _params, socket) do
    {:noreply, assign(socket, editing_field: nil)}
  end

  def handle_event("save_field", %{"field" => field, "value" => value}, socket) do
    {:noreply,
     socket |> apply_field_edit(field, String.trim(value)) |> assign(editing_field: nil)}
  end

  def handle_event("undo_rename", _params, socket) do
    case socket.assigns.rename_undo do
      nil ->
        {:noreply, socket}

      old ->
        case Library.rename(socket.assigns.track, old) do
          {:ok, %{filename: ^old}} ->
            {:noreply, socket |> reload() |> assign(rename_undo: nil)}

          {:ok, _suffixed} ->
            # The original name was taken again in the meantime; rename/2 kept the
            # file safe with a " (N)" suffix rather than overwriting. Tell the user.
            {:noreply,
             socket
             |> reload()
             |> assign(
               rename_undo: nil,
               toast: {:error, "O nome original já estava em uso; restaurado com sufixo."}
             )}

          {:error, _reason} ->
            {:noreply, assign(socket, toast: {:error, "Não foi possível desfazer a renomeação."})}
        end
    end
  end

  def handle_event("dismiss_rename", _params, socket),
    do: {:noreply, assign(socket, rename_undo: nil)}

  def handle_event("restore_gain_backup", _params, socket) do
    case Operations.latest_gain_operation(socket.assigns.track.id) do
      nil ->
        {:noreply, assign(socket, toast: {:error, "Nenhum backup original disponível."})}

      operation ->
        toast =
          case Operations.undo_operation(operation) do
            :undone -> {:ok, "Backup original restaurado."}
            :failed -> {:error, "Não foi possível restaurar o backup desta faixa."}
          end

        {:noreply, socket |> reload() |> assign(toast: toast)}
    end
  end

  # Markers live on the global player now; this page only renames/removes them (the
  # ＋ button dispatches to the player, which captures the live position). `mutate_markers`
  # rejects junk ms (no crash), re-reads the track fresh (no lost update vs a player-side
  # edit), persists, reloads, and broadcasts so the player + this page stay in sync.
  def handle_event("rename_marker", %{"ms" => ms, "label" => label}, socket),
    do: {:noreply, mutate_markers(socket, ms, &Tracks.rename_marker(&1, &2, label))}

  def handle_event("remove_marker", %{"ms" => ms}, socket),
    do: {:noreply, mutate_markers(socket, ms, &Tracks.remove_marker(&1, &2))}

  def handle_event("set_marker_type", %{"ms" => ms, "type" => type}, socket),
    do: {:noreply, mutate_markers(socket, ms, &Tracks.set_marker_type(&1, &2, type))}

  def handle_event(
        "rename_vocal_marker",
        %{"track_id" => id, "ms" => ms, "label" => label},
        %{assigns: %{track: %{id: id}}} = socket
      )
      when is_binary(label),
      do: {:noreply, mutate_markers(socket, ms, &Tracks.rename_vocal_marker(&1, &2, label))}

  def handle_event(
        "remove_vocal_marker",
        %{"track_id" => id, "ms" => ms},
        %{assigns: %{track: %{id: id}}} = socket
      ),
      do: {:noreply, mutate_markers(socket, ms, &Tracks.remove_vocal_marker/2)}

  def handle_event(event, _params, socket)
      when event in ~w(rename_vocal_marker remove_vocal_marker),
      do: {:noreply, socket}

  def handle_event("detect_markers", _params, socket) do
    {:ok, _job} = MarkerAnalyzeWorker.enqueue(socket.assigns.track.id)

    {:noreply,
     put_flash(socket, :info, "Detectando marcadores… (intro/saída por análise de áudio)")}
  end

  def handle_event("reanalyze", _params, socket) do
    {:noreply, enqueue_analyze(socket)}
  end

  def handle_event("enrich_track", _params, socket) do
    if Beatgrid.Integrations.configured?(:soundcharts) do
      {:ok, _job} = EnrichWorker.enqueue("track", id: socket.assigns.track.id)
      {:noreply, assign(socket, enriching?: true, toast: nil)}
    else
      {:noreply,
       put_flash(
         socket,
         :error,
         "Configure SOUNDCHARTS_APP_ID + SOUNDCHARTS_API_KEY no .env."
       )}
    end
  end

  def handle_event("fetch_matches", _params, socket) do
    {:ok, _job} = RecommendWorker.enqueue_for_track(socket.assigns.track.id)

    {:noreply, assign(socket, recommending?: true)}
  end

  def handle_event("dismiss_rec", %{"id" => id}, socket) do
    case Repertoire.get_recommendation(id) do
      nil -> :ok
      rec -> Repertoire.set_recommendation_status(rec, :dismissed)
    end

    {:noreply, assign(socket, recs: load_recs(socket.assigns.track.id))}
  end

  def handle_event("dismiss_toast", _params, socket) do
    {:noreply, assign(socket, toast: nil)}
  end

  # Permanent delete (file + DB row). The `data-confirm` on the button guards it;
  # there is no undo, so we return to the originating screen afterwards. Re-fetch first
  # so a double-fire (already deleted) just navigates instead of crashing.
  def handle_event("delete_track", _params, socket) do
    case Tracks.get(socket.assigns.track.id) do
      nil ->
        {:noreply, push_navigate(socket, to: socket.assigns.origin.path)}

      track ->
        case Library.hard_delete(track) do
          {:ok, _} ->
            {:noreply,
             socket
             |> put_flash(:info, "Faixa apagada.")
             |> push_navigate(to: socket.assigns.origin.path)}

          {:error, _reason} ->
            {:noreply, assign(socket, toast: {:error, "Não foi possível apagar a faixa."})}
        end
    end
  end

  # A background analysis finished (tick is global; reloading this one track is
  # cheap). Clear `analyzing?` once the reloaded track has its `analyzed_at`.
  @impl true
  def handle_info({:analysis_tick}, socket) do
    socket = reload(socket)
    {:noreply, assign(socket, analyzing?: is_nil(socket.assigns.track.analyzed_at))}
  end

  # This track's enrich job finished (the topic is global; ignore other tracks'
  # progress and the batch/pending scope, which the dashboard owns).
  def handle_info({:enrich_progress, %{id: id, status: :done} = p}, socket)
      when id == socket.assigns.track.id do
    {:noreply, socket |> assign(enriching?: false, toast: enrich_done_toast(p)) |> reload()}
  end

  def handle_info({:enrich_progress, _payload}, socket), do: {:noreply, socket}

  # This track's "songs that pair" recommendation finished. Reload the persisted
  # matches and clear the spinner; ignore ticks for other tracks (topic is global).
  def handle_info({:recommend_progress, %{scope: "track", key: id, status: status}}, socket)
      when status in [:done, :error] do
    if id == socket.assigns.track.id do
      {:noreply, assign(socket, recommending?: false, recs: load_recs(id))}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:recommend_progress, _payload}, socket), do: {:noreply, socket}

  def handle_info({:ratings_changed, ids}, socket) do
    %{track: track, origin: origin} = socket.assigns

    cond do
      track.id in ids ->
        {:noreply, reload(socket)}

      rating_order_or_filter?(origin) ->
        {:noreply, assign(socket, :neighbors, library_neighbors(origin, track.id))}

      true ->
        {:noreply, socket}
    end
  end

  # Global now-playing pointer changed — light up this page if it's our track.
  def handle_info({:now_playing, np}, socket) do
    {:noreply, assign(socket, playing_track_id: np.track_id)}
  end

  # Our track's cue points changed (e.g. a marker added from the player) — reload the list.
  def handle_info({:markers_changed, id}, %{assigns: %{track: %{id: id}}} = socket),
    do: {:noreply, reload(socket)}

  def handle_info({:markers_changed, _id}, socket), do: {:noreply, socket}

  defp enrich_done_toast(%{budget_exhausted: true}), do: {:error, "Cota Soundcharts esgotada."}

  defp enrich_done_toast(%{resolved: r}) when is_integer(r) and r > 0,
    do: {:ok, "Metadados atualizados — revise na Central de Revisão."}

  defp enrich_done_toast(_p), do: {:ok, "Sem match no Soundcharts; classificação atualizada."}

  # BPM/tom: a manual override (wins over Soundcharts/detected); blank reverts to auto,
  # invalid is ignored. Metadata: writes the tag_* column and tracks the field in
  # manual_fields (for the "edited" dot); blank clears it.
  defp apply_field_edit(socket, "bpm", ""), do: save(socket, %{bpm_manual: nil})

  defp apply_field_edit(socket, "bpm", value) do
    case Float.parse(value) do
      {n, _} when n > 0 -> save(socket, %{bpm_manual: Float.round(n, 1)})
      _ -> socket
    end
  end

  defp apply_field_edit(socket, "key", ""), do: save(socket, %{camelot_manual: nil})

  defp apply_field_edit(socket, "key", value) do
    if value =~ ~r/^(1[0-2]|[1-9])[ab]$/i,
      do: save(socket, %{camelot_manual: String.upcase(value)}),
      else: socket
  end

  defp apply_field_edit(socket, "year", ""),
    do: save_metadata(socket, "year", :tag_year, nil)

  # A blank year clears it; garbage ("19xx", "abc") is ignored so a typo can't
  # silently wipe a good year — mirrors the bpm/key override behaviour.
  defp apply_field_edit(socket, "year", value) do
    case parse_year(value) do
      nil -> socket
      year -> save_metadata(socket, "year", :tag_year, year)
    end
  end

  defp apply_field_edit(socket, field, value) when field in ~w(title artist album genre),
    do: save_metadata(socket, field, String.to_existing_atom("tag_#{field}"), blank_to_nil(value))

  defp apply_field_edit(socket, "filename", ""), do: socket

  defp apply_field_edit(socket, "filename", value) do
    track = socket.assigns.track
    old = track.filename

    case Library.rename(track, ensure_ext(value, old)) do
      {:ok, _renamed} ->
        socket |> reload() |> assign(rename_undo: old)

      {:error, :invalid_filename} ->
        assign(socket,
          toast: {:error, "Nome de arquivo inválido (use apenas um nome, sem barras)."}
        )

      {:error, _reason} ->
        assign(socket, toast: {:error, "Não foi possível renomear o arquivo."})
    end
  end

  defp apply_field_edit(socket, _field, _value), do: socket

  # Keep the original extension unless the user typed a real audio extension. Can't
  # rely on `Path.extname == ""` — "Mr. Big - Song" has a non-empty extname (". Big
  # - Song") yet no real extension, so checking against @audio_exts is what keeps
  # the file playable.
  defp ensure_ext(name, fallback) do
    if String.downcase(Path.extname(name)) in @audio_exts,
      do: name,
      else: name <> Path.extname(fallback)
  end

  defp save_metadata(socket, field, column, value) do
    track = socket.assigns.track
    current = track.manual_fields || []

    manual_fields =
      cond do
        # Blank clears the override and the "edited" mark.
        value in [nil, ""] -> List.delete(current, field)
        # Re-submitting the existing value (e.g. Enter without changes) is not an
        # edit — don't light up the "•" dot for a no-op.
        value == Map.get(track, column) -> current
        true -> Enum.uniq([field | current])
      end

    save(socket, %{column => value, :manual_fields => manual_fields})
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  # Require the whole input to be a positive integer — "19xx" must be rejected
  # (nil), not silently truncated to 19. The "" trailing match enforces that.
  defp parse_year(value) do
    case Integer.parse(value) do
      {y, ""} when y > 0 -> y
      _ -> nil
    end
  end

  defp edited?(track, field), do: field in (track.manual_fields || [])

  defp save(socket, attrs) do
    {:ok, _} = Tracks.update(socket.assigns.track, attrs)
    # Any non-rename edit retires the "Arquivo renomeado · Desfazer" banner so its
    # one-level undo can't dangle past an unrelated change.
    socket |> reload() |> assign(rename_undo: nil)
  end

  defp reload(socket) do
    case Tracks.get_with_song(socket.assigns.track.id) do
      nil ->
        socket
        |> put_flash(:error, "Faixa não encontrada.")
        |> push_navigate(to: socket.assigns.origin.path)

      track ->
        assign(socket,
          track: track,
          neighbors: library_neighbors(socket.assigns.origin, track.id),
          versions: Tracks.same_song_versions_of(track),
          gain_backup: Operations.latest_gain_backup(track.id)
        )
    end
  end

  defp fetch_track(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> Tracks.get_with_song(uuid)
      :error -> nil
    end
  end

  defp track_origin(%{"set_id" => id} = params) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{} = set <- Sets.get(uuid) do
      %{
        path: ~p"/set/#{set.id}",
        label: "Voltar ao set · #{set.name}",
        set: set,
        active: :sets,
        params: %{set_id: set.id}
      }
    else
      _ -> library_origin(params)
    end
  end

  defp track_origin(params) do
    case TrackNavigation.origin(params) do
      %{active: :mixes, params: %{"mix_id" => id}} = origin ->
        if Mixes.get_mix(id), do: origin, else: library_origin(params)

      nil ->
        library_origin(params)

      origin ->
        origin
    end
  end

  defp library_origin(params) do
    path = LibraryNavigation.return_path(params["library"])
    query = if path == ~p"/", do: %{}, else: %{library: path}

    %{
      path: path,
      label: "Biblioteca",
      set: nil,
      active: :biblioteca,
      params: query,
      library_filters: LibraryNavigation.row_filters(path, params["id"])
    }
  end

  defp rating_order_or_filter?(%{library_filters: filters}) when is_map(filters),
    do:
      match?({:rating, _}, filters.sort) or is_map_key(filters, :rating_min) or
        is_map_key(filters, :rating_max)

  defp rating_order_or_filter?(_origin), do: false

  defp library_neighbors(%{library_filters: filters, path: path}, id) when is_map(filters) do
    case Tracks.library_neighbors(id, filters) do
      nil ->
        nil

      %{previous: nil, next: nil} ->
        nil

      neighbors ->
        base = LibraryNavigation.path(filters, filters.sort, nil, LibraryNavigation.view(path))

        %{
          previous: neighbor_path(neighbors.previous, base),
          next: neighbor_path(neighbors.next, base)
        }
    end
  end

  defp library_neighbors(_origin, _id), do: nil

  defp neighbor_path(nil, _base), do: nil

  defp neighbor_path(id, base),
    do: ~p"/track/#{id}?library=#{LibraryNavigation.focus_path(base, id)}"

  defp planner_action(%{set: nil} = origin, id) do
    context = if origin.active == :biblioteca, do: %{library: origin.path}, else: origin.params
    %{path: ~p"/set?#{Map.put(context, :track_id, id)}", label: "Usar em um set"}
  end

  defp planner_action(%{set: set}, id) do
    query = %{track_id: id, set_id: set.id}

    if Sets.member?(set.id, id) do
      %{path: ~p"/set?#{query}", label: "Usar em outro set"}
    else
      %{path: ~p"/set/#{set.id}?#{query}", label: "Usar neste set"}
    end
  end

  defp needs_recovery?(track),
    do:
      track.status in [:missing, :quarantined] or
        track.integrity_status in [:missing_file, :corrupt]

  defp file_status(%{status: :quarantined}), do: "Arquivo na quarentena"
  defp file_status(%{status: :missing}), do: "Arquivo ausente"
  defp file_status(%{integrity_status: :missing_file}), do: "Arquivo ausente"
  defp file_status(%{integrity_status: :corrupt}), do: "Arquivo corrompido"

  # Parse ms (no crash on junk), re-read the track fresh (no lost update), mutate, reload.
  defp mutate_markers(socket, ms, fun) do
    with {:ok, n} <- Marker.parse_position(ms),
         track when not is_nil(track) <- Tracks.get_with_song(socket.assigns.track.id),
         {:ok, _} <- fun.(track, n) do
      Playback.broadcast_markers_changed(track.id)
      reload(socket)
    else
      _ -> socket
    end
  end

  @impl true
  def render(assigns) do
    {imported, pending} = Enum.split_with(assigns.recs, &(&1.status == :imported))
    assigns = assign(assigns, pending_recs: pending, imported_recs: imported)

    ~H"""
    <.app_shell viewport flash={@flash} active={@origin.active} socket={@socket}>
      <div
        id="track-workspace"
        phx-hook=".TrackPanelNavigation"
        class="mx-auto w-full max-w-[1280px] px-3 py-4 sm:px-5 lg:px-6 lg:py-5 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col desk:overflow-hidden desk:px-4 desk:py-3"
      >
        <div
          id="track-navigation"
          class="flex min-w-0 items-center justify-between gap-3 desk:shrink-0"
        >
          <.link
            id="track-return"
            navigate={@origin.path}
            class="inline-flex max-w-full items-center gap-1.5 text-body-sm text-ink-secondary hover:text-ink hover:underline"
          >
            <.icon name="hero-arrow-left-mini" class="size-4 shrink-0" />
            <span class="break-words">{@origin.label}</span>
          </.link>
          <nav
            :if={@neighbors}
            id="track-library-neighbors"
            aria-label="Faixas na ordem da Biblioteca"
            class="flex shrink-0 items-center gap-1"
          >
            <.link
              :if={@neighbors.previous}
              id="track-library-previous"
              navigate={@neighbors.previous}
              aria-label="Faixa anterior na Biblioteca"
              class="booth-feedback inline-flex min-h-9 items-center gap-1 rounded-sm px-2 text-body-sm text-ink-secondary hover:bg-white/5 hover:text-ink desk:min-h-7"
            >
              <.icon name="hero-chevron-left-mini" class="size-4" /> Anterior
            </.link>
            <.link
              :if={@neighbors.next}
              id="track-library-next"
              navigate={@neighbors.next}
              aria-label="Faixa seguinte na Biblioteca"
              class="booth-feedback inline-flex min-h-9 items-center gap-1 rounded-sm px-2 text-body-sm text-ink-secondary hover:bg-white/5 hover:text-ink desk:min-h-7"
            >
              Seguinte <.icon name="hero-chevron-right-mini" class="size-4" />
            </.link>
          </nav>
        </div>

        <.enrich_toast :if={@toast} toast={@toast} />

        <header class="mt-3 min-w-0 rounded-xl border border-white/6 bg-surface p-4 desk:mt-2 desk:shrink-0 desk:p-3">
          <div class="track-identity grid grid-cols-[auto_minmax(0,1fr)] items-start gap-3 md:grid-cols-[auto_minmax(0,1fr)_auto] md:gap-4">
            <div class={[
              "shrink-0 rounded-xl",
              @track.id == @playing_track_id && "ring-2 ring-primary"
            ]}>
              <.cover src={cover_src(@track)} artist={@track.tag_artist} size={82} />
            </div>

            <div class="min-w-0 flex-1">
              <h1 class="min-w-0 break-words text-[24px] font-semibold leading-tight [overflow-wrap:anywhere] sm:text-[28px]">
                {title(@track)}
              </h1>
              <p class={[
                "mt-1 break-words text-body-lg [overflow-wrap:anywhere]",
                if(@track.tag_artist in [nil, ""], do: "text-ink-muted", else: "text-ink-secondary")
              ]}>
                {if @track.tag_artist in [nil, ""],
                  do: "Artista não informado",
                  else: @track.tag_artist}
              </p>

              <div class="mt-2 flex min-w-0 flex-wrap items-center gap-2">
                <.track_gold_toggle track={@track} />
                <span
                  :if={@track.id == @playing_track_id}
                  class="inline-flex shrink-0 items-center gap-1.5 rounded-full bg-primary/15 px-2.5 py-1 text-[11px] font-semibold text-primary"
                >
                  <.vinyl size={12} /> Tocando agora
                </span>
                <.confidence_chip level={@track.sc_match_confidence} />
              </div>
            </div>

            <dl
              id="track-mix-data"
              aria-label="Dados para mixagem"
              class="col-span-2 flex min-w-0 flex-wrap items-end gap-x-5 gap-y-2 md:col-span-1 md:col-start-2 md:row-start-2"
            >
              <.stat label="BPM" value={bpm(@track)} class="text-primary" />
              <div class="space-y-1">
                <dt class="text-caption font-semibold uppercase tracking-wider text-ink-faint">
                  Tom
                </dt>
                <dd class="flex min-h-6 items-center">
                  <.camelot_seal value={camelot(@track)} />
                </dd>
              </div>
              <.stat
                :if={@track.loudness_lufs}
                label="Ganho recomendado"
                value={format_gain(Loudness.gain_db(@track.loudness_lufs, @track.true_peak_dbtp))}
              />
            </dl>

            <div
              :if={not needs_recovery?(@track)}
              class="track-transport col-span-2 flex flex-wrap items-center gap-3 md:col-span-1 md:col-start-3 md:row-span-2 md:row-start-1 md:flex-col md:items-end md:justify-self-end"
            >
              <button
                id="play-track"
                type="button"
                phx-click={
                  toggle_track(%{src: ~p"/audio/#{@track.id}", id: @track.id, preview: false})
                }
                class="booth-feedback booth-press inline-flex items-center justify-center gap-2 rounded-full bg-primary-deep px-4 py-2 text-[13px] font-semibold text-white hover:bg-primary-deep/90"
                title="Tocar no player global"
              >
                <.vinyl :if={@track.id == @playing_track_id} size={17} />
                <.icon :if={@track.id != @playing_track_id} name="hero-play-mini" class="size-4" />
                {if @track.id == @playing_track_id, do: "Tocar / pausar", else: "Tocar faixa"}
              </button>
              <.link
                id="track-use-in-set"
                navigate={@planner.path}
                class="inline-flex min-h-11 items-center gap-1.5 rounded-md px-2 text-body-sm font-semibold text-primary-soft hover:bg-white/5 hover:underline"
              >
                <.icon name="hero-queue-list-mini" class="size-4 shrink-0" />
                {@planner.label}
              </.link>
            </div>
          </div>

          <div
            :if={needs_recovery?(@track)}
            class="mt-3 flex flex-wrap items-center gap-2 border-t border-white/6 pt-3 text-body-sm"
          >
            <span class="text-amber">{file_status(@track)}</span>
            <.link
              navigate={~p"/resgate" <> "#arquivo-#{@track.id}"}
              class="text-primary hover:underline"
            >
              Ver recuperação do arquivo
            </.link>
          </div>

          <.link
            :if={is_binary((@track.raw_tags || %{})["recorte_mix_id"])}
            navigate={~p"/sets-online/#{@track.raw_tags["recorte_mix_id"]}"}
            class="mt-3 inline-block text-body-sm text-primary hover:underline"
          >
            Set de origem: {@track.raw_tags["recorte_mix_title"] || "abrir gravação"}
          </.link>
        </header>

        <div
          id="track-sections"
          class="mt-3 desk:grid desk:min-h-0 desk:flex-1 desk:grid-cols-[10.5rem_minmax(0,1fr)] desk:gap-3"
        >
          <nav
            id="track-sections-nav"
            aria-label="Seções da ficha"
            class="space-y-2 rounded-xl border border-white/6 bg-surface p-3 text-body-sm desk:min-h-0 desk:space-y-4 desk:overflow-y-auto desk:overscroll-contain"
          >
            <div class="grid items-baseline gap-x-3 gap-y-1.5 sm:grid-cols-[5rem_minmax(0,1fr)] desk:block">
              <span class="font-semibold text-ink-muted desk:mb-1.5 desk:block desk:px-2">Preparar</span>
              <div class="flex min-w-0 flex-wrap items-baseline gap-x-4 gap-y-1.5 desk:flex-col desk:items-stretch desk:gap-1">
                <.track_section_link target="track-edit">Editar faixa</.track_section_link>
                <.track_section_link target="track-curation">Nota e tags</.track_section_link>
                <.track_section_link target="track-markers">Marcadores</.track_section_link>
                <.track_section_link target="track-loudness">Volume</.track_section_link>
              </div>
            </div>
            <div class="grid items-baseline gap-x-3 gap-y-1.5 sm:grid-cols-[5rem_minmax(0,1fr)] desk:block">
              <span class="font-semibold text-ink-muted desk:mb-1.5 desk:block desk:px-2">Consultar</span>
              <div class="flex min-w-0 flex-wrap items-baseline gap-x-4 gap-y-1.5 desk:flex-col desk:items-stretch desk:gap-1">
                <.track_section_link target="track-analysis">Análise</.track_section_link>
                <.track_section_link target="track-origin">Origem</.track_section_link>
                <.track_section_link target="track-versions">Versões</.track_section_link>
                <.track_section_link target="track-next">Compatíveis</.track_section_link>
                <.track_section_link target="track-matches">Parecidas (IA)</.track_section_link>
              </div>
            </div>
          </nav>
          <div
            id="track-panel-scroll"
            class="min-w-0 desk:min-h-0 desk:overflow-y-auto desk:overscroll-contain desk:p-1"
          >
            <div class="mt-4 grid grid-cols-1 items-start gap-4 lg:grid-cols-[minmax(0,1.05fr)_minmax(340px,0.95fr)] xl:grid-cols-[minmax(0,1fr)_380px] desk:contents">
              <div class="min-w-0 space-y-4 desk:contents desk:space-y-0">
                <section
                  id="track-edit"
                  data-track-panel="true"
                  data-current="true"
                  aria-label="Editar faixa"
                  tabindex="-1"
                  class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4 desk:hidden desk:data-[current=true]:block"
                >
                  <.section_label major>Editar faixa</.section_label>
                  <p class="mt-1 text-body-sm text-ink-muted">Use o lápis para corrigir um campo.</p>
                  <div class="mt-2 desk:grid desk:grid-cols-[minmax(0,1.1fr)_minmax(0,0.9fr)] desk:items-start desk:gap-4">
                    <div class="min-w-0 divide-y divide-white/4">
                      <.editable_row
                        field={:title}
                        label="Título"
                        value={@track.tag_title}
                        display={@track.tag_title}
                        editing={@editing_field}
                        edited?={edited?(@track, "title")}
                        placeholder={@track.filename}
                      />
                      <.editable_row
                        field={:artist}
                        label="Artista"
                        value={@track.tag_artist}
                        display={@track.tag_artist}
                        editing={@editing_field}
                        edited?={edited?(@track, "artist")}
                      />
                      <.editable_row
                        field={:album}
                        label="Álbum"
                        value={@track.tag_album}
                        display={@track.tag_album}
                        editing={@editing_field}
                        edited?={edited?(@track, "album")}
                      />
                      <.editable_row
                        field={:year}
                        label="Ano"
                        type="number"
                        value={@track.tag_year}
                        display={@track.tag_year}
                        editing={@editing_field}
                        edited?={edited?(@track, "year")}
                      />
                      <.editable_row
                        field={:genre}
                        label="Tag de gênero"
                        value={@track.tag_genre}
                        display={@track.tag_genre}
                        editing={@editing_field}
                        edited?={edited?(@track, "genre")}
                      />
                      <.editable_row
                        field={:bpm}
                        label="BPM"
                        type="number"
                        value={@track.bpm_manual}
                        display={bpm(@track)}
                        editing={@editing_field}
                        edited?={not is_nil(@track.bpm_manual)}
                        placeholder="auto"
                      />
                      <.editable_row
                        field={:key}
                        label="Tom"
                        value={@track.camelot_manual}
                        display={camelot(@track)}
                        editing={@editing_field}
                        edited?={not is_nil(@track.camelot_manual)}
                        placeholder="ex. 8A"
                      />
                    </div>
                    <div class="mt-4 min-w-0 border-t border-white/6 pt-3 desk:mt-0 desk:border-t-0 desk:border-l desk:pt-0 desk:pl-4">
                      <.section_label>Arquivo no disco</.section_label>
                      <.editable_row
                        field={:filename}
                        label="Nome"
                        value={@track.filename}
                        display={@track.filename}
                        editing={@editing_field}
                      />
                      <div class="mt-2 flex flex-wrap items-center justify-between gap-2">
                        <form
                          id="track-folder"
                          phx-change="change_folder"
                          class="flex min-w-0 flex-wrap items-center gap-2"
                        >
                          <label for="track-folder-select" class="text-body-sm text-ink-secondary">
                            Mover para outra pasta
                          </label>
                          <select
                            id="track-folder-select"
                            name="folder"
                            class="h-8 min-w-0 max-w-full rounded-md border border-white/10 bg-input px-2 py-1 text-body-sm text-ink focus:border-primary/50 sm:max-w-48"
                            title="Mover a faixa para outra pasta (move o arquivo no disco)"
                          >
                            <option :if={is_nil(@track.genre_folder)} value="" selected>
                              — sem pasta —
                            </option>
                            <option
                              :for={f <- @folders}
                              value={f.key}
                              selected={f.key == @track.genre_folder}
                            >
                              {f.display_name}
                            </option>
                          </select>
                        </form>
                        <button
                          phx-click="delete_track"
                          data-confirm="Apagar esta faixa de vez? O arquivo sai do disco e não tem volta."
                          class="rounded-md border border-coral/40 px-2.5 py-1 text-[11px] font-semibold text-coral hover:bg-coral/10"
                          title="Apagar faixa"
                        >
                          Apagar faixa
                        </button>
                      </div>
                    </div>
                  </div>
                  <div
                    :if={@rename_undo}
                    class="mt-2 flex items-center justify-between gap-3 rounded-lg border border-green/30 bg-green/10 px-3 py-2 text-body-sm"
                  >
                    <span class="truncate">Arquivo renomeado no disco.</span>
                    <div class="flex shrink-0 items-center gap-3">
                      <button
                        phx-click="undo_rename"
                        class="font-semibold text-primary hover:underline"
                      >
                        Desfazer
                      </button>
                      <button
                        phx-click="dismiss_rename"
                        class="text-ink-muted hover:text-ink"
                        title="Dispensar"
                        aria-label="Dispensar aviso de renomeação"
                      >
                        <span class="hero-x-mark-mini size-3.5" aria-hidden="true" />
                      </button>
                    </div>
                  </div>
                </section>

                <section
                  id="track-curation"
                  data-track-panel="true"
                  aria-label="Nota e tags"
                  tabindex="-1"
                  class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4 desk:hidden desk:data-[current=true]:block"
                >
                  <.section_label major>Minha nota e tags</.section_label>
                  <div class="mt-3"><.rating_control value={@track.rating} /></div>
                  <p :if={@rating_error} role="alert" class="mt-1 text-body-sm text-coral">
                    {@rating_error}
                  </p>

                  <div class="mt-4 border-t border-white/6 pt-3">
                    <.section_label>Minhas tags</.section_label>
                    <div class="mt-2 flex flex-wrap gap-1.5">
                      <span
                        :for={tag <- @track.tags || []}
                        class="inline-flex min-w-0 max-w-full items-center gap-1 rounded-sm border border-primary/40 bg-primary/15 px-2 py-1 text-[11px] text-ink"
                      >
                        <span class="min-w-0 break-words [overflow-wrap:anywhere]">{tag}</span>
                        <button
                          phx-click="remove_tag"
                          phx-value-tag={tag}
                          aria-label={"Remover tag #{tag}"}
                          class="shrink-0 text-ink-muted hover:text-coral"
                        >
                          <span class="hero-x-mark-mini size-3" aria-hidden="true" />
                        </button>
                      </span>
                      <span :if={(@track.tags || []) == []} class="text-body-sm text-ink-faint">Sem tags ainda.</span>
                    </div>
                    <form id="track-add-tag" phx-submit="add_tag" class="mt-2.5 flex gap-2">
                      <input
                        type="text"
                        name="tag"
                        value={@tag_draft}
                        list="tag-suggestions"
                        aria-label="Nova tag"
                        placeholder="+ nova tag"
                        class="min-w-0 flex-1 rounded-md border border-white/8 bg-input px-2.5 py-1.5 text-body-sm focus:border-primary/50"
                      />
                      <datalist id="tag-suggestions">
                        <option :for={t <- @all_tags} value={t} />
                      </datalist>
                      <button class="rounded-md bg-primary-deep px-3 py-1.5 text-body-sm font-semibold text-white">Adicionar</button>
                    </form>
                  </div>

                  <form
                    id="track-note"
                    phx-change="save_note"
                    class="mt-4 border-t border-white/6 pt-3"
                  >
                    <.section_label>Anotação pessoal</.section_label>
                    <textarea
                      name="note"
                      rows="3"
                      phx-debounce="600"
                      aria-label="Anotação pessoal"
                      placeholder="Observações suas sobre a faixa…"
                      class="mt-2 w-full resize-none rounded-md border border-white/8 bg-input px-3 py-2 text-body-sm focus:border-primary/50"
                    >{@track.personal_note}</textarea>
                  </form>
                </section>
              </div>
              <div class="min-w-0 space-y-4 desk:contents desk:space-y-0">
                <section
                  id="track-markers"
                  data-track-panel="true"
                  aria-label="Marcadores"
                  tabindex="-1"
                  class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4 desk:hidden desk:data-[current=true]:block"
                >
                  <div class="flex flex-wrap items-center justify-between gap-3">
                    <.section_label major>Marcadores</.section_label>
                    <div class="flex flex-wrap items-center gap-2">
                      <button
                        type="button"
                        phx-click="detect_markers"
                        class="rounded-md border border-white/10 bg-input px-2.5 py-1 text-[11px] text-ink-secondary hover:text-ink"
                        title="Detectar intro/saída automaticamente por análise de áudio"
                      >
                        Detectar
                      </button>
                      <button
                        id="track-add-marker"
                        type="button"
                        data-track-id={@track.id}
                        phx-click={
                          JS.dispatch("beatgrid:add-marker",
                            to: "#player-audio",
                            detail: %{track_id: @track.id}
                          )
                        }
                        disabled
                        aria-describedby="track-add-marker-help"
                        class="rounded-md border border-amber/40 bg-amber/10 px-2.5 py-1 text-[11px] font-semibold text-amber hover:bg-amber/20 disabled:cursor-not-allowed disabled:opacity-40"
                        title="Toque esta faixa antes de adicionar um marcador"
                      >
                        Adicionar marcador
                      </button>
                    </div>
                  </div>
                  <p id="track-add-marker-help" class="mt-2 text-body-sm text-ink-muted">
                    Toque esta faixa no player desta aba e avance até a posição do marcador.
                  </p>
                  <div class="mt-3">
                    <.marker_list
                      markers={@track.cue_points || []}
                      track_id={@track.id}
                      play_src={~p"/audio/#{@track.id}"}
                      seekable={false}
                      id_prefix="track"
                    />
                  </div>
                  <.live_component
                    module={BeatgridWeb.ChorusReviewComponent}
                    id={"chorus-review-#{@track.id}"}
                    track={@track}
                  />
                  <.live_component
                    module={BeatgridWeb.VocalReviewComponent}
                    id={"vocal-review-#{@track.id}"}
                    track={@track}
                  />
                </section>

                <section
                  id="track-loudness"
                  data-track-panel="true"
                  aria-label="Volume"
                  tabindex="-1"
                  class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4 desk:hidden desk:data-[current=true]:block"
                >
                  <div class="flex items-center justify-between gap-3">
                    <.section_label major>Volume (loudness)</.section_label>
                    <span class="text-caption text-ink-faint">
                      Alvo {format_lufs(Loudness.target_lufs())}
                    </span>
                  </div>

                  <dl
                    :if={@track.loudness_lufs}
                    class="mt-3 grid grid-cols-[7rem_minmax(0,1fr)] items-baseline gap-x-3 gap-y-2 text-body-sm"
                  >
                    <dt class="text-ink-faint">Arquivo atual</dt>
                    <dd class="flex min-w-0 flex-wrap items-baseline gap-x-3 gap-y-1">
                      <span class="text-amber font-mono">{format_lufs(@track.loudness_lufs)}</span>
                      <span :if={@track.true_peak_dbtp} class="text-ink-secondary font-mono">
                        {Float.round(@track.true_peak_dbtp, 1)} dBTP
                      </span>
                    </dd>
                    <dt class="text-ink-faint">Ganho recomendado</dt>
                    <dd class="font-mono text-primary">
                      {format_gain(Loudness.gain_db(@track.loudness_lufs, @track.true_peak_dbtp))}
                    </dd>

                    <dt :if={@track.original_loudness_lufs} class="text-ink-faint">
                      Backup original
                    </dt>
                    <dd
                      :if={@track.original_loudness_lufs}
                      class="flex min-w-0 flex-wrap items-baseline gap-x-3 gap-y-1"
                    >
                      <span class="font-mono text-ink-secondary">
                        {format_lufs(@track.original_loudness_lufs)}
                      </span>
                      <span :if={@track.original_true_peak_dbtp} class="font-mono text-ink-muted">
                        {Float.round(@track.original_true_peak_dbtp, 1)} dBTP
                      </span>
                    </dd>

                    <dt :if={@track.gain_applied_at} class="text-ink-faint">Ganho aplicado</dt>
                    <dd
                      :if={@track.gain_applied_at}
                      class="flex min-w-0 flex-wrap items-baseline gap-x-3 gap-y-1"
                    >
                      <span class="font-mono text-primary">{format_gain(@track.gain_applied_db)}</span>
                      <span class="text-ink-muted">{if @gain_backup,
                        do: "Backup original registrado",
                        else: "Sem backup original registrado"}</span>
                    </dd>
                  </dl>

                  <p :if={!@track.loudness_lufs} class="text-ink-faint mt-3 text-caption">
                    Loudness ainda não medido.
                    <.link
                      navigate={~p"/manutencao" <> "#maintenance-loudness"}
                      class="text-primary hover:underline"
                    >
                      Medir loudness em Manutenção
                    </.link>
                  </p>

                  <div :if={@gain_backup} class="mt-3 flex flex-wrap gap-2">
                    <button
                      type="button"
                      phx-click={
                        JS.dispatch("beatgrid:play",
                          to: "#player-audio",
                          detail: %{
                            src: ~p"/audio/#{@track.id}/original",
                            id: @track.id,
                            preview: true
                          }
                        )
                      }
                      class="inline-flex items-center justify-center gap-2 rounded-md border border-primary/35 bg-primary/10 px-3 py-2 text-[12px] font-semibold text-primary hover:bg-primary/20"
                    >
                      <span class="hero-play-mini size-4 shrink-0" aria-hidden="true" />
                      Tocar original
                    </button>
                    <button
                      type="button"
                      phx-click="restore_gain_backup"
                      data-confirm="Restaurar o backup original (pré-ganho) por cima do arquivo atual?"
                      class="inline-flex items-center justify-center rounded-md border border-amber/35 bg-amber/10 px-3 py-2 text-[12px] font-semibold text-amber hover:bg-amber/20"
                    >
                      Restaurar backup original
                    </button>
                  </div>
                </section>
              </div>
            </div>

            <div class="mt-4 grid grid-cols-1 items-start gap-4 lg:grid-cols-[minmax(0,1.05fr)_minmax(340px,0.95fr)] xl:grid-cols-[minmax(0,1fr)_380px] desk:contents">
              <div class="min-w-0 space-y-4 desk:contents desk:space-y-0">
                <section
                  id="track-analysis"
                  data-track-panel="true"
                  aria-label="Análise"
                  tabindex="-1"
                  class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4 desk:hidden desk:data-[current=true]:block"
                >
                  <div class="flex flex-wrap items-center justify-between gap-2">
                    <.section_label major>Análise de BPM e tom</.section_label>
                    <button
                      phx-click="reanalyze"
                      disabled={@analyzing?}
                      class="rounded-md border border-white/10 bg-input px-2.5 py-1 text-[11px] text-ink-secondary hover:text-ink disabled:opacity-50"
                    >
                      {if @analyzing?, do: "Analisando…", else: "Reanalisar áudio local"}
                    </button>
                  </div>
                  <div class="mt-3 grid grid-cols-2 gap-4">
                    <div>
                      <p class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
                        Soundcharts
                      </p>
                      <div class="mt-1 flex items-center gap-2 text-body-sm">
                        <span class="font-mono text-primary">{sc_bpm(@track) || "—"}</span>
                        <span class="text-ink-faint">BPM</span>
                        <.camelot_seal value={sc_camelot(@track)} />
                      </div>
                    </div>
                    <div>
                      <p class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
                        Detectado (local)
                      </p>
                      <div class="mt-1 flex items-center gap-2 text-body-sm">
                        <span class="font-mono text-amber">
                          {(@track.bpm_detected && round(@track.bpm_detected)) ||
                            if(@analyzing?, do: "…", else: "—")}
                        </span>
                        <span class="text-ink-faint">BPM</span>
                        <.camelot_seal value={@track.camelot_detected} />
                      </div>
                    </div>
                  </div>
                  <p :if={bpm_discrepancy?(@track)} class="mt-2 text-caption text-amber">
                    Os BPMs divergem bastante (possível erro de dobro/metade) — confira ouvindo na onda.
                  </p>
                </section>

                <section
                  id="track-origin"
                  data-track-panel="true"
                  aria-label="Origem"
                  tabindex="-1"
                  class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4 desk:hidden desk:data-[current=true]:block"
                >
                  <div class="flex flex-wrap items-center justify-between gap-2">
                    <.section_label major>Metadados de origem</.section_label>
                    <div class="flex flex-wrap items-center gap-2">
                      <button
                        phx-click="enrich_track"
                        data-confirm="Atualizar metadados consulta o Soundcharts (gasta cota). Continuar?"
                        disabled={@enriching? or not Beatgrid.Integrations.configured?(:soundcharts)}
                        class="rounded-md border border-primary/40 bg-primary/10 px-2.5 py-1 text-[11px] font-semibold text-primary hover:bg-primary/20 disabled:cursor-not-allowed disabled:opacity-50"
                      >
                        {if @enriching?, do: "Atualizando…", else: "Atualizar metadados"}
                      </button>
                      <.integration_gate key={:soundcharts} />
                    </div>
                  </div>
                  <dl class="mt-3 space-y-1.5">
                    <div
                      :for={{k, v} <- meta_rows(@track)}
                      class="flex justify-between gap-4 text-body-sm"
                    >
                      <dt class="text-ink-faint">{k}</dt>
                      <dd class={[
                        "min-w-0 break-words text-right text-ink-secondary [overflow-wrap:anywhere]",
                        k in ["Duração", "Bitrate", "ISRC", "Ano", "Compasso"] &&
                          "font-mono tabular-nums"
                      ]}>
                        {v}
                      </dd>
                    </div>
                    <div
                      :if={is_binary((@track.raw_tags || %{})["youtube_url"])}
                      class="flex justify-between gap-4 text-body-sm"
                    >
                      <dt class="text-ink-faint">YouTube</dt>
                      <dd class="truncate text-right">
                        <a
                          href={@track.raw_tags["youtube_url"]}
                          target="_blank"
                          rel="noopener"
                          class="text-primary hover:underline"
                        >
                          Abrir vídeo
                        </a>
                      </dd>
                    </div>
                    <div
                      :if={is_binary((@track.raw_tags || %{})["youtube_playlist_url"])}
                      class="flex justify-between gap-4 text-body-sm"
                    >
                      <dt class="text-ink-faint">Playlist</dt>
                      <dd class="truncate text-right">
                        <a
                          href={@track.raw_tags["youtube_playlist_url"]}
                          target="_blank"
                          rel="noopener"
                          class="text-primary hover:underline"
                        >
                          Abrir playlist
                        </a>
                      </dd>
                    </div>
                  </dl>
                  <.audio_profile :if={@track.soundcharts_song} song={@track.soundcharts_song} />
                </section>
              </div>
              <div class="min-w-0 space-y-4 desk:contents desk:space-y-0">
                <section
                  id="track-versions"
                  data-track-panel="true"
                  aria-label="Outras versões"
                  tabindex="-1"
                  class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4 desk:hidden desk:data-[current=true]:block"
                >
                  <div class="flex items-center justify-between gap-3">
                    <.section_label major>
                      Outras versões desta música
                      <span
                        :if={@versions != []}
                        class="font-mono text-body font-normal text-ink-muted"
                      >
                        ({length(@versions)})
                      </span>
                    </.section_label>
                  </div>
                  <.version_comparison
                    :if={@versions != []}
                    track={@track}
                    versions={@versions}
                    origin_params={@origin.params}
                  />
                  <p :if={@versions == []} class="mt-3 text-body-sm text-ink-faint">
                    Nenhuma outra versão encontrada.
                  </p>
                </section>

                <section
                  id="track-next"
                  data-track-panel="true"
                  aria-label="Próxima faixa compatível"
                  tabindex="-1"
                  class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4 desk:hidden desk:data-[current=true]:block"
                >
                  <.section_label major>Próxima faixa compatível (harmônica)</.section_label>
                  <div :if={@next != []} class="mt-3 space-y-1">
                    <.link
                      :for={s <- @next}
                      navigate={~p"/track/#{s.track.id}?#{@origin.params}"}
                      class="flex items-center gap-3 rounded-lg px-2 py-2 hover:bg-surface-2"
                    >
                      <.cover src={cover_src(s.track)} artist={s.track.tag_artist} size={34} />
                      <div class="min-w-0 flex-1">
                        <p
                          class="line-clamp-2 break-words text-body font-medium [overflow-wrap:anywhere]"
                          title={title(s.track)}
                        >
                          {title(s.track)}
                        </p>
                        <p class="truncate text-caption text-ink-muted">
                          {s.track.tag_artist || "—"}
                        </p>
                      </div>
                      <.camelot_seal value={s.camelot} />
                      <span class="w-12 text-right font-mono text-body text-primary">{round(s.bpm)}</span>
                    </.link>
                  </div>
                  <p :if={@next == []} class="mt-3 text-body-sm text-ink-faint">
                    Sem sugestões harmônicas (faixa sem tom/BPM, ou nada compatível).
                  </p>
                </section>

                <section
                  id="track-matches"
                  data-track-panel="true"
                  aria-label="Sugestões parecidas (IA)"
                  tabindex="-1"
                  class="min-w-0 scroll-mt-4 rounded-xl border border-white/6 bg-surface p-4 desk:hidden desk:data-[current=true]:block"
                >
                  <div class="flex flex-wrap items-start justify-between gap-x-3 gap-y-2">
                    <div class="min-w-0 flex-1 basis-48">
                      <.section_label major>Sugestões parecidas (IA)</.section_label>
                      <p class="mt-1 text-caption text-ink-faint">
                        Faixas de outra origem que combinam com esta — mesmo clima, época e energia.
                      </p>
                    </div>
                    <button
                      type="button"
                      phx-click="fetch_matches"
                      disabled={@recommending?}
                      class="booth-feedback inline-flex shrink-0 items-center gap-2 rounded-md bg-primary-deep px-3 py-1.5 text-[12px] font-semibold text-white disabled:opacity-50"
                    >
                      <span
                        :if={@recommending?}
                        class="size-2 motion-safe:animate-pulse rounded-full bg-white/90"
                        aria-hidden="true"
                      ></span>
                      {if @recommending?, do: "Gerando…", else: "Buscar parecidas"}
                    </button>
                  </div>

                  <div :if={@pending_recs != []} id="track-matches-pending" class="mt-3 space-y-1.5">
                    <.rec_row :for={rec <- @pending_recs} rec={rec} />
                  </div>

                  <details
                    :if={@imported_recs != []}
                    id="track-matches-imported"
                    class="mt-4 border-t border-white/8 pt-3"
                  >
                    <summary class="cursor-pointer rounded-md py-2 text-body-lg font-semibold text-ink-secondary hover:text-ink">
                      Já importadas
                      <span class="font-mono text-body font-normal text-ink-muted">({length(
                        @imported_recs
                      )})</span>
                    </summary>
                    <div class="booth-panel mt-2 space-y-1.5">
                      <.rec_row :for={rec <- @imported_recs} rec={rec} />
                    </div>
                  </details>

                  <div
                    :if={@recs == [] and @recommending?}
                    role="status"
                    class="mt-3 text-body-sm text-ink-secondary"
                  >
                    Gerando sugestões com a IA… isso pode levar alguns segundos.
                  </div>

                  <p
                    :if={@recs == [] and not @recommending?}
                    class="mt-3 text-body-sm text-ink-faint"
                  >
                    Nenhuma sugestão salva para esta faixa.
                  </p>
                </section>
              </div>
            </div>
          </div>
        </div>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".TrackPanelNavigation">
        export default {
          mounted() {
            this.endMotion = event => {
              if (event.animationName === "booth-context-in") event.target.classList.remove("booth-context");
            };
            this.el.addEventListener("animationend", this.endMotion);
            this.syncPanels = (moveFocus = false) => {
              const panels = [...this.el.querySelectorAll("[data-track-panel]")];
              if (!panels.length) return;
              const hash = window.location.hash.slice(1);
              const exact = panels.find(panel => panel.id === hash);
              const current = exact || (hash && panels.find(panel => panel.id === this.currentPanel)) || panels[0];
              const changed = this.currentPanel && this.currentPanel !== current.id;
              this.currentPanel = current.id;
              for (const panel of panels) {
                if (changed) panel.classList.remove("booth-context");
                panel.dataset.current = String(panel === current);
              }
              for (const link of this.el.querySelectorAll("#track-sections-nav a")) {
                if (link.hash === "#" + current.id) link.setAttribute("aria-current", "location");
                else link.removeAttribute("aria-current");
              }
              // Reopen the same explicit section when comparing adjacent tracks.
              const sectionHash = exact ? "#" + exact.id : "";
              for (const link of this.el.querySelectorAll("#track-library-neighbors a")) {
                if (link.hash !== sectionHash) link.setAttribute("href", link.pathname + link.search + sectionHash);
              }
              // The set picker is a different page, so carry the section in its query.
              const planner = this.el.querySelector("#track-use-in-set");
              if (planner) {
                const url = new URL(planner.href);
                if (url.searchParams.get("section") !== (exact?.id || null)) {
                  if (exact) url.searchParams.set("section", exact.id);
                  else url.searchParams.delete("section");
                  planner.setAttribute("href", url.pathname + url.search);
                }
              }
              const scroll = this.el.querySelector("#track-panel-scroll");
              // Mobile anchors use native document flow; the desktop pane alone
              // scrolls and receives focus after the requested section is visible.
              if (moveFocus && (!hash || exact) && getComputedStyle(scroll).overflowY === "auto") {
                scroll.scrollTop = 0;
                current.focus({preventScroll: true});
                // A fragment switch changes task context; patches to the same
                // section and direct entry update quietly. Focus never waits.
                if (changed && !matchMedia("(prefers-reduced-motion: reduce)").matches) {
                  current.classList.add("booth-context");
                }
              }
            };
            this.onHashChange = () => this.syncPanels(true);
            window.addEventListener("hashchange", this.onHashChange);
            this.syncPanels(Boolean(window.location.hash));
          },
          updated() {
            this.syncPanels();
          },
          destroyed() {
            window.removeEventListener("hashchange", this.onHashChange);
            this.el.removeEventListener("animationend", this.endMotion);
          }
        }
      </script>
    </.app_shell>
    """
  end

  attr :track, :map, required: true
  attr :versions, :list, required: true
  attr :origin_params, :map, required: true

  defp version_comparison(assigns) do
    recordings = [assigns.track | assigns.versions]
    names = Enum.frequencies_by(recordings, &{title(&1), &1.tag_artist})
    assigns = assign(assigns, recordings: recordings, names: names)

    ~H"""
    <table class="mt-3 w-full table-fixed text-left text-body-sm">
      <caption class="sr-only">Comparação da faixa aberta com outras gravações</caption>
      <thead class="border-b border-white/10 text-caption text-ink-muted">
        <tr>
          <th scope="col" class="py-2 pr-2 font-medium">Gravação</th>
          <th scope="col" class="w-12 text-right font-medium sm:w-16">Duração</th>
          <th scope="col" class="w-10 text-right font-medium sm:w-16">BPM</th>
          <th scope="col" class="w-12 text-right font-medium sm:w-16">Tom</th>
          <th scope="col" class="hidden w-24 pl-2 text-right font-medium sm:table-cell">Volume</th>
        </tr>
      </thead>
      <tbody class="divide-y divide-white/6">
        <tr
          :for={v <- @recordings}
          id={"track-version-#{v.id}"}
          class={v.id == @track.id && "bg-white/4"}
        >
          <th scope="row" class="py-2 pr-2 text-left font-normal">
            <div class="flex min-w-0 items-center gap-2 sm:gap-3">
              <button
                :if={!needs_recovery?(v)}
                type="button"
                phx-click={
                  JS.dispatch("beatgrid:play",
                    to: "#player-audio",
                    detail: %{src: ~p"/audio/#{v.id}", id: v.id, preview: true}
                  )
                }
                class="booth-feedback flex size-8 shrink-0 items-center justify-center rounded-full border border-primary/30 bg-primary/10 text-primary hover:bg-primary/20"
                title="Ouvir esta versão"
                aria-label={"Ouvir esta versão: #{title(v)} · #{if @names[{title(v), v.tag_artist}] > 1, do: v.rel_path, else: v.tag_artist || v.filename}"}
              >
                <span class="hero-play-mini size-4" aria-hidden="true" />
              </button>
              <div class="min-w-0">
                <span
                  :if={v.id == @track.id}
                  class="block text-caption font-semibold text-primary-soft"
                >Ficha aberta</span>
                <span
                  :if={v.id == @track.id}
                  class="block break-words text-body font-semibold text-ink [overflow-wrap:anywhere]"
                >{title(v)}</span>
                <.link
                  :if={v.id != @track.id}
                  navigate={~p"/track/#{v.id}?#{@origin_params}"}
                  class="block break-words text-body font-semibold text-ink [overflow-wrap:anywhere] hover:text-primary hover:underline"
                >{title(v)}</.link>
                <span class="block break-words text-caption text-ink-muted">
                  {v.tag_artist || "Artista não informado"}<span :if={ver_label(v)}> · {ver_label(v)}</span>
                </span>
                <span
                  :if={@names[{title(v), v.tag_artist}] > 1}
                  class="block break-words font-mono text-caption text-ink-secondary [overflow-wrap:anywhere]"
                >{v.rel_path}</span>
              </div>
            </div>
          </th>
          <td class="text-right font-mono text-ink-secondary tabular-nums">
            {if is_integer(v.duration_ms) and v.duration_ms > 0,
              do: format_ms(v.duration_ms),
              else: "—"}
          </td>
          <td class="text-right font-mono text-ink-secondary tabular-nums">{bpm(v)}</td>
          <td class="text-right"><.camelot_seal value={camelot(v)} /></td>
          <td class="hidden pl-2 text-right font-mono text-ink-secondary tabular-nums sm:table-cell">
            {format_lufs(v.loudness_lufs)}
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  attr :target, :string, required: true
  slot :inner_block, required: true

  defp track_section_link(assigns) do
    ~H"""
    <a
      href={"#" <> @target}
      aria-current={if @target == "track-edit", do: "location"}
      class="booth-feedback booth-press rounded-md text-ink-secondary hover:text-ink hover:underline desk:px-2 desk:py-2 desk:hover:bg-white/5 desk:hover:no-underline desk:aria-[current=location]:bg-primary/15 desk:aria-[current=location]:font-semibold desk:aria-[current=location]:text-primary"
    >
      {render_slot(@inner_block)}
    </a>
    """
  end

  attr :track, :map, required: true

  defp track_gold_toggle(assigns) do
    {gold?, _reason} = Beatgrid.Gold.effective(assigns.track)
    assigns = assign(assigns, gold?: gold?)

    ~H"""
    <button
      type="button"
      phx-click="toggle_gold"
      aria-pressed={if @gold?, do: "true", else: "false"}
      class={[
        "inline-flex shrink-0 items-center gap-1.5 rounded-md border px-2 py-1 text-body-sm font-semibold focus-visible:outline-primary",
        @gold? && "border-amber/40 text-amber",
        not @gold? && "border-white/10 bg-input text-ink-secondary hover:text-ink"
      ]}
    >
      <span aria-hidden="true">
        <.ouro_badge :if={@gold?} track={@track} />
        <span :if={not @gold?} class="hero-star size-3.5" />
      </span>
      Ouro
    </button>
    """
  end

  attr :label, :string, required: true
  attr :value, :any, required: true
  attr :class, :string, default: ""

  defp stat(assigns) do
    ~H"""
    <div class="space-y-1">
      <dt class="text-caption font-semibold uppercase tracking-wider text-ink-faint">{@label}</dt>
      <dd class={["flex min-h-6 items-center font-mono text-body-lg font-semibold", @class]}>
        {@value}
      </dd>
    </div>
    """
  end

  attr :field, :atom, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :display, :any, default: nil
  attr :editing, :atom, default: nil
  attr :type, :string, default: "text"
  attr :placeholder, :string, default: ""
  attr :edited?, :boolean, default: false

  defp editable_row(assigns) do
    ~H"""
    <div class="grid grid-cols-[5rem_minmax(0,1fr)] items-center gap-x-2 gap-y-1.5 py-1.5 desk:py-1">
      <span class="text-[10px] font-semibold uppercase tracking-wider text-ink-faint">
        {@label}
      </span>
      <form
        :if={@editing == @field}
        id={"track-edit-field-#{@field}"}
        phx-submit="save_field"
        phx-remove={
          JS.focus(
            to:
              "#track-edit:has(#track-edit-field-#{@field}:focus-within) #track-edit-trigger-#{@field}"
          )
        }
        class="booth-disclosure col-span-2 flex min-w-0 items-center gap-1.5 sm:col-span-1"
      >
        <input type="hidden" name="field" value={@field} />
        <input
          type={@type}
          name="value"
          value={@value}
          aria-label={@label}
          placeholder={@placeholder}
          phx-mounted={JS.focus()}
          phx-keydown="cancel_edit"
          phx-key="Escape"
          class={[
            "min-w-0 flex-1 rounded-md border border-primary/50 bg-input px-2 py-1 text-body-sm",
            @field in [:year, :bpm, :key] && "font-mono tabular-nums"
          ]}
        />
        <button
          type="submit"
          class="booth-feedback booth-press rounded-md px-2 py-1 text-body-sm font-semibold text-green hover:bg-green/10"
          aria-label={"Salvar #{@label}"}
        >Salvar</button>
        <button
          type="button"
          phx-click={JS.focus() |> JS.push("cancel_edit")}
          class="booth-feedback booth-press rounded-md px-2 py-1 text-body-sm text-ink-muted hover:text-ink"
          aria-label={"Cancelar #{@label}"}
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </form>
      <span :if={@editing != @field} class="flex min-w-0 items-center gap-1.5">
        <span class={[
          "min-w-0 break-words text-body-sm [overflow-wrap:anywhere]",
          @field in [:year, :bpm, :key] && "font-mono tabular-nums",
          @display in [nil, ""] && "text-ink-faint"
        ]}>
          {(@display in [nil, ""] && "—") || @display}
        </span>
        <span :if={@edited?} class="shrink-0 text-[11px] text-primary" title="editado manualmente">
          •
        </span>
        <button
          type="button"
          id={"track-edit-trigger-#{@field}"}
          phx-click="edit_field"
          phx-value-field={@field}
          class="booth-feedback booth-press ml-auto inline-flex size-8 shrink-0 items-center justify-center rounded-md text-ink-muted hover:bg-surface-2 hover:text-ink focus-visible:outline-primary"
          aria-label={"Editar #{@label}"}
          title={"Editar #{@label}"}
        >
          <span class="hero-pencil-square size-4" aria-hidden="true" />
        </button>
      </span>
    </div>
    """
  end

  attr :major, :boolean, default: false
  slot :inner_block, required: true

  defp section_label(assigns) do
    ~H"""
    <h2 :if={@major} class="text-[18px] font-semibold leading-tight text-ink">
      {render_slot(@inner_block)}
    </h2>
    <h3 :if={!@major} class="text-caption font-semibold uppercase tracking-wider text-ink-muted">
      {render_slot(@inner_block)}
    </h3>
    """
  end

  attr :song, :any, required: true

  defp audio_profile(assigns) do
    ~H"""
    <div class="mt-4 space-y-2">
      <.section_label>Perfil de áudio</.section_label>
      <.feature_bar :for={{label, value} <- audio_features(@song)} label={label} value={value} />
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :float, required: true

  defp feature_bar(assigns) do
    ~H"""
    <div class="flex items-center gap-2">
      <span class="w-24 text-[11px] text-ink-muted">{@label}</span>
      <div class="h-[6px] flex-1 rounded-full bg-white/5">
        <div class="h-full rounded-full bg-green" style={"width:#{round(@value * 100)}%"} />
      </div>
      <span class="w-8 text-right font-mono text-[11px] text-ink-secondary">{round(@value * 100)}</span>
    </div>
    """
  end

  defp audio_features(song) do
    [
      {"Energia", song.energy},
      {"Valência", song.valence},
      {"Dançabilidade", song.danceability},
      {"Acústico", song.acousticness}
    ]
    |> Enum.filter(fn {_l, v} -> is_number(v) end)
  end

  defp meta_rows(track) do
    (base_rows(track) ++ song_rows(track.soundcharts_song))
    |> Enum.reject(fn {_k, v} -> v in [nil, "", false] end)
  end

  defp base_rows(track) do
    [
      {"Pasta", folder_label(track.genre_folder)},
      {"Duração", track.duration_ms && format_secs(div(track.duration_ms, 1000))},
      {"Formato", track.format},
      {"Bitrate", track.bitrate_kbps && "#{track.bitrate_kbps} kbps"},
      {"Arquivo", track.rel_path}
    ]
  end

  defp song_rows(nil), do: []

  defp song_rows(song) do
    [
      {"Artista (nuvem)", song.credit_name},
      {"ISRC", song.isrc},
      {"Ano", song.release_date && song.release_date.year},
      {"Gravadora", song.label},
      {"Gêneros", genres(song)},
      {"Compasso", song.time_signature && "#{song.time_signature}/4"},
      {"Idioma", song.language_code}
    ]
  end

  defp genres(song) do
    case Enum.uniq((song.subgenres || []) ++ (song.genres || [])) do
      [] -> nil
      list -> Enum.join(list, ", ")
    end
  end

  defp format_secs(s), do: "#{div(s, 60)}:#{String.pad_leading(to_string(rem(s, 60)), 2, "0")}"

  defp title(track), do: track.tag_title || track.filename

  defp ver_label(track), do: Beatgrid.Library.Version.label(track.tag_title || track.filename)

  defp bpm(track), do: effective_bpm(track)
  defp camelot(track), do: effective_camelot(track)

  # Source-specific values for the analysis breakdown.
  defp sc_bpm(%{soundcharts_song: %{tempo_bpm: b}}) when is_number(b), do: round(b)
  defp sc_bpm(_track), do: nil

  defp sc_camelot(%{soundcharts_song: %{camelot: c}}) when is_binary(c), do: c
  defp sc_camelot(_track), do: nil

  # Flag when Soundcharts and local BPM disagree by more than 10% (incl. half/double).
  defp bpm_discrepancy?(%{soundcharts_song: %{tempo_bpm: a}, bpm_detected: b})
       when is_number(a) and is_number(b) and a > 0 and b > 0,
       do: abs(a - b) / max(a, b) > 0.1

  defp bpm_discrepancy?(_track), do: false

  attr :toast, :any, required: true

  defp enrich_toast(assigns) do
    ~H"""
    <div
      id="track-notice"
      class={[
        "mb-4 flex items-center justify-between gap-4 rounded-lg border px-4 py-2.5",
        if(match?({:error, _}, @toast),
          do: "border-coral/30 bg-coral/10",
          else: "border-green/30 bg-green/10"
        )
      ]}
    >
      <p class="text-body-sm text-ink">{enrich_toast_message(@toast)}</p>
      <button
        phx-click="dismiss_toast"
        aria-label="Fechar aviso"
        class="text-ink-muted hover:text-ink text-body-sm"
      >
        <span class="hero-x-mark-mini size-3.5" aria-hidden="true" />
      </button>
    </div>
    """
  end

  defp enrich_toast_message({:ok, msg}), do: msg
  defp enrich_toast_message({:error, msg}), do: msg
end
