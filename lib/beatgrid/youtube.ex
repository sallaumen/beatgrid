defmodule Beatgrid.YouTube do
  @moduledoc """
  YouTube ingestion. `ExpandWorker` lists a submitted URL's videos and fans out
  one `DownloadWorker` per video; each worker downloads a single video into
  `_Inbox` and creates a `Track` with a best-effort artist/title — **offline**,
  spending no metadata-API quota. Enrichment (resolving against Soundcharts,
  proposing renames/classifications) is a separate, explicit step.

  Downloads run as background `DownloadWorker` jobs; the screen follows progress via
  the `"youtube"` PubSub topic.
  """
  require Logger

  alias Beatgrid.{Events, Library, Repo, Review, Soundcharts, Workspace}
  alias Beatgrid.Imports.PlaylistMatches
  alias Beatgrid.Library.{FileInfo, NameSync, Preparation, Track, Tracks}
  alias Beatgrid.Library.MetadataAI
  alias Beatgrid.Organization.ClassificationAI

  alias Beatgrid.Workers.{
    AnalyzeWorker,
    DownloadWorker,
    ExpandWorker
  }

  alias Beatgrid.YouTube.{ArrivalQuery, Link, TitleParser}

  @adapter Application.compile_env(
             :beatgrid,
             [Beatgrid.YouTube.Downloader, :adapter],
             Beatgrid.YouTube.YtDlp
           )

  @topic "youtube"
  @arrivals_topic "youtube:arrivals"
  @enrich_topic "enrich"

  @doc "Subscribe to download-progress ticks."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @topic)

  @doc "Broadcast a `{:youtube_tick}` when a download is queued or finishes."
  @spec broadcast_tick() :: :ok
  def broadcast_tick, do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @topic, {:youtube_tick})

  @doc "Subscribe to individual download outcomes without changing progress tick subscribers."
  @spec subscribe_arrivals() :: :ok | {:error, term()}
  def subscribe_arrivals, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @arrivals_topic)

  @spec pending_downloads() :: [
          %{
            id: pos_integer(),
            title: String.t(),
            alone?: boolean(),
            started_at: DateTime.t() | nil
          }
        ]
  def pending_downloads do
    for job <- ArrivalQuery.pending() do
      %{
        id: job.id,
        title: download_title(job.title),
        alone?: job.priority == 0,
        started_at: if(job.state == "executing", do: job.attempted_at)
      }
    end
  end

  @doc "Retained results since the last connection, with the open card and what waits behind it, oldest first."
  @spec recent_arrivals(DateTime.t(), non_neg_integer()) :: [Events.download_result()]
  def recent_arrivals(since, receipt_job \\ 0) do
    for job <- ArrivalQuery.recent(since, receipt_job),
        do: message(job.id, job.priority, job.result)
  end

  @spec track_arrived(Oban.Job.t(), Ecto.UUID.t(), boolean()) :: :ok
  def track_arrived(job, track_id, reused?) do
    announce(job, %{"track_id" => track_id, "reused" => reused?})
  end

  @spec download_failed(Oban.Job.t(), Events.download_failure()) :: :ok
  def download_failed(job, code) do
    announce(job, %{"title" => download_title(job.args["title"]), "code" => Atom.to_string(code)})
  end

  defp download_title(title) when is_binary(title) and title != "", do: title
  defp download_title(_), do: "Faixa do YouTube"

  # A manually performed job may have no stored row. A stale execution, on the
  # other hand, cannot speak for a cancelled job or a later attempt.
  defp announce(%{id: nil}, _result), do: :ok

  defp announce(job, result) do
    case Repo.update_all(ArrivalQuery.record(job, result), []) do
      {1, [priority]} -> broadcast_result(job.id, priority, result)
      {0, _} when job.state == "available" -> broadcast_result(job.id, job.priority, result)
      {0, _} -> :ok
    end
  end

  defp broadcast_result(id, priority, result) do
    Phoenix.PubSub.broadcast(Beatgrid.PubSub, @arrivals_topic, message(id, priority, result))
  end

  defp message(id, priority, %{"track_id" => track_id, "reused" => reused?}) do
    {:track_arrived, %{job_id: id, track_id: track_id, alone?: priority == 0, reused?: reused?}}
  end

  defp message(id, priority, %{"title" => title, "code" => code}) do
    {:download_failed,
     %{job_id: id, title: title, alone?: priority == 0, code: failure_code(code)}}
  end

  defp failure_code("video_unavailable"), do: :video_unavailable
  defp failure_code("verification_required"), do: :verification_required
  defp failure_code("invalid_link"), do: :invalid_link
  defp failure_code(_), do: :exhausted

  @doc "Subscribe to enrich-progress events (`{:enrich_progress, payload}`)."
  @spec subscribe_enrich() :: :ok | {:error, term()}
  def subscribe_enrich, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @enrich_topic)

  @doc "Broadcast an enrich-progress event (contract: `Beatgrid.Events`)."
  @spec broadcast_enrich(Beatgrid.Events.enrich_progress()) :: :ok
  def broadcast_enrich(payload),
    do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @enrich_topic, {:enrich_progress, payload})

  @doc "Count of tracks downloaded but not yet enriched (present, unresolved, unfiled, never attempted with Soundcharts)."
  @spec pending_count() :: non_neg_integer()
  def pending_count,
    do: Tracks.count(status: :present, resolved: false, genre_folder: nil, sc_attempted: false)

  @doc "Enqueues one `ExpandWorker` per non-blank URL (lines or a list), which fans each out to one `DownloadWorker` per video. Returns `{:ok, count}`."
  @spec enqueue(String.t() | [String.t()]) :: {:ok, non_neg_integer()}
  def enqueue(urls) when is_binary(urls), do: urls |> String.split("\n") |> enqueue()

  def enqueue(urls) when is_list(urls) do
    urls = urls |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    Enum.each(urls, fn url -> {:ok, _job} = ExpandWorker.enqueue(url) end)
    {:ok, length(urls)}
  end

  @doc """
  Lists a submitted URL's videos and enqueues one `DownloadWorker` per video,
  tagging each with the source playlist URL (when the URL expands to many).
  Returns `{:ok, video_count}` or the downloader's `{:error, reason}`.
  """
  @spec expand_and_enqueue(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def expand_and_enqueue(url) do
    with {:ok, entries} <- @adapter.list_entries(url) do
      enqueue_entries(url, entries)
    end
  end

  defp enqueue_entries(_url, []), do: {:error, :no_entries}

  defp enqueue_entries(url, entries) do
    # A URL that expands to many videos is a playlist; carry its title and each
    # video's 1-based position so the set builder can honor the playlist order.
    playlist_url = if length(entries) > 1, do: url
    playlist_title = playlist_url && Enum.find_value(entries, & &1[:playlist_title])

    entries
    |> Enum.with_index(1)
    |> Enum.each(fn {e, index} ->
      {:ok, _job} =
        DownloadWorker.enqueue(e.url,
          video_id: e.id,
          title: e.title,
          playlist_url: playlist_url,
          playlist_index: playlist_url && index,
          playlist_title: playlist_title
        )
    end)

    broadcast_tick()
    {:ok, length(entries)}
  end

  @typedoc "Playlist provenance for an imported video (nil for a single video)."
  @type playlist :: %{
          url: String.t(),
          index: pos_integer() | nil,
          title: String.t() | nil
        }

  @doc """
  Downloads one video URL and ingests each resulting file into `_Inbox`. `playlist`
  carries the source playlist's url/index/title when the video came from one (nil
  for a single video). Returns `{:ok, ingested_count}` or `{:error, reason}`.
  """
  @spec download_and_ingest(String.t(), playlist() | nil) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def download_and_ingest(url, playlist \\ nil) do
    with {:ok, _track} <- download_track(url, playlist), do: {:ok, 1}
  end

  @doc "Downloads and ingests a single recording, returning the library track for its consumers."
  @spec download_track(String.t(), playlist() | nil) :: {:ok, Track.t()} | {:error, term()}
  def download_track(url, playlist) do
    with {:ok, track, _reused?} <- download_recording(url, playlist), do: {:ok, track}
  end

  @doc "Download a recording, also telling the worker when existing playable bytes were kept."
  @spec download_recording(String.t(), playlist() | nil) ::
          {:ok, Track.t(), boolean()} | {:error, term()}
  def download_recording(url, playlist) do
    inbox = Path.join(Library.library_root(), "_Inbox")

    # An interrupted conversion leaves a playable, truncated mp3 under the final
    # name, so nothing from one attempt may reach the library or the next attempt.
    Workspace.within(Workspace.path(inbox), fn dir ->
      with {:ok, item} <- fetch_audio(url, dir), do: ingest(item, playlist)
    end)
  end

  defp fetch_audio(url, dir) do
    with {:ok, [%{path: path} = item]} <- @adapter.download(url, dir),
         {:ok, %{type: :regular, size: size}} when size > 0 <- File.stat(path) do
      {:ok, item}
    else
      {:ok, _nothing_playable} -> missing_audio()
      error -> error
    end
  end

  defp missing_audio do
    {:error, Beatgrid.Error.new(:missing_audio, "O download não gerou um arquivo de áudio.")}
  end

  @doc """
  Resolves ONE track against Soundcharts (spends quota), reproposes a rename if
  matched, and re-evaluates its pending rename suggestions. Returns
  `:resolved | :no_match | :budget_exhausted`. This is the quota-spending,
  per-track step shared by the on-demand and batch enrich flows (it does NOT
  reclassify — callers batch that to keep AI calls together).
  """
  # Note: the AI re-evaluation of the resulting rename suggestion is NOT done here —
  # it's batched by the caller (the worker does `Review.reevaluate_tracks/1` once at
  # the end; `enrich_track/1` does it for its single track). Per-track AI calls in
  # the loop made large batches crawl.
  @spec resolve_track_enrich(Track.t()) :: :resolved | :no_match | :budget_exhausted
  def resolve_track_enrich(%Track{} = track) do
    case Soundcharts.resolve_track(track) do
      {:error, :budget_exhausted} -> :budget_exhausted
      result -> apply_resolve_outcome(track, result)
    end
  end

  # Applies one resolve outcome: reload the (possibly re-linked) track once,
  # propose a rename on a match, update the Gold axis, and stamp a definitive
  # no-match so the batch flow never re-spends quota on it.
  defp apply_resolve_outcome(track, result) do
    # Surface real failures (HTTP/timeout) instead of silently calling them
    # "no match" — :no_match is a legitimate outcome, other errors are not.
    case result do
      {:error, :no_credentials} ->
        Logger.error(
          "enrich: Soundcharts SEM CREDENCIAIS — carregue o .env " <>
            "(SOUNDCHARTS_APP_ID/SOUNDCHARTS_API_KEY) e reinicie o servidor",
          track_id: track.id
        )

      {:error, reason} when reason != :no_match ->
        Logger.warning("enrich: Soundcharts falhou na faixa #{track.id}: #{inspect(reason)}",
          track_id: track.id
        )

      _ ->
        :ok
    end

    refreshed = Tracks.get_with_song(track.id)
    repropose_if_matched(refreshed)
    Tracks.apply_gold_resolve_result(refreshed, result)

    if match?({:error, :no_match}, result) do
      Tracks.update(refreshed, %{
        sc_attempted_at: DateTime.truncate(DateTime.utc_now(), :second)
      })
    end

    if match?({:ok, _}, result), do: :resolved, else: :no_match
  end

  @doc """
  Enriches ONE track on demand: resolves it against Soundcharts (spends quota),
  re-proposes a rename if it matched, then runs the offline fallback (`enrich_fallback/1`:
  local audio analysis when BPM is missing + AI genre classification, auto-filing the
  high-confidence ones). Same fallback the batch/rare flows use. Returns
  `{:ok, %{resolved: boolean}}` on success or `{:error, :budget_exhausted}` when the
  quota floor is reached.
  """
  @spec enrich_track(binary()) ::
          {:ok, %{resolved: boolean()}} | {:error, :budget_exhausted}
  def enrich_track(id) do
    case id |> Tracks.get() |> resolve_track_enrich() do
      :budget_exhausted ->
        {:error, :budget_exhausted}

      outcome ->
        Review.reevaluate_track(id)
        enrich_fallback([id])
        {:ok, %{resolved: outcome == :resolved}}
    end
  end

  @doc "Ids of pending (downloaded-but-unfiled) tracks: present, unresolved, unfiled, never attempted with Soundcharts."
  @spec pending_ids() :: [binary()]
  def pending_ids do
    [status: :present, resolved: false, genre_folder: nil, sc_attempted: false]
    |> Tracks.list_by()
    |> Enum.map(& &1.id)
  end

  @doc "Downloads that gave up for good (discarded/cancelled jobs) — surfaced on the Painel."
  @spec failed_download_count() :: non_neg_integer()
  def failed_download_count, do: Beatgrid.Jobs.failed_count(DownloadWorker)

  @doc "Faixas que o Soundcharts já tentou e não achou, ainda não arquivadas (raras/Ouro)."
  @spec rare_unfiled_count() :: non_neg_integer()
  def rare_unfiled_count,
    do: Tracks.count(status: :present, resolved: false, genre_folder: nil, sc_attempted: true)

  @spec rare_unfiled_ids() :: [binary()]
  def rare_unfiled_ids do
    [status: :present, resolved: false, genre_folder: nil, sc_attempted: true]
    |> Tracks.list_by()
    |> Enum.map(& &1.id)
  end

  @doc """
  Re-derives tag artist/title from the stored raw YouTube title for present
  tracks whose title still carries channel branding (a " | " tail) — a backfill
  for imports made before the parser stripped it. The raw title stays in
  `raw_tags`, so this is idempotent and re-runnable. Returns the cleaned count.
  """
  @spec reparse_polluted_titles() :: {:ok, non_neg_integer()}
  def reparse_polluted_titles do
    cleaned =
      [status: :present]
      |> Tracks.list_by()
      |> Enum.filter(&polluted_title?/1)
      |> Enum.count(&reparse_title/1)

    {:ok, cleaned}
  end

  defp polluted_title?(%{tag_title: title, raw_tags: raw}) do
    is_binary(title) and String.contains?(title, " | ") and
      is_binary((raw || %{})["youtube_title"])
  end

  defp reparse_title(track) do
    parsed = TitleParser.parse(track.raw_tags["youtube_title"])

    attrs = %{
      tag_title: parsed.title,
      tag_artist: parsed.artist || track.tag_artist
    }

    parsed.title != track.tag_title and match?({:ok, _}, Tracks.update(track, attrs))
  end

  @doc """
  Fallback de enriquecimento (sem Soundcharts): enfileira análise local pras faixas
  sem `bpm_detected` (BPM/tom reais) e roda a classificação de gênero por IA, que
  auto-arquiva as de alta confiança que ainda não têm pasta; quem já tem uma só recebe
  proposta na Revisão. Idempotente (AnalyzeWorker é unique por faixa; reclassify pula
  quem já tem proposta pendente) — seguro re-rodar.
  `on_progress` recebe `(done, total)` por lote de IA. Retorna as contagens da
  classificação pra UI resumir o que aconteceu.
  """
  @spec enrich_fallback([binary()], (non_neg_integer(), non_neg_integer() -> any())) ::
          {:ok,
           %{
             classified: non_neg_integer(),
             suggested: non_neg_integer(),
             auto_filed: non_neg_integer(),
             agreed: non_neg_integer(),
             errors: non_neg_integer()
           }}
  def enrich_fallback(ids, on_progress \\ fn _done, _total -> :ok end) do
    tracks = Tracks.list_by(ids: ids)

    Enum.each(tracks, fn t ->
      if is_nil(t.bpm_detected), do: AnalyzeWorker.enqueue(t.id)
    end)

    counts =
      if tracks == [] do
        %{classified: 0, suggested: 0, auto_filed: 0, agreed: 0, errors: 0}
      else
        ClassificationAI.reclassify(tracks: tracks, on_progress: on_progress)
      end

    {:ok, counts}
  end

  @doc """
  Ask the AI to extract artist/title for tracks the heuristic couldn't split (batched,
  no quota). `on_progress.(done, total)` fires per batch so the caller can show that
  the (otherwise silent) refine phase is moving.
  """
  @spec refine_titles([binary()], (non_neg_integer(), non_neg_integer() -> any())) :: :ok
  def refine_titles(ids, on_progress \\ fn _done, _total -> :ok end) do
    ambiguous = [ids: ids] |> Tracks.list_by() |> Enum.filter(&ambiguous?/1)
    Logger.info("YouTube.refine_titles: #{length(ambiguous)} ambíguos de #{length(ids)} faixas")

    with [_ | _] <- ambiguous,
         {:ok, parsed} <-
           MetadataAI.parse_titles(Enum.map(ambiguous, &raw_title/1), on_progress) do
      refined = apply_refined_titles(ambiguous, parsed)
      Logger.info("YouTube.refine_titles: #{refined} título(s) refinado(s) pela IA")
    end

    :ok
  end

  # Skip placeholders (a failed AI batch yields nil fields) so we never wipe a
  # title with nothing. Returns how many titles were actually rewritten.
  defp apply_refined_titles(tracks, parsed) do
    tracks
    |> Enum.zip(parsed)
    |> Enum.count(fn {t, p} ->
      p.artist && match?({:ok, _}, Tracks.fill_credits(t.id, p))
    end)
  end

  defp ambiguous?(track), do: is_nil(track.tag_artist) and is_binary(raw_title(track))
  defp raw_title(track), do: (track.raw_tags || %{})["youtube_title"] || track.tag_title

  defp repropose_if_matched(%Track{} = track) do
    if track.soundcharts_song_id, do: NameSync.repropose(track)
  end

  defp ingest(item, playlist) do
    rel = Path.join("_Inbox", Path.basename(item.path))
    # A playable file already at this path may carry applied gain: keep its bytes.
    fresh? = not PlaylistMatches.audio_present?(Tracks.get_by_path(rel))
    file = FileInfo.read(if(fresh?, do: item.path, else: abs_path(rel)))

    attrs = ingest_attrs(file, TitleParser.parse(item.title), item, rel)
    attrs = if fresh?, do: Map.merge(attrs, Track.unmeasured()), else: attrs

    source = if fresh?, do: item.path

    with {:ok, track} <-
           Library.transact_publication(fn -> publish(attrs, item, playlist, source, rel) end),
         {:ok, track} <- Tracks.maybe_mark_gold_candidate(track),
         do: {:ok, track, not fresh?}
  end

  # The file can play immediately; preparation continues even during a set.
  defp publish(attrs, item, playlist, source, rel) do
    with {:ok, track} <- save_track(attrs, item, playlist),
         :ok <- Preparation.start(track),
         :ok <- if(source, do: Library.replace_file(source, rel), else: :ok),
         do: {:ok, track}
  end

  defp save_track(attrs, item, playlist) do
    Tracks.upsert_by_path(attrs, fn attrs, previous ->
      attrs
      |> preserve_recording(previous, item.url)
      |> put_source(item, playlist)
    end)
  end

  defp abs_path(rel), do: Path.join(Library.library_root(), rel)

  defp ingest_attrs(file, parsed, item, rel) do
    Map.merge(file, %{
      rel_path: rel,
      source_playlist: "youtube",
      status: :present,
      last_scanned_at: DateTime.truncate(DateTime.utc_now(), :second),
      tag_artist: parsed.artist || Map.get(item, :artist),
      tag_title: parsed.title,
      youtube_views: Map.get(item, :views),
      youtube_published_at: parse_upload_date(Map.get(item, :upload_date))
    })
  end

  defp preserve_recording(attrs, nil, _url), do: attrs

  defp preserve_recording(attrs, previous, url) do
    if same_recording?(previous, url, attrs.content_sha256) do
      attrs
      |> Track.preserve_catalogue_fields(previous)
      |> Map.put(:youtube_views, attrs.youtube_views || previous.youtube_views)
      |> Map.put(
        :youtube_published_at,
        attrs.youtube_published_at || previous.youtube_published_at
      )
    else
      attrs
    end
  end

  defp same_recording?(previous, url, sha256) do
    case {(previous.raw_tags || %{})["youtube_url"], Link.parse(url)} do
      {^url, _} -> true
      {old_url, {:video, _} = video} when is_binary(old_url) -> Link.parse(old_url) == video
      {nil, _} -> is_binary(sha256) and sha256 == previous.content_sha256
      _ -> false
    end
  end

  defp put_source(attrs, item, playlist) do
    tags =
      (attrs[:raw_tags] || %{})
      |> Map.merge(%{"youtube_title" => item.title, "youtube_url" => item.url})
      |> put_playlist(playlist)

    Map.merge(attrs, %{raw_tags: tags, source_playlist: "youtube"})
  end

  # Stamps the playlist provenance into the raw_tags map. A single video (nil)
  # adds nothing; index/title are added only when captured (older imports have
  # neither), so `Map.has_key?` stays a reliable "is it part of a playlist" test.
  defp put_playlist(yt, nil), do: yt

  defp put_playlist(yt, %{url: url} = playlist) do
    yt =
      if yt["youtube_playlist_url"] == url,
        do: yt,
        else: Map.drop(yt, ["youtube_playlist_index", "youtube_playlist_title"])

    yt
    |> Map.put("youtube_playlist_url", url)
    |> maybe_put("youtube_playlist_index", playlist[:index])
    |> maybe_put("youtube_playlist_title", playlist[:title])
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp parse_upload_date(<<y::binary-4, m::binary-2, d::binary-2>>) do
    case Date.from_iso8601("#{y}-#{m}-#{d}") do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp parse_upload_date(_), do: nil
end
