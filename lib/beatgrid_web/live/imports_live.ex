defmodule BeatgridWeb.ImportsLive do
  @moduledoc "Reviews local and online imports and follows their background jobs."
  use BeatgridWeb, :live_view

  import BeatgridWeb.ImportVersions,
    only: [version_list: 1, version_player: 1, video_library_match: 1]

  import BeatgridWeb.UI

  alias Beatgrid.Imports.{PlaylistSets, SpotifySetPreview}
  alias Beatgrid.{Jobs, Library, Repertoire}
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Spotify.Playlist
  alias Beatgrid.YouTube
  alias Beatgrid.YouTube.{Link, Playlists, Preview}
  alias BeatgridWeb.{DeletionPrompt, LocalImportComponent, TrackNavigation}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Library.subscribe_import()
      YouTube.subscribe()
      schedule_refresh()
    end

    {:ok,
     socket
     |> assign(
       page_title: "Importações",
       deletion: nil,
       online_route: ~p"/importados",
       local_route: ~p"/importados?origem=local",
       local_batch: nil,
       local_job: nil,
       local_progress_event: nil,
       filters: %{},
       sort: :recent,
       expanded: MapSet.new(),
       batch: nil,
       download_filter: "all",
       downloads: [],
       video_matches: %{},
       link_focus_request: 0
     )
     |> reset_preview(nil)
     |> load()}
  end

  @impl true
  def handle_params(%{"origem" => "local"} = params, _uri, socket) do
    batch = valid_uuid(params["lote"])

    route =
      if batch, do: ~p"/importados?origem=local&lote=#{batch}", else: ~p"/importados?origem=local"

    {:noreply,
     socket
     |> assign(
       mode: :local,
       deletion: nil,
       audition_id: nil,
       local_batch: batch,
       local_route: route
     )
     |> load_local_job()}
  end

  def handle_params(params, _uri, socket) do
    batch = valid_uuid(params["lote"])

    online_route =
      case Map.take(params, ["lote", "recomendacao", "faixa"]) do
        query when map_size(query) == 0 -> ~p"/importados"
        query -> ~p"/importados?#{query}"
      end

    {:noreply,
     socket
     |> assign(
       mode: :online,
       deletion: nil,
       batch: batch,
       online_route: online_route,
       download_filter:
         if(batch == socket.assigns.batch, do: socket.assigns.download_filter, else: "all")
     )
     |> review_recommendation(wanted(params))
     |> load_activity()}
  end

  # What the DJ came to find: a saved suggestion, or a track whose file is gone.
  defp wanted(params) do
    case {valid_uuid(params["recomendacao"]), valid_uuid(params["faixa"])} do
      {nil, nil} -> nil
      {nil, track_id} -> {:track, track_id}
      {id, _track_id} -> {:recommendation, id}
    end
  end

  defp review_recommendation(socket, wanted) do
    if subject(socket.assigns.recommendation) == wanted,
      do: socket,
      else: socket |> cancel_async(:preview) |> reset_preview(find_wanted(wanted))
  end

  defp subject(nil), do: nil
  defp subject(%{track_id: id, id: nil}), do: {:track, id}
  defp subject(%{id: id}), do: {:recommendation, id}

  defp find_wanted(nil), do: nil
  defp find_wanted({:recommendation, id}), do: Repertoire.get_recommendation(id)

  # No id: the download answers no saved suggestion.
  defp find_wanted({:track, id}) do
    with %{} = track <- Tracks.get(id) do
      %{
        id: nil,
        track_id: id,
        artist: track.tag_artist,
        song: track_title(track),
        youtube_query: nil
      }
    end
  end

  defp reset_preview(socket, recommendation) do
    assign(socket,
      recommendation: recommendation,
      set_offer: nil,
      set_versions: nil,
      review_id: nil,
      urls: "",
      rows: [],
      selected: MapSet.new(),
      spotify: nil,
      audition_id: nil,
      spotify_filter: "all",
      spotify_index: nil,
      loading: false,
      search: nil,
      error: nil
    )
  end

  defp valid_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  defp load_local_job(socket) do
    job = socket.assigns.local_batch && Jobs.local_import_in_batch(socket.assigns.local_batch)
    assign(socket, local_job: job)
  end

  defp refresh_local_job(%{assigns: %{local_job: %{state: state}}} = socket)
       when state not in ["completed", "discarded", "cancelled"],
       do: load_local_job(socket)

  defp refresh_local_job(socket), do: socket

  defp schedule_refresh, do: Process.send_after(self(), :refresh_downloads, 3_000)

  defp load_activity(socket) do
    {jobs, failed} =
      case socket.assigns.batch do
        nil ->
          {Jobs.list_recent(worker: "DownloadWorker", limit: 8), YouTube.failed_download_count()}

        id ->
          jobs = Jobs.downloads_in_batch(id)
          {jobs, Enum.count(jobs, &(&1.state in ["discarded", "cancelled"]))}
      end

    socket
    |> assign(
      set_receipt: socket.assigns.batch && PlaylistSets.receipt(socket.assigns.batch),
      downloads: jobs,
      completed: Enum.count(jobs, &(&1.state == "completed")),
      failed: failed
    )
    |> load_video_matches()
  end

  defp load_video_matches(socket) do
    preview_ids = Enum.map(socket.assigns.rows, & &1.id)

    completed_ids =
      for job <- socket.assigns.downloads, job.state == "completed", do: job_video_id(job)

    assign(socket, video_matches: Tracks.present_youtube_track_ids(preview_ids ++ completed_ids))
  end

  defp job_video_id(%{args: args}) do
    case Link.video(args["video_id"]) do
      {:video, id} -> id
      :invalid -> url_video_id(args["url"])
    end
  end

  defp url_video_id(url) when is_binary(url) do
    case Link.parse(url) do
      {:video, id} -> id
      _ -> nil
    end
  end

  defp url_video_id(_), do: nil

  @impl true
  def handle_info(:refresh_downloads, socket) do
    schedule_refresh()

    {:noreply,
     if(socket.assigns.mode == :online,
       do: load_activity(socket),
       else: refresh_local_job(socket)
     )}
  end

  def handle_info({:import_progress, progress}, socket),
    do: {:noreply, assign(socket, local_progress_event: progress)}

  def handle_info({:tracks_moved, _result}, socket), do: {:noreply, socket}

  def handle_info({:youtube_tick}, %{assigns: %{mode: :local}} = socket),
    do: {:noreply, load(socket)}

  def handle_info({:youtube_tick}, socket), do: {:noreply, socket |> load_activity() |> load()}

  defp load(socket) do
    filters = Map.put(socket.assigns.filters, :sort, socket.assigns.sort)

    %{playlists: playlists, singles: singles} =
      Playlists.group(Tracks.youtube_imports(filters))

    linked = PlaylistSets.linked_sources(Enum.map(playlists, & &1.url))
    assign(socket, playlists: playlists, singles: singles, linked_sets: linked)
  end

  @impl true
  def handle_event("toggle_filter", %{"key" => key}, socket)
      when key in ~w(unfiled unresolved gold) do
    k = String.to_existing_atom(key)
    filters = socket.assigns.filters
    filters = if filters[k], do: Map.delete(filters, k), else: Map.put(filters, k, true)
    {:noreply, socket |> assign(filters: filters) |> load()}
  end

  def handle_event("toggle_filter", _params, socket), do: {:noreply, socket}

  def handle_event("clear_import_filters", _params, socket),
    do: {:noreply, socket |> assign(filters: %{}) |> load()}

  def handle_event("sort", %{"by" => by}, socket) when by in ~w(recent views published) do
    {:noreply, socket |> assign(sort: String.to_existing_atom(by)) |> load()}
  end

  def handle_event("sort", _params, socket), do: {:noreply, socket}

  def handle_event(
        "filter_downloads",
        %{"batch" => batch, "filter" => filter},
        %{assigns: %{mode: :online, batch: batch}} = socket
      )
      when is_binary(batch) and filter in ~w(all pending stopped) do
    {:noreply, assign(socket, download_filter: filter)}
  end

  def handle_event("filter_downloads", _params, socket), do: {:noreply, socket}

  def handle_event(
        "retry_download",
        %{"id" => id, "batch" => batch},
        %{assigns: %{mode: :online, batch: batch}} = socket
      )
      when is_binary(id) and is_binary(batch) do
    job = Enum.find(socket.assigns.downloads, &(Integer.to_string(&1.id) == id))

    socket =
      with %{state: state} <- job,
           true <- Jobs.failed_state?(state),
           :ok <- Jobs.retry_batch_download(job.id, batch) do
        put_flash(socket, :info, "Nova tentativa solicitada para #{download_title(job)}.")
      else
        _ -> put_flash(socket, :error, "Este download já não pode ser retomado neste lote.")
      end

    {:noreply, load_activity(socket)}
  end

  def handle_event("retry_download", _params, socket), do: {:noreply, socket}

  def handle_event("edit_links", %{"urls" => urls}, socket) do
    {:noreply,
     socket
     |> cancel_async(:preview)
     |> assign(
       urls: urls,
       set_offer: nil,
       set_versions: nil,
       audition_id: nil,
       rows: [],
       spotify: nil,
       selected: MapSet.new(),
       loading: false,
       error: nil,
       search: nil
     )}
  end

  def handle_event("preview_links", %{"urls" => input}, socket) do
    urls = String.trim(input)

    socket =
      socket
      |> leave_recommendation()
      |> assign(
        urls: urls,
        set_offer: nil,
        search: nil,
        spotify: nil,
        spotify_filter: "all",
        spotify_index: nil,
        recommendation: nil
      )

    case Playlist.source(urls) do
      {:track, id} = track ->
        {:noreply, start_review(socket, {:spotify_track, id}, fn -> Playlist.preview(track) end)}

      {:playlist, id} ->
        {:noreply, start_review(socket, {:spotify, id}, fn -> Playlist.preview(id) end)}

      :invalid ->
        {:noreply, start_review(socket, :videos, fn -> Preview.list(urls) end)}
    end
  end

  def handle_event(
        "prepare_playlist_set",
        %{"review_id" => token},
        %{
          assigns: %{
            mode: :online,
            review_id: token,
            set_offer: %{provider: :youtube},
            loading: false,
            rows: [_ | _] = rows
          }
        } = socket
      ) do
    save_playlist_set(socket, rows)
  end

  def handle_event(
        "prepare_playlist_set",
        %{"review_id" => token},
        %{
          assigns: %{
            mode: :online,
            review_id: token,
            set_offer: %{provider: :spotify},
            set_versions: nil,
            search: nil,
            loading: false,
            spotify: %{tracks: tracks}
          }
        } = socket
      ) do
    if Enum.all?(tracks, & &1.library_id) do
      save_playlist_set(socket, tracks)
    else
      {:noreply,
       socket
       |> assign(loading: true, error: nil, spotify_index: :set)
       |> start_async(:preview, fn ->
         {:set_versions, {:ok, SpotifySetPreview.prepare(tracks)}}
       end)}
    end
  end

  def handle_event(
        "confirm_playlist_set",
        %{"review_id" => token} = params,
        %{
          assigns: %{
            mode: :online,
            review_id: token,
            set_offer: %{provider: :spotify},
            set_versions: [_ | _] = rows,
            loading: false
          }
        } = socket
      ) do
    case SpotifySetPreview.select(
           rows,
           Map.get(params, "versions", %{}),
           Map.get(params, "alternatives", %{})
         ) do
      {:ok, entries} -> save_playlist_set(socket, entries)
      {:error, error} -> {:noreply, assign(socket, error: error.message)}
    end
  end

  def handle_event(event, _, socket) when event in ~w(prepare_playlist_set confirm_playlist_set),
    do: {:noreply, socket}

  def handle_event("find_version", %{"index" => index}, socket) do
    tracks = if socket.assigns.spotify, do: socket.assigns.spotify.tracks, else: []

    with true <- is_binary(index),
         {i, ""} when i >= 0 <- Integer.parse(index),
         %{artist: artist, title: title} <- Enum.at(tracks, i) do
      {:noreply,
       search_versions(
         assign(socket, recommendation: nil, spotify_index: i),
         artist <> " " <> title
       )}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("filter_spotify", %{"filter" => filter}, socket)
      when filter in ~w(all missing library review),
      do: {:noreply, assign(socket, spotify_filter: filter)}

  def handle_event("filter_spotify", _params, socket), do: {:noreply, socket}

  # Queued downloads keep running: this only leaves the receipt for the next link.
  def handle_event("close_playlist_result", _, socket) do
    {:noreply,
     socket
     |> cancel_async(:preview)
     |> reset_preview(nil)
     |> update(:link_focus_request, &(&1 + 1))
     |> push_patch(to: ~p"/importados")}
  end

  def handle_event("back_to_spotify", _, socket) do
    {:noreply,
     socket
     |> cancel_async(:preview)
     |> assign(
       set_versions: nil,
       search: nil,
       review_id: Uniq.UUID.uuid7(),
       audition_id: nil,
       rows: [],
       selected: MapSet.new(),
       loading: false,
       error: nil
     )}
  end

  def handle_event("find_recommendation", _, %{assigns: %{recommendation: rec}} = socket)
      when not is_nil(rec) do
    {:noreply, search_versions(socket, rec.youtube_query || "#{rec.artist} #{rec.song}")}
  end

  def handle_event("find_recommendation", _params, socket), do: {:noreply, socket}

  def handle_event(
        "toggle_playlist_selection",
        %{"review_id" => id},
        %{assigns: %{mode: :online, review_id: id, rows: rows, selected: selected}} = socket
      ) do
    next =
      if MapSet.size(selected) == length(rows), do: MapSet.new(), else: MapSet.new(rows, & &1.id)

    {:noreply, assign(socket, selected: next)}
  end

  def handle_event("toggle_audition", %{"id" => id}, socket) do
    cond do
      id == socket.assigns.audition_id ->
        {:noreply, assign(socket, :audition_id, nil)}

      Enum.any?(socket.assigns.rows, &(&1.id == id)) ->
        {:noreply, assign(socket, :audition_id, id)}

      true ->
        {:noreply, socket}
    end
  end

  def handle_event(
        "select_downloads",
        %{"review_id" => id} = params,
        %{assigns: %{mode: :online, review_id: id}} = socket
      ) do
    {:noreply,
     assign(socket,
       selected:
         MapSet.intersection(
           MapSet.new(socket.assigns.rows, & &1.id),
           MapSet.new(List.wrap(params["ids"]))
         )
     )}
  end

  def handle_event(
        "confirm_downloads",
        %{"review_id" => id} = params,
        %{assigns: %{mode: :online, review_id: id, rows: [_ | _]}} = socket
      ) do
    ids = List.wrap(params["ids"])
    recommendation_id = socket.assigns.recommendation && socket.assigns.recommendation.id

    case Preview.confirm(socket.assigns.rows, ids, recommendation_id) do
      {:error, :empty_selection} ->
        {:noreply, assign(socket, error: "Selecione ao menos uma faixa.")}

      {:ok, :already_present} ->
        {:noreply,
         put_flash(socket, :info, "Todas as faixas selecionadas já estão na biblioteca.")}

      {:ok, batch} ->
        show_download_batch(socket, batch)

      {:error, _} ->
        {:noreply, assign(socket, error: "Falha ao colocar as faixas na fila. Tente novamente.")}
    end
  end

  # The form may still be visible while its replacement is in transit.
  def handle_event(event, _params, socket)
      when event in ~w(select_downloads toggle_playlist_selection confirm_downloads),
      do: {:noreply, socket}

  def handle_event("toggle_playlist", %{"key" => key}, socket) do
    {:noreply, update(socket, :expanded, &toggle(&1, key))}
  end

  def handle_event("create_set", %{"key" => key}, socket) do
    case Enum.find(socket.assigns.playlists, &(&1.key == key)) do
      nil ->
        {:noreply, put_flash(socket, :error, "Playlist não encontrada — atualize a página.")}

      playlist ->
        case PlaylistSets.for_source(playlist.url) do
          nil -> create_history_set(socket, playlist)
          set -> {:noreply, push_navigate(socket, to: ~p"/set/#{set.id}")}
        end
    end
  end

  def handle_event("toggle_gold", %{"id" => id}, socket) do
    socket =
      with %{} = track <- Tracks.get(id),
           {:ok, _updated} <- Library.toggle_gold(track) do
        socket
      else
        nil -> put_flash(socket, :error, "Faixa não encontrada.")
        {:error, _reason} -> put_flash(socket, :error, "Não foi possível alterar o Selo Ouro.")
      end

    {:noreply, load(socket)}
  end

  def handle_event(
        "prepare_delete",
        %{"id" => id, "version" => version},
        %{assigns: %{mode: :online}} = socket
      ) do
    with %{} = track <- visible_import(socket.assigns, id),
         {:ok, prompt} <- Library.prepare_deletion(track, version) do
      {:noreply, assign(socket, deletion: prompt)}
    else
      error -> deletion_error(socket, error)
    end
  end

  def handle_event(
        "delete",
        %{"id" => id, "token" => token},
        %{assigns: %{mode: :online, deletion: %{id: id, token: token} = prompt}} = socket
      ) do
    socket = assign(socket, deletion: nil)

    with %{} = track <- visible_import(socket.assigns, id),
         {:ok, _deleted} <- Library.hard_delete(track, prompt) do
      {:noreply, load(socket)}
    else
      error -> deletion_error(socket, error)
    end
  end

  def handle_event(event, _, socket)
      when event in ~w(prepare_delete cancel_delete delete),
      do: {:noreply, assign(socket, deletion: nil)}

  defp deletion_error(socket, error) do
    socket = socket |> assign(deletion: nil) |> load()

    case error do
      nil ->
        {:noreply, changed_import(socket)}

      {:error, code} when code in [:source_missing, :source_changed] ->
        {:noreply, changed_import(socket)}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Não foi possível apagar a faixa.")}
    end
  end

  defp visible_import(assigns, id) do
    Enum.find(assigns.singles, &(&1.id == id)) ||
      Enum.find_value(assigns.playlists, fn playlist ->
        if MapSet.member?(assigns.expanded, playlist.key),
          do: Enum.find(playlist.tracks, &(&1.id == id))
      end)
  end

  defp changed_import(socket),
    do: put_flash(socket, :error, "A lista mudou. Confira o arquivo antes de apagar.")

  defp show_download_batch(socket, batch) do
    catalog = socket.assigns.spotify
    playlist = if catalog && is_nil(catalog[:track_url]), do: catalog

    {:noreply,
     socket
     |> assign(
       rows: [],
       audition_id: nil,
       spotify: playlist,
       set_offer: playlist && socket.assigns.set_offer,
       set_versions: nil,
       review_id: Uniq.UUID.uuid7(),
       urls: if(playlist, do: socket.assigns.urls, else: ""),
       search: nil,
       selected: MapSet.new(),
       error: nil,
       recommendation: nil
     )
     |> push_patch(to: ~p"/importados?lote=#{batch}")}
  end

  defp create_history_set(socket, playlist) do
    case Playlists.create_set(playlist) do
      {:ok, set} ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           "Set “#{set.name}” criado com #{playlist.count} faixas e transições sugeridas."
         )
         |> push_navigate(to: ~p"/set/#{set.id}")}

      {:error, _reason} ->
        {:noreply,
         socket
         |> put_flash(:error, "Não deu pra criar o set desta playlist — tente de novo.")
         |> load()}
    end
  end

  defp save_playlist_set(socket, entries) do
    offer = socket.assigns.set_offer

    case PlaylistSets.import(offer.url, offer.title, entries) do
      {:ok, set} ->
        {:noreply, socket |> reset_preview(nil) |> push_patch(to: ~p"/importados?lote=#{set.id}")}

      {:error, %Beatgrid.Error{message: message}} ->
        {:noreply, assign(socket, error: message)}

      {:error, _} ->
        {:noreply, assign(socket, error: "Não foi possível criar o set. Tente novamente.")}
    end
  end

  defp offer_set(socket, provider, url, title) do
    assign(socket,
      set_offer: %{
        provider: provider,
        url: url,
        title: title,
        existing: PlaylistSets.for_source(url)
      }
    )
  end

  defp leave_recommendation(%{assigns: %{recommendation: nil}} = socket), do: socket

  defp leave_recommendation(socket) do
    batch = socket.assigns.batch
    push_patch(socket, to: if(batch, do: ~p"/importados?lote=#{batch}", else: ~p"/importados"))
  end

  defp search_versions(socket, query) do
    start_review(assign(socket, search: query), :search, fn -> Preview.search(query) end)
  end

  defp start_review(socket, kind, fun) do
    socket
    |> assign(
      loading: true,
      error: nil,
      review_id: nil,
      set_versions: nil,
      audition_id: nil,
      rows: [],
      selected: MapSet.new()
    )
    |> start_async(:preview, fn -> {kind, fun.()} end)
  end

  @impl true
  def handle_async(:preview, _, %{assigns: %{loading: false}} = socket), do: {:noreply, socket}

  def handle_async(
        :preview,
        {:ok, {{:spotify_track, id}, {:ok, %{tracks: [track]} = catalog}}},
        socket
      ) do
    catalog = Map.put(catalog, :track_url, "https://open.spotify.com/track/" <> id)

    {:noreply,
     socket
     |> assign(spotify: catalog, spotify_index: 0)
     |> search_versions(track.artist <> " " <> track.title)}
  end

  def handle_async(:preview, {:ok, {:set_versions, {:ok, rows}}}, socket) do
    {:noreply, assign(socket, loading: false, set_versions: rows, review_id: Uniq.UUID.uuid7())}
  end

  def handle_async(:preview, {:ok, {{:spotify, id}, {:ok, catalog}}}, socket) do
    {:noreply,
     socket
     |> assign(loading: false, spotify: catalog, review_id: Uniq.UUID.uuid7())
     |> offer_set(:spotify, "https://open.spotify.com/playlist/" <> id, catalog.title)}
  end

  def handle_async(:preview, {:ok, {kind, {:ok, rows}}}, socket) do
    socket = socket |> assign(rows: rows, review_id: Uniq.UUID.uuid7()) |> load_video_matches()

    socket =
      with :videos <- kind,
           {:playlist, _} = source <- Link.parse(socket.assigns.urls),
           [%{playlist_url: url} | _] when is_binary(url) <- rows,
           true <- url == Link.url(source) and Enum.all?(rows, &(&1.playlist_url == url)) do
        title = Enum.find_value(rows, "Playlist do YouTube", & &1.playlist_title)
        offer_set(socket, :youtube, url, title)
      else
        _ -> socket
      end

    selected =
      for row <- rows,
          kind == :videos,
          is_nil(row.playlist_url),
          not Map.has_key?(socket.assigns.video_matches, row.id),
          into: MapSet.new(),
          do: row.id

    {:noreply, assign(socket, loading: false, selected: selected)}
  end

  def handle_async(:preview, {:ok, {_, {:error, %Beatgrid.Error{message: message}}}}, socket),
    do: {:noreply, assign(socket, loading: false, error: message)}

  def handle_async(:preview, _, socket),
    do:
      {:noreply,
       assign(socket,
         loading: false,
         error: "Não foi possível consultar as faixas. Tente novamente."
       )}

  # Only a batch song held back by YouTube's limit waits to try again without having failed.
  defp download_issue(%{state: "retryable", errors: []}),
    do: "Esperando o limite do YouTube nesta conexão passar."

  defp download_issue(%{state: state, errors: [_ | _]} = job)
       when state in ["retryable", "discarded", "cancelled"],
       do: Jobs.Failure.cause(job).message || "Consulte a última tentativa na fila."

  defp download_issue(_), do: nil

  defp download_queue_path(0), do: ~p"/jobs?worker=DownloadWorker"
  defp download_queue_path(_failed), do: ~p"/jobs?state=failed&worker=DownloadWorker"

  defp download_queue_label(_batch, 0), do: "Ver fila e tentativas"
  defp download_queue_label(nil, _failed), do: "Ver falhas na fila"
  defp download_queue_label(_batch, _failed), do: "Ver falhas de todos os downloads"

  defp download_title(job), do: job.args["title"] || job.args["video_id"] || job.args["url"]

  defp download_state("available"), do: "Na fila"
  defp download_state("executing"), do: "Baixando"
  defp download_state("completed"), do: "Importada"
  defp download_state("retryable"), do: "Aguardando nova tentativa"
  defp download_state("scheduled"), do: "Agendada"
  defp download_state("cancelled"), do: "Cancelada"
  defp download_state("suspended"), do: "Pausada"
  defp download_state(_), do: "Falhou"

  defp download_timing(%{
         state: "completed",
         attempt: 1,
         inserted_at: queued,
         attempted_at: started,
         completed_at: finished
       })
       when not is_nil(started) and not is_nil(finished) do
    "Fila #{elapsed(started, queued)} · Importação #{elapsed(finished, started)}"
  end

  defp download_timing(_), do: nil

  defp elapsed(later, earlier) do
    case max(0, DateTime.diff(later, earlier, :millisecond)) do
      ms when ms < 1_000 -> "<1s"
      ms when ms < 60_000 -> "#{div(ms, 1_000)}s"
      ms -> "#{div(ms, 60_000)}min #{div(rem(ms, 60_000), 1_000)}s"
    end
  end

  defp download_state_color("completed"), do: "text-green"
  defp download_state_color("executing"), do: "text-primary-soft"
  defp download_state_color(state) when state in ["retryable", "suspended"], do: "text-amber"
  defp download_state_color("discarded"), do: "text-coral-soft"
  defp download_state_color(_state), do: "text-ink-muted"

  defp toggle(set, key) do
    if MapSet.member?(set, key), do: MapSet.delete(set, key), else: MapSet.put(set, key)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.app_shell flash={@flash} active={:importados} socket={@socket} viewport>
      <DeletionPrompt.dialog :if={@deletion} prompt={@deletion} event="delete" />
      <div class={[
        "mx-auto w-full max-w-[1600px] px-3 py-4 sm:px-6 sm:py-5 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col desk:px-4 desk:py-3",
        @mode == :online && @downloads != [] && "desk:min-[2000px]:max-w-[2120px]"
      ]}>
        <header class="desk:mb-3 desk:flex desk:shrink-0 desk:flex-wrap desk:items-center desk:gap-x-6 desk:gap-y-2 desk:border-b desk:border-white/8 desk:pb-3">
          <h1 class="mb-3 text-[22px] font-semibold desk:mb-0">Importações</h1>
          <nav
            id="import-sources"
            aria-label="Origem da importação"
            class="mb-4 inline-flex max-w-full flex-wrap gap-1 rounded-md border border-white/10 bg-surface p-1 desk:mb-0"
          >
            <.link
              patch={@online_route}
              aria-current={@mode == :online && "page"}
              class="booth-feedback inline-flex min-h-8 items-center rounded-sm px-2.5 text-body-sm font-semibold text-ink-muted hover:text-ink aria-[current=page]:bg-pill aria-[current=page]:text-ink"
            >
              <.icon name="hero-link" class="mr-1.5 size-4" /> YouTube e Spotify
            </.link>
            <.link
              patch={@local_route}
              aria-current={@mode == :local && "page"}
              class="booth-feedback inline-flex min-h-8 items-center rounded-sm px-2.5 text-body-sm font-semibold text-ink-muted hover:text-ink aria-[current=page]:bg-pill aria-[current=page]:text-ink"
            >
              <.icon name="hero-folder" class="mr-1.5 size-4" /> Pasta ou arquivo
            </.link>
          </nav>
        </header>

        <.live_component
          module={LocalImportComponent}
          id="local-import"
          active={@mode == :local}
          batch={@local_batch}
          job={@local_job}
          progress_event={@local_progress_event}
        />
        <.online_imports :if={@mode == :online} {assigns} />
      </div>
    </.app_shell>
    """
  end

  defp spotify_focus(:set), do: "#prepare-playlist-set"
  defp spotify_focus(index) when is_integer(index), do: "#spotify-version-#{index}"
  defp spotify_focus(_), do: "#spotify-filters [aria-pressed=true]"

  attr :catalog, :map, required: true
  attr :filter, :string, required: true
  attr :focus, :string, required: true
  attr :batch, :string, default: nil

  defp spotify_catalog(assigns) do
    tracks = Enum.with_index(assigns.catalog.tracks)

    {review, classified} = Enum.split_with(tracks, fn {track, _} -> track.library_review end)

    {in_library, missing} =
      Enum.split_with(classified, fn {track, _} -> track.library_match_count > 0 end)

    visible =
      case assigns.filter do
        "review" -> review
        "missing" -> missing
        "library" -> in_library
        "all" -> tracks
      end

    assigns =
      assign(assigns,
        visible: visible,
        pending: length(review),
        counts:
          [
            {"all", "Todas", length(tracks)},
            {"missing", "Faltam", length(missing)},
            {"library", "Na biblioteca", length(in_library)}
          ] ++ if(review == [], do: [], else: [{"review", "Conferir", length(review)}])
      )

    ~H"""
    <section
      id="spotify-catalog"
      aria-label="Prévia da playlist do Spotify"
      class="mt-2 border-t border-white/10 pt-3 desk:flex desk:min-h-0 desk:flex-1 desk:flex-col"
    >
      <p class="booth-context text-body-sm text-ink-muted">Faixas da prévia pública do Spotify</p>
      <p
        :if={@catalog[:partial?] || @catalog[:unread] not in [nil, 0]}
        id="spotify-incomplete"
        role="status"
        class="mt-1 text-body-sm text-coral-soft"
      >
        {if @catalog[:partial?],
          do:
            "O Spotify só mostra as 100 primeiras faixas. Se a playlist for maior, ponha o resto em outra playlist e importe também."}
        {case @catalog[:unread] do
          none when none in [nil, 0] -> nil
          1 -> "1 faixa veio sem título e ficou de fora."
          n -> "#{n} faixas vieram sem título e ficaram de fora."
        end}
      </p>
      <div
        id="spotify-filters"
        role="group"
        aria-label="Filtrar por presença na biblioteca"
        class="my-2 flex flex-wrap gap-1.5 desk:shrink-0"
      >
        <button
          :for={{key, label, count} <- @counts}
          type="button"
          phx-click="filter_spotify"
          phx-value-filter={key}
          aria-pressed={to_string(@filter == key)}
          aria-controls="spotify-tracks"
          class={["inline-flex min-h-9 items-center gap-1.5", chip_class(@filter == key)]}
        >
          {label} <span class="font-mono tabular-nums">{count}</span>
        </button>
      </div>
      <ol
        id="spotify-tracks"
        aria-label="Faixas da playlist"
        class="max-h-96 overflow-y-auto desk:min-h-0 desk:max-h-none desk:flex-1"
        phx-mounted={JS.focus(to: @focus)}
      >
        <li
          :for={{track, i} <- @visible}
          value={i + 1}
          class="grid grid-cols-[auto_minmax(0,1fr)_auto] items-center gap-x-2 border-b border-white/6 py-2 sm:gap-x-3"
        >
          <span
            aria-hidden="true"
            class="min-w-5 text-right font-mono text-caption tabular-nums text-ink-faint"
          >{i + 1}</span>
          <div class="min-w-0">
            <p class="break-words text-body font-semibold">{track.title}</p>
            <p class="break-words text-body-sm text-ink-muted">{track.artist}</p>
            <.spotify_library_match
              track={track}
              batch={@batch}
              label="Faixa correspondente na biblioteca"
            />
          </div>
          <button
            id={"spotify-version-#{i}"}
            type="button"
            phx-click="find_version"
            phx-value-index={i}
            aria-label={"Buscar versões de #{track.title} no YouTube"}
            class="min-h-11 rounded-sm px-2 text-body-sm font-medium text-primary-soft hover:bg-input hover:underline"
          >Buscar versões</button>
        </li>
      </ol>
      <p :if={@visible == []} role="status" class="py-3 text-body-sm text-ink-muted">
        {cond do
          @catalog.tracks == [] -> "A prévia pública está vazia."
          @pending == 1 -> "Ainda há 1 faixa por conferir. Veja se os artistas coincidem."
          @pending > 1 -> "Ainda há #{@pending} faixas por conferir. Veja se os artistas coincidem."
          @filter == "library" -> "Nenhuma faixa desta prévia foi encontrada na biblioteca."
          true -> "Todas as faixas desta prévia estão na biblioteca."
        end}
      </p>
    </section>
    """
  end

  attr :track, :map, required: true
  attr :batch, :string, default: nil
  attr :label, :string, required: true

  defp spotify_library_match(assigns) do
    ~H"""
    <.link
      :if={@track.library_id}
      navigate={TrackNavigation.from_imports(@track.library_id, :online, @batch)}
      aria-label={"Abrir #{@track.title} na biblioteca"}
      title="Mesmo artista e título; a versão pode ser diferente"
      class="inline-block py-1 text-body-sm text-primary-soft underline"
    >{@label}</.link>
    <span :if={@track.library_review} class="text-body-sm text-primary-soft">
      Confira os artistas na biblioteca antes de baixar
    </span>
    <span
      :if={!@track.library_review && @track.library_match_count > 1}
      class="text-caption text-ink-muted"
    >
      {@track.library_match_count} faixas com este artista e título na biblioteca
    </span>
    """
  end

  defp download_activity(assigns) do
    total = length(assigns.downloads)

    visible =
      case assigns.download_filter do
        "pending" ->
          Enum.reject(assigns.downloads, &(&1.state in ["completed", "discarded", "cancelled"]))

        "stopped" ->
          Enum.filter(assigns.downloads, &(&1.state in ["discarded", "cancelled"]))

        "all" ->
          assigns.downloads
      end

    assigns =
      assign(assigns,
        visible_downloads: visible,
        total: total,
        pending: if(assigns.batch, do: total - assigns.completed - assigns.failed)
      )

    ~H"""
    <section
      id="download-activity"
      data-batch={@batch}
      phx-hook=".DownloadActivityFocus"
      aria-labelledby={if @batch, do: "batch-title-#{@batch}", else: "recent-downloads-title"}
      class={[
        "min-w-0 rounded-lg border border-white/8 bg-surface p-4 desk:flex desk:min-h-0 desk:flex-col desk:p-3",
        if(@batch,
          do: "desk:max-h-full desk:overflow-y-auto desk:min-[2000px]:self-start",
          else:
            "desk:max-h-[36%] desk:shrink-0 desk:min-[2000px]:max-h-full desk:min-[2000px]:self-start"
        )
      ]}
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h2
          id={if @batch, do: "batch-title-#{@batch}", else: "recent-downloads-title"}
          tabindex={@batch && "-1"}
          class="text-heading font-semibold"
        >
          {if @batch, do: "Lote de downloads", else: "Downloads recentes"}
        </h2>
        <.link
          :if={@batch}
          id="download-recent-link"
          patch={~p"/importados"}
          class="text-body-sm text-primary-soft underline"
        >Ver recentes</.link>
      </div>
      <div :if={@set_receipt} id="playlist-set-receipt" class="mt-2 space-y-1">
        <p class="break-words text-body font-semibold">{@set_receipt.name}</p>
        <p role="status" class="text-body-sm text-ink-muted">
          {@set_receipt.ready} de {@set_receipt.total} faixas localizadas
        </p>
        <div class="flex flex-wrap gap-x-4">
          <.link
            navigate={~p"/set/#{@set_receipt.id}"}
            class="inline-flex min-h-8 items-center text-body-sm font-semibold text-primary-soft underline"
          >Abrir set</.link>
          <a
            href={@set_receipt.url}
            target="_blank"
            rel="noopener"
            class="inline-flex min-h-8 items-center text-body-sm text-ink-muted underline"
          >Playlist original</a>
          <button
            id="close-playlist-result"
            type="button"
            phx-click="close_playlist_result"
            class="booth-feedback booth-press min-h-8 rounded-md border border-white/10 bg-input px-3 text-body-sm font-semibold text-ink-secondary hover:text-ink"
          >Importar outra playlist</button>
        </div>
      </div>
      <div class="mt-2 flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1">
        <div class="min-w-0 space-y-1">
          <p
            :if={@downloads != []}
            class="flex flex-wrap items-baseline gap-x-1.5 text-body-sm text-ink-muted"
            role="status"
          >
            <span class={["font-mono text-ink tabular-nums", @batch && "text-title font-semibold"]}>{@completed}/{@total}</span>
            {if @batch, do: "importados", else: "concluídos"}
          </p>
          <p :if={@downloads == [] && !@set_receipt} class="text-body-sm text-ink-muted">
            {if @batch,
              do: "Nenhum download encontrado neste lote.",
              else: "Nenhum download recente."}
          </p>
          <p
            :if={@failed > 0}
            id="download-failures"
            role="status"
            class="text-body-sm text-coral-soft"
          >
            {if @batch,
              do: "Falhas e cancelamentos neste lote:",
              else: "Falhas e cancelamentos no histórico:"}
            <span class="font-mono font-semibold tabular-nums">{@failed}</span>
          </p>
        </div>
        <.link
          id="download-queue-link"
          navigate={download_queue_path(@failed)}
          class="inline-flex min-h-7 items-center text-body-sm text-primary-soft underline"
        >{download_queue_label(@batch, @failed)}</.link>
      </div>
      <div :if={@batch && @total > 0} class="mt-2 space-y-3">
        <progress
          max={@total}
          value={@completed}
          aria-label="Downloads importados no lote"
          class="block h-1 w-full overflow-hidden rounded-full border-0 bg-pill text-primary accent-primary [&::-moz-progress-bar]:bg-primary [&::-webkit-progress-bar]:bg-pill [&::-webkit-progress-value]:bg-primary"
        />
        <div role="group" aria-label="Mostrar downloads do lote" class="flex flex-wrap gap-1.5">
          <button
            :for={
              {filter, label, count} <- [
                {"all", "Todos", @total},
                {"pending", "Pendentes", @pending},
                {"stopped", "Interrompidos", @failed}
              ]
            }
            type="button"
            id={"download-filter-#{filter}"}
            phx-click="filter_downloads"
            phx-value-batch={@batch}
            phx-value-filter={filter}
            aria-pressed={to_string(@download_filter == filter)}
            aria-controls="download-rows"
            class={["inline-flex items-center gap-1.5", chip_class(@download_filter == filter)]}
          >{label} <span class="font-mono tabular-nums">{count}</span></button>
        </div>
      </div>
      <ul
        :if={@downloads != []}
        id="download-rows"
        aria-label="Histórico de downloads"
        class="mt-2 max-h-72 overflow-y-auto desk:min-h-0 desk:max-h-none desk:flex-1"
      >
        <li
          :for={job <- @visible_downloads}
          id={"download-job-#{job.id}"}
          class="grid grid-cols-[minmax(0,1fr)_auto] items-baseline gap-x-3 border-b border-white/6 py-2 text-body-sm"
        >
          <span class="min-w-0 break-words">{download_title(job)}</span>
          <span class={["text-right text-caption", download_state_color(job.state)]}>{download_state(
            job.state
          )}</span>
          <span
            :if={timing = download_timing(job)}
            class="col-span-2 font-mono text-caption text-ink-muted"
          >{timing}</span>
          <div
            :if={download_issue(job) || (@batch && Jobs.failed_state?(job.state))}
            class="col-span-2 flex flex-wrap items-baseline justify-between gap-x-3 gap-y-1"
          >
            <span
              :if={issue = download_issue(job)}
              class="min-w-0 flex-1 basis-44 break-words text-caption text-amber"
            >{issue}</span>
            <button
              :if={@batch && Jobs.failed_state?(job.state)}
              id={"retry-download-#{job.id}"}
              type="button"
              aria-label={"Tentar novamente o download de #{download_title(job)}"}
              phx-click="retry_download"
              phx-value-id={job.id}
              phx-value-batch={@batch}
              class="booth-feedback inline-flex min-h-7 items-center gap-1.5 rounded-sm text-body-sm font-semibold text-primary-soft hover:underline"
            >
              <.icon name="hero-arrow-path" class="size-3.5" /> Tentar novamente
            </button>
          </div>
          <.video_library_match
            :if={job.state == "completed"}
            ids={Map.get(@video_matches, job_video_id(job), [])}
            title={download_title(job)}
            batch={@batch}
            completed?={true}
          />
        </li>
      </ul>
      <p
        :if={@total > 0 && @visible_downloads == []}
        role="status"
        class="py-3 text-body-sm text-ink-muted"
      >
        {if @download_filter == "pending",
          do: "Nenhuma pendência neste lote.",
          else: "Nenhum download interrompido neste lote."}
      </p>
    </section>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".DownloadActivityFocus">
      export default {
        mounted() {
          this.focusBatchHeading()
        },
        beforeUpdate() {
          this.batch = this.el.dataset.batch
          this.retry = this.el.querySelector('button[phx-click="retry_download"]:focus')
        },
        updated() {
          if (this.batch !== this.el.dataset.batch) {
            this.focusBatchHeading()
          } else if (this.retry && !this.retry.isConnected && document.activeElement === document.body) {
            this.el.querySelector('button[aria-pressed="true"]')?.focus()
          }
        },
        focusBatchHeading() {
          if (this.el.dataset.batch && document.activeElement === document.body) {
            this.el.querySelector("h2").focus()
          }
        }
      }
    </script>
    """
  end

  defp online_imports(assigns) do
    entering_links? =
      is_nil(assigns.recommendation) and is_nil(assigns.spotify) and assigns.rows == []

    assigns =
      assign(assigns,
        entering_links?: entering_links?,
        audition: assigns.audition_id && Enum.find(assigns.rows, &(&1.id == assigns.audition_id)),
        next_import?: entering_links? and not is_nil(assigns.batch),
        playlist_title_counts: Enum.frequencies_by(assigns.playlists, & &1.title)
      )

    ~H"""
    <div class={[
      "desk:grid desk:min-h-0 desk:flex-1 desk:gap-3",
      if(@rows == [],
        do: "desk:grid-cols-[minmax(0,2fr)_minmax(0,3fr)]",
        else: "desk:grid-cols-[minmax(0,1.1fr)_minmax(0,1fr)]"
      ),
      @downloads != [] &&
        if(@batch,
          do: "desk:min-[2000px]:grid-cols-[minmax(0,1.6fr)_minmax(0,1.2fr)_minmax(0,2fr)]",
          else: "desk:min-[2000px]:grid-cols-[minmax(0,1.4fr)_minmax(0,1fr)_minmax(0,2.2fr)]"
        )
    ]}>
      <div class={[
        "mb-6 grid items-start gap-4 xl:grid-cols-[minmax(0,1fr)_360px] desk:mb-0 desk:flex desk:min-h-0 desk:flex-col desk:items-stretch desk:gap-3",
        @downloads != [] && "desk:min-[2000px]:contents"
      ]}>
        <.download_activity :if={@batch} {assigns} />
        <section
          class={[
            "min-w-0 rounded-lg border border-white/8 bg-surface p-4 desk:flex desk:min-h-0 desk:flex-col desk:overflow-y-auto desk:p-3",
            (@spotify || @rows != []) && "desk:flex-1",
            @downloads != [] && is_nil(@spotify) && @rows == [] && "desk:min-[2000px]:self-start"
          ]}
          aria-labelledby="online-import-title"
        >
          <h2
            :if={is_nil(@recommendation) && !@next_import?}
            id="online-import-title"
            class="booth-context break-words text-[18px] font-semibold desk:shrink-0"
          >
            {if @spotify && !@spotify[:track_url],
              do: @spotify.title,
              else: "Importar música ou playlist"}
          </h2>
          <div :if={@recommendation} id="recommendation-review" class="desk:shrink-0">
            <h2 id="online-import-title" class="break-words text-heading font-semibold">
              {@recommendation.song}
            </h2>
            <p class="mt-1 break-words text-body-lg text-ink-secondary">{@recommendation.artist}</p>
            <div class="mt-3 flex flex-wrap items-center gap-2">
              <.link
                navigate={~p"/?search=#{@recommendation.song}"}
                class="booth-feedback booth-press inline-flex min-h-9 items-center gap-1.5 rounded-md border border-primary/35 bg-primary/10 px-3 text-body-sm font-semibold text-primary-soft"
              >
                <.icon name="hero-magnifying-glass" class="size-4" /> Buscar na Biblioteca
              </.link>
              <button
                type="button"
                phx-click="find_recommendation"
                disabled={@loading}
                class="booth-feedback booth-press min-h-9 rounded-md border border-white/10 bg-input px-3 text-body-sm font-semibold text-ink-secondary hover:text-ink disabled:opacity-50"
              >Buscar versões no YouTube</button>
            </div>
          </div>
          <details
            id={
              cond do
                @next_import? -> "playlist-source-#{@batch}"
                @entering_links? -> "playlist-source"
                true -> "playlist-source-review"
              end
            }
            phx-mounted={JS.ignore_attributes("open")}
            open={@entering_links? && (!@next_import? || @urls != "")}
            class={["desk:shrink-0", @recommendation && "mt-3 border-t border-white/8 pt-1"]}
          >
            <summary
              hidden={@entering_links? && !@next_import?}
              class={
                if @next_import?,
                  do: "group cursor-pointer list-none",
                  else: "w-fit cursor-pointer py-2 text-body-sm text-primary-soft"
              }
            >
              <h2
                :if={@next_import?}
                id="online-import-title"
                class="flex min-h-8 items-center gap-2 text-body-lg font-semibold text-ink-secondary group-hover:text-ink"
              >
                <.icon name="hero-link" class="size-4 shrink-0 text-ink-muted" />
                Importar outros links
                <.icon
                  name="hero-chevron-down"
                  class="ms-auto size-4 text-ink-muted [[open]>summary_&]:rotate-180 motion-safe:transition-transform"
                />
              </h2>
              <span :if={!@next_import?}>{if @recommendation,
                do: "Importar de outro link",
                else: "Alterar links"}</span>
            </summary>
            <form
              id="link-preview"
              phx-submit="preview_links"
              phx-change="edit_links"
              class={["mt-3", (@spotify || @rows != []) && "booth-panel"]}
            >
              <label for="import-urls" class="block text-body font-semibold">Link do Spotify ou do YouTube</label>
              <p id="link-hint" class="mb-2 text-body-sm text-ink-muted">
                No Spotify, cole uma faixa ou uma playlist para encontrar versões no YouTube. Para vários links do YouTube, use um por linha.
              </p>
              <div class="flex flex-col items-end gap-2">
                <textarea
                  id="import-urls"
                  phx-hook=".FocusOnRequest"
                  data-focus-request={@link_focus_request}
                  name="urls"
                  rows="2"
                  aria-describedby="link-hint"
                  placeholder="Cole o link da música ou playlist"
                  class="w-full min-w-0 rounded-md border border-white/10 bg-input px-3 py-2 text-body"
                >{@urls}</textarea>
                <button
                  type="submit"
                  disabled={@loading}
                  class={[
                    "booth-feedback booth-press rounded-md px-4 py-2 text-body-sm font-semibold disabled:opacity-50",
                    if(is_nil(@spotify) && @rows == [],
                      do: "bg-primary-deep text-white",
                      else: "border border-white/10 bg-input text-ink-secondary hover:text-ink"
                    )
                  ]}
                >{if @loading, do: "Consultando…", else: "Conferir músicas"}</button>
              </div>
            </form>
          </details>

          <div
            :if={@set_offer && !@search && !@loading && !@set_versions}
            class="mt-2 flex flex-wrap items-center gap-x-3 gap-y-1"
          >
            <.link
              :if={@set_offer.existing}
              id="open-playlist-set"
              navigate={~p"/set/#{@set_offer.existing.id}"}
              class="inline-flex min-h-9 items-center text-body font-semibold text-primary-soft underline"
            >Abrir set da playlist</.link>
            <button
              :if={!@set_offer.existing}
              id="prepare-playlist-set"
              type="button"
              phx-click="prepare_playlist_set"
              phx-value-review_id={@review_id}
              disabled={@spotify && @spotify.tracks == []}
              class="booth-feedback booth-press min-h-9 rounded-sm bg-primary-deep px-4 py-2 text-body-sm font-semibold text-white disabled:opacity-50"
            >
              {if @set_offer.provider == :spotify,
                do: "Montar set da playlist",
                else: "Criar set da playlist inteira"}
            </button>
            <p :if={!@set_offer.existing} class="text-body-sm text-ink-muted">
              {if @set_offer.provider == :spotify,
                do: "Use as faixas locais e confira as versões que faltam.",
                else: "Mantém a ordem e baixa só as faixas que faltam."}
            </p>
          </div>
          <button
            :if={
              @set_offer && @set_offer.provider == :spotify && !@search && (@loading || @set_versions)
            }
            id="back-to-playlist"
            type="button"
            phx-mounted={JS.focus()}
            phx-click="back_to_spotify"
            class="booth-feedback booth-press mt-1 inline-flex min-h-9 shrink-0 items-center gap-1.5 self-start text-body-sm font-medium text-primary-soft hover:underline"
          >
            <.icon name="hero-arrow-left-mini" class="size-4" /> Voltar à playlist
          </button>
          <BeatgridWeb.PlaylistSetReview.versions
            :if={@set_versions}
            rows={@set_versions}
            review_id={@review_id}
          />

          <.spotify_catalog
            :if={@spotify && is_nil(@search) && !@set_versions && !@loading}
            catalog={@spotify}
            batch={@batch}
            filter={@spotify_filter}
            focus={spotify_focus(@spotify_index)}
          />
          <div
            :if={track = @spotify && @search && Enum.at(@spotify.tracks, @spotify_index)}
            id="spotify-versions"
            class="booth-context mt-3 border-t border-white/10 pt-3"
          >
            <button
              :if={is_nil(@spotify[:track_url])}
              id="back-to-spotify"
              type="button"
              phx-click="back_to_spotify"
              class="inline-flex min-h-9 items-center gap-1.5 text-body-sm text-primary-soft hover:underline"
            >
              <.icon name="hero-arrow-left-mini" class="size-4" /> Voltar à playlist
            </button>
            <h3
              id="spotify-version-heading"
              tabindex="-1"
              phx-mounted={JS.focus()}
              class="mt-1 break-words text-body-lg font-semibold"
            >
              Versões de {track.title}
            </h3>
            <p class="text-body-sm text-ink-muted">
              {track.artist}
            </p>
            <div :if={@spotify[:track_url]} class="mt-1 flex flex-wrap items-center gap-x-3">
              <a
                href={@spotify.track_url}
                target="_blank"
                rel="noopener"
                class="inline-flex min-h-7 items-center text-body-sm text-primary-soft underline"
              >Abrir no Spotify</a>
              <.spotify_library_match track={track} batch={@batch} label="Abrir faixa na biblioteca" />
              <button
                :if={@error}
                type="button"
                phx-click="find_version"
                phx-value-index="0"
                class="text-body-sm text-primary-soft underline"
              >Buscar versões novamente</button>
            </div>
          </div>
          <p :if={@loading} role="status" class="mt-3 text-body-sm text-ink-muted">
            {cond do
              @search ->
                "Buscando versões no YouTube…"

              @set_offer && @set_offer.provider == :spotify ->
                "Buscando versões para as faixas que faltam…"

              true ->
                "Consultando o link…"
            end}
          </p>
          <p :if={@error} role="alert" class="mt-3 text-body-sm text-coral-soft">{@error}</p>

          <.version_list
            :if={@rows != []}
            review_id={@review_id}
            rows={@rows}
            selected={@selected}
            audition_id={@audition_id}
            spotify?={not is_nil(@spotify)}
            search={@search}
            video_matches={@video_matches}
            batch={@batch}
          />
          <a
            :if={@search}
            href={Link.search_url([@search])}
            target="_blank"
            rel="noopener"
            class="mt-2 inline-flex text-body-sm text-primary-soft underline"
          >
            Procurar “{@search}” no YouTube
          </a>
        </section>
        <.download_activity :if={is_nil(@batch) && (@downloads != [] || @rows == [])} {assigns} />
      </div>
      <.version_player :if={@audition} audition={@audition} />
      <section
        :if={is_nil(@audition)}
        class="min-w-0 desk:flex desk:min-h-0 desk:flex-col"
        aria-labelledby="imported-crates-title"
      >
        <h2 id="imported-crates-title" class="mb-3 text-[18px] font-semibold desk:shrink-0">
          Faixas importadas do YouTube
        </h2>
        <div class="mb-3 flex flex-wrap items-center justify-between gap-x-4 gap-y-2 desk:shrink-0">
          <div
            role="group"
            aria-label="Filtrar faixas importadas"
            class="flex flex-wrap items-center gap-1.5"
          >
            <button
              id="import-filter-unfiled"
              phx-click="toggle_filter"
              phx-value-key="unfiled"
              aria-pressed={to_string(@filters[:unfiled] == true)}
              class={chip_class(@filters[:unfiled] == true)}
            >
              Não classificadas
            </button>
            <button
              phx-click="toggle_filter"
              phx-value-key="unresolved"
              aria-pressed={to_string(@filters[:unresolved] == true)}
              class={chip_class(@filters[:unresolved] == true)}
            >
              Não resolvidas
            </button>
            <button
              phx-click="toggle_filter"
              phx-value-key="gold"
              aria-pressed={to_string(@filters[:gold] == true)}
              class={["inline-flex items-center gap-1.5", chip_class(@filters[:gold] == true)]}
            >
              <.icon name="hero-star-solid" class="size-3.5 shrink-0" /> Ouro
            </button>
          </div>
          <div
            role="group"
            aria-label="Ordenar faixas importadas"
            class="flex flex-wrap items-center gap-1.5"
          >
            <span class="mr-1 text-caption text-ink-faint">Ordenar:</span>
            <button
              phx-click="sort"
              phx-value-by="recent"
              title="Importações mais recentes primeiro"
              aria-pressed={to_string(@sort == :recent)}
              class={chip_class(@sort == :recent)}
            >
              Importação
            </button>
            <button
              phx-click="sort"
              phx-value-by="views"
              aria-pressed={to_string(@sort == :views)}
              class={chip_class(@sort == :views)}
            >
              Mais vistas
            </button>
            <button
              phx-click="sort"
              phx-value-by="published"
              title="Vídeos publicados mais recentemente primeiro"
              aria-pressed={to_string(@sort == :published)}
              class={chip_class(@sort == :published)}
            >
              Publicação
            </button>
          </div>
        </div>

        <div
          role="region"
          aria-label="Playlists e faixas importadas"
          tabindex="0"
          class="desk:min-h-0 desk:flex-1 desk:overflow-y-auto desk:px-1"
        >
          <div
            :if={@playlists == [] and @singles == []}
            class="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-white/8 bg-surface px-4 py-3"
          >
            <p role="status" class="text-body font-medium text-ink-secondary">
              {if @filters == %{},
                do: "Nenhuma faixa importada do YouTube.",
                else: "Nenhuma faixa com esses filtros."}
            </p>
            <button
              :if={@filters != %{}}
              type="button"
              phx-click={JS.push("clear_import_filters") |> JS.focus(to: "#import-filter-unfiled")}
              class="booth-feedback booth-press rounded-md border border-white/10 bg-input px-3 py-2 text-body-sm font-semibold text-ink-secondary hover:text-ink"
            >Limpar filtros</button>
          </div>

          <ul
            :if={@playlists != []}
            class="divide-y divide-white/6 overflow-hidden rounded-xl border border-white/8 bg-surface"
          >
            <li :for={pl <- @playlists}>
              <% expanded? = MapSet.member?(@expanded, pl.key) %>
              <% playlist_id = "imported-playlist-" <> Base.url_encode64(pl.key, padding: false) %>
              <div class="flex items-center gap-3 px-3 py-1.5">
                <button
                  type="button"
                  phx-click="toggle_playlist"
                  phx-value-key={pl.key}
                  aria-expanded={to_string(expanded?)}
                  aria-controls={playlist_id}
                  class={[
                    "booth-feedback booth-press flex min-h-9 min-w-0 flex-1 items-center gap-2 rounded-md py-1 text-left",
                    expanded? && "bg-surface-2"
                  ]}
                >
                  <.icon
                    name={
                      if expanded?,
                        do: "hero-chevron-down",
                        else: "hero-chevron-right"
                    }
                    class="size-4 shrink-0 text-ink-muted"
                  />
                  <span class="min-w-0 flex-1">
                    <span class="block break-words text-body font-semibold text-ink [overflow-wrap:anywhere]">
                      {pl.title}
                    </span>
                    <span
                      :if={@playlist_title_counts[pl.title] > 1}
                      class="block break-words text-caption text-ink-muted [overflow-wrap:anywhere]"
                    >
                      Começa com {track_title(hd(pl.tracks))}
                    </span>
                  </span>
                  <span class="shrink-0 whitespace-nowrap font-mono text-caption tabular-nums text-ink-muted">{pl.count} {if pl.count ==
                                                                                                                               1,
                                                                                                                             do:
                                                                                                                               "faixa",
                                                                                                                             else:
                                                                                                                               "faixas"}</span>
                </button>
                <.link
                  :if={set_id = @linked_sets[pl.url]}
                  navigate={~p"/set/#{set_id}"}
                  class="inline-flex min-h-9 shrink-0 items-center text-body-sm font-semibold text-primary-soft underline"
                >Abrir set</.link>
                <button
                  :if={!@linked_sets[pl.url]}
                  phx-click="create_set"
                  phx-value-key={pl.key}
                  class="booth-feedback booth-press shrink-0 rounded-md border border-primary/40 bg-primary/15 px-3 py-1.5 text-body-sm font-semibold text-primary hover:bg-primary/25"
                  aria-label={playlist_set_label(pl, @playlist_title_counts)}
                  title="Criar um set com estas faixas, na ordem, com transições sugeridas"
                >
                  Criar set
                </button>
              </div>
              <ul
                id={playlist_id}
                hidden={!expanded?}
                class="divide-y divide-white/6 border-t border-white/6"
              >
                <.track_row
                  :for={track <- if(expanded?, do: pl.tracks, else: [])}
                  track={track}
                  batch={@batch}
                />
              </ul>
            </li>
          </ul>

          <div :if={@singles != []}>
            <h2 class="mb-1.5 mt-4 text-caption font-semibold uppercase tracking-[0.14em] text-ink-faint">
              Avulsas
            </h2>
            <ul class="divide-y divide-white/6 overflow-hidden rounded-xl border border-white/8 bg-surface">
              <.track_row :for={track <- @singles} track={track} batch={@batch} />
            </ul>
          </div>
        </div>
      </section>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".FocusOnRequest">
      // The link field survives patches as the same element, so phx-mounted cannot refocus it.
      export default {
        mounted() {
          this.request = this.el.dataset.focusRequest
        },
        updated() {
          if (this.el.dataset.focusRequest !== this.request) {
            this.request = this.el.dataset.focusRequest
            this.el.focus()
          }
        }
      }
    </script>
    """
  end

  attr :track, :map, required: true
  attr :batch, :string, default: nil

  defp track_row(assigns) do
    {gold?, reason} = Library.gold(assigns.track)
    source_title = (assigns.track.raw_tags || %{})["youtube_title"]

    assigns =
      assign(assigns,
        gold?: gold?,
        gold_reason: reason,
        source_title: source_title,
        credit: recording_credit(assigns.track, source_title)
      )

    ~H"""
    <li class="grid grid-cols-[auto_minmax(0,1fr)_auto] items-center gap-3 px-3 py-2 hover:bg-surface-2">
      <.cover_play
        src={cover_src(@track)}
        artist={@track.tag_artist}
        size={40}
        play_src={~p"/audio/#{@track.id}"}
        track_id={@track.id}
        preview={true}
      />
      <div class="min-w-0">
        <.link
          navigate={TrackNavigation.from_imports(@track.id, :online, @batch)}
          class="min-w-0 break-words text-body font-medium text-ink hover:text-primary hover:underline [overflow-wrap:anywhere]"
        >
          {track_title(@track)}
        </.link>
        <p
          :if={@credit != ""}
          class="break-words text-body-sm text-ink-secondary [overflow-wrap:anywhere]"
        >
          {@credit}
        </p>
        <p class="mt-0.5 flex flex-wrap items-center gap-x-2 gap-y-1 text-caption text-ink-muted">
          <span :if={@track.youtube_views} class="font-mono tabular-nums">{format_views(
            @track.youtube_views
          )} {if @track.youtube_views == 1, do: "visualização", else: "visualizações"}</span>
          <span :if={@track.youtube_published_at}>{format_age(@track.youtube_published_at)}</span>
          <span :if={@track.genre_folder} class="text-green">classificada</span>
          <span :if={@track.soundcharts_song_id} class="text-primary-soft">resolvida</span>
          <a
            :if={(@track.raw_tags || %{})["youtube_url"]}
            href={(@track.raw_tags || %{})["youtube_url"]}
            target="_blank"
            rel="noopener"
            title={@source_title}
            aria-label={"Abrir o vídeo de #{track_title(@track)} no YouTube"}
            class="text-ink-muted hover:text-ink"
          >
            <.icon name="hero-arrow-top-right-on-square" class="size-3" /> vídeo
          </a>
        </p>
      </div>
      <div class="flex shrink-0 flex-col items-end gap-1 sm:flex-row sm:items-center">
        <button
          type="button"
          phx-click="toggle_gold"
          phx-value-id={@track.id}
          phx-disable-with="Ouro…"
          aria-label={"Selo Ouro em #{track_title(@track)}"}
          aria-pressed={to_string(@gold?)}
          title={gold_toggle_title(@track, @gold_reason)}
          class={[
            "booth-feedback booth-press inline-flex min-h-9 shrink-0 items-center gap-1 rounded-md border px-2 py-1 text-caption font-semibold phx-click-loading:opacity-50 sm:min-h-7 disabled:opacity-50",
            @gold_reason == :raro_candidato && "border-amber/30 bg-amber/10 text-amber",
            @gold? && @gold_reason != :raro_candidato && "border-gold/30 bg-gold/10 text-gold",
            not @gold? && "border-white/8 bg-input text-ink-muted hover:text-gold"
          ]}
        >
          <.icon name={if @gold?, do: "hero-star-solid", else: "hero-star"} class="size-3.5" />
          {if @gold_reason == :raro_candidato, do: "Ouro?", else: "Ouro"}
        </button>
        <button
          id={"prepare-delete-#{@track.id}"}
          type="button"
          phx-click="prepare_delete"
          phx-value-id={@track.id}
          phx-value-version={Library.deletion_version(@track)}
          phx-disable-with="Conferindo…"
          aria-haspopup="dialog"
          class="rounded-md px-2 py-1 text-[12px] text-ink-muted hover:text-coral"
          aria-label={"Apagar de vez #{track_title(@track)}"}
          title="Apagar de vez"
        >
          Apagar
        </button>
      </div>
    </li>
    """
  end

  defp track_title(track), do: track.tag_title || track.filename

  defp recording_credit(track, source_title) do
    artist = track.tag_artist
    title = track_title(track)
    repeats = [nil, "", artist, title, "#{artist} - #{title}", "#{title} - #{artist}"]
    original = if source_title not in repeats, do: source_title

    # A video title that already carries the artist says it once.
    named? =
      original && artist &&
        String.contains?(String.downcase(original), String.downcase(artist))

    [if(!named?, do: artist), original] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ")
  end

  defp gold_toggle_title(track, reason) do
    state =
      case reason do
        :manual -> "Marcado por você"
        :popular -> "Clássico (#{format_views(track.youtube_views)} visualizações)"
        :raro_confirmado -> "Não está no Soundcharts"
        :raro_candidato -> "Candidato a Ouro"
        nil -> "Sem Selo Ouro"
      end

    action =
      cond do
        not is_nil(track.gold_manual) -> "Voltar ao selo automático"
        reason != nil -> "Remover Selo Ouro"
        true -> "Marcar como Ouro"
      end

    "#{state} · #{action}"
  end

  defp playlist_set_label(playlist, title_counts) do
    label = "Criar set com #{playlist.title}"

    if title_counts[playlist.title] > 1,
      do: "#{label}, começando com #{track_title(hd(playlist.tracks))}",
      else: label
  end

  defp chip_class(active?) do
    [
      "booth-feedback booth-press rounded-sm border px-2.5 py-1.5 text-body-sm font-semibold",
      active? && "border-primary/60 bg-primary/20 text-ink",
      !active? && "border-white/8 bg-input text-ink-muted hover:border-white/20"
    ]
  end
end
