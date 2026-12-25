defmodule Beatgrid.Workers.DownloadWorker do
  @moduledoc """
  Downloads one YouTube video into `_Inbox` and ingests the track (with source
  provenance), broadcasting a progress tick. Deduped per video URL while a job for
  it is in flight.

  Retry policy is YouTube-aware, branching on the `Beatgrid.Error` code the
  yt-dlp adapter classifies (`Beatgrid.YtDlpError`): `:rate_limited` retries
  at least every five minutes without spending attempts — even when yt-dlp *also*
  reported "video unavailable" (the unavailability is the rate limit talking) —
  while `:video_unavailable` is permanent, so the job is cancelled rather than
  burning all its attempts. The limit covers the whole connection, so a refused
  batch song keeps the rest of the batch from asking too.
  """
  use Oban.Worker,
    queue: :youtube,
    max_attempts: 10,
    unique: [period: :infinity, keys: [:url], states: :incomplete]

  alias Beatgrid.Imports.{PlaylistMatches, PlaylistSets}
  alias Beatgrid.{Jobs, Repo, YouTube}
  alias Beatgrid.Library.Tracks
  alias Beatgrid.YouTube.{DownloadRecommendations, Link}

  # Ten attempts of its own plus the ones a rate limit gives back: about three hours of waits.
  @attempts_with_limits 40

  @spec enqueue(String.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(url, opts \\ []) do
    with {:ok, [job]} <- enqueue_many([{url, opts}]), do: {:ok, job}
  end

  @doc "Enqueue a selection in its original order, sharing jobs with concurrent confirmations."
  @spec enqueue_many([{String.t(), keyword()}]) :: {:ok, [Oban.Job.t()]} | {:error, term()}
  def enqueue_many(requests) do
    Repo.transact(fn ->
      Jobs.lock_download_urls(Enum.map(requests, &elem(&1, 0)))

      with {:ok, jobs} <- Enum.reduce_while(requests, {:ok, []}, &enqueue_request/2) do
        {:ok, Enum.reverse(jobs)}
      end
    end)
  end

  defp enqueue_request({url, opts}, {:ok, jobs}) do
    case insert(url, opts) do
      {:ok, job} -> {:cont, {:ok, [job | jobs]}}
      error -> {:halt, error}
    end
  end

  defp insert(url, opts) do
    args = %{
      url: url,
      video_id: opts[:video_id],
      recommendation_id: opts[:recommendation_id],
      title: opts[:title],
      playlist_url: opts[:playlist_url],
      playlist_index: opts[:playlist_index],
      playlist_title: opts[:playlist_title]
    }

    batch = opts[:batch_id]
    bulk? = Keyword.get(opts, :bulk, not is_nil(opts[:playlist_url]))
    options = [tags: List.wrap(batch)] ++ dispatch_options(bulk?)

    with {:ok, job} <- Oban.insert(new(args, options)),
         {:ok, job} <- Jobs.follow_download(job, batch) do
      # Asking for one song again ends its retry delay; a queued or running job is left alone.
      if job.conflict? and not bulk?, do: Jobs.retry(job.id)
      DownloadRecommendations.follow(job, opts[:recommendation_id])
    end
  end

  # An individually requested track can move ahead of an earlier playlist,
  # including when the download is already queued as part of that playlist.
  defp dispatch_options(true), do: [priority: 1]
  defp dispatch_options(false), do: [priority: 0, replace: [:priority]]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"url" => url} = args} = job) do
    # Old jobs may contain an expiring media URL. Their video ID is durable.
    url =
      case Link.video(args["video_id"]) do
        {:video, _} = video -> Link.url(video)
        :invalid -> url
      end

    with {:ok, track, reused?} <- acquire_track(url, args),
         :ok <- PlaylistSets.complete(url, track),
         {:ok, _} <- DownloadRecommendations.complete(job) do
      :ok = YouTube.track_arrived(job, track.id, reused?)
      YouTube.broadcast_tick()
    else
      {:error, reason} -> failed(job, reason)
    end
  end

  defp failed(job, %Beatgrid.Error{code: code} = error)
       when code in [:video_unavailable, :verification_required, :invalid_link] do
    YouTube.download_failed(job, code)
    {:cancel, error}
  end

  defp failed(job, reason) do
    limit =
      case reason do
        %Beatgrid.Error{code: :rate_limited} -> wait_out_limit(job)
        _ -> job.max_attempts
      end

    if job.attempt >= limit, do: YouTube.download_failed(job, :exhausted)
    {:error, reason}
  end

  defp wait_out_limit(job) do
    max_attempts = min(job.max_attempts + 1, @attempts_with_limits)
    update = Oban.update_job(job, %{max_attempts: max_attempts})
    if job.priority == 1, do: Jobs.hold_batch_downloads(300)

    case update do
      {:ok, updated} -> updated.max_attempts
      {:error, _} -> job.max_attempts
    end
  end

  defp acquire_track(url, args) do
    with {:video, video} <- Link.parse(url),
         id when is_binary(id) <- PlaylistMatches.by_video([video])[video],
         %{} = track <- Tracks.get(id) do
      {:ok, track, true}
    else
      _ -> YouTube.download_recording(url, playlist(args))
    end
  end

  # Rebuilds the playlist provenance from the job args (nil for a single video).
  defp playlist(%{"playlist_url" => url} = args) when is_binary(url) do
    %{url: url, index: args["playlist_index"], title: args["playlist_title"]}
  end

  defp playlist(_args), do: nil

  @impl Oban.Worker
  defdelegate backoff(job), to: Beatgrid.Workers.DownloadBackoff
end
