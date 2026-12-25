defmodule Beatgrid.Workers.MixDownloadWorker do
  @moduledoc """
  Downloads a recorded set into the library's audio cache. The first download
  starts track analysis. Restoring deleted audio preserves the existing analysis.
  Rate limits back off and retry; permanent refusals cancel and mark the mix failed.
  """
  use Oban.Worker,
    queue: :mixes,
    max_attempts: 10,
    unique: [period: :infinity, keys: [:mix_id], states: :incomplete]

  alias Beatgrid.{Mixes, Workspace}

  @spec enqueue(Beatgrid.Mixes.Mix.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(%Beatgrid.Mixes.Mix{id: id}, opts \\ []) do
    args = if opts[:restore_only], do: %{mix_id: id, restore_only: true}, else: %{mix_id: id}
    args |> new() |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"mix_id" => mix_id} = args} = job) do
    case Mixes.get_mix(mix_id) do
      nil -> {:cancel, :mix_not_found}
      mix -> download(mix, job, args["restore_only"] == true)
    end
  end

  defp download(mix, job, restore?) do
    dest = Mixes.audio_cache_dir(job.id)

    with {:ok, meta} <- fetch(mix.source_url, dest),
         {:ok, saved} <- on_fetched(mix, meta, restore?) do
      Mixes.broadcast(%{mix_id: saved.id, status: saved.status})

      # Failure to schedule a disposable trace must never repeat a download.
      case Mixes.request_wave(saved, :download) do
        :ok -> :ok
        {:error, _} -> Mixes.broadcast_completion(%{mix_id: saved.id, stage: "wave_failed"})
      end
    else
      {:error, reason} ->
        if is_integer(job.id), do: File.rmdir(dest)
        handle_error(mix, reason, job)
    end
  end

  # An interrupted conversion leaves a truncated mp3 that the next run of yt-dlp
  # accepts as finished, so each attempt starts empty and only a whole file moves out.
  defp fetch(url, dest) do
    Workspace.within(Workspace.path(dest), fn dir ->
      with {:ok, %{audio_path: path} = meta} when is_binary(path) <- Mixes.fetch_source(url, dir),
           finished = Path.join(dest, Path.basename(path)),
           :ok <- File.rename(path, finished),
           do: {:ok, %{meta | audio_path: finished}}
    end)
  end

  defp on_fetched(mix, meta, true),
    do:
      Mixes.update_mix(mix, %{
        audio_path: meta[:audio_path],
        audio_deleted_at: nil,
        status: :ready
      })

  defp on_fetched(mix, meta, false), do: Mixes.analyze_download(mix, meta)

  # Branches on the code the yt-dlp adapter classifies (Beatgrid.YtDlpError):
  # permanent refusals mark the mix failed and cancel; anything else retries
  # (rate limits with the long backoff) and marks the mix failed when the last
  # attempt is spent, so it never stays in :downloading.
  defp handle_error(mix, %Beatgrid.Error{code: code} = reason, _job)
       when code in [:video_unavailable, :verification_required, :invalid_link] do
    with :ok <- Mixes.mark_failed(mix, reason), do: {:cancel, reason}
  end

  defp handle_error(mix, reason, %Oban.Job{attempt: attempt, max_attempts: max})
       when attempt >= max do
    with :ok <- Mixes.mark_failed(mix, reason), do: {:error, reason}
  end

  defp handle_error(_mix, reason, _job), do: {:error, reason}

  @impl Oban.Worker
  defdelegate backoff(job), to: Beatgrid.Workers.DownloadBackoff
end
