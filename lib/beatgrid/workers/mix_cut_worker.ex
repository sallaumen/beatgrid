defmodule Beatgrid.Workers.MixCutWorker do
  @moduledoc """
  Cuts a validated recorte out of a mix's audio in the background. Unique per
  mix+range so a double submit can't produce twin files; a mix whose audio
  vanished cancels instead of retrying forever.
  """
  use Oban.Worker,
    queue: :mixes,
    max_attempts: 2,
    unique: [period: 300, keys: [:mix_id, :start_ms, :end_ms]]

  alias Beatgrid.Mixes

  @spec enqueue(Uniq.UUID.t(), map()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(mix_id, cut) do
    %{
      mix_id: mix_id,
      start_ms: cut.start_ms,
      end_ms: cut.end_ms,
      artist: cut.artist,
      title: cut.title,
      folder_key: cut.folder_key,
      segment_id: cut.segment_id
    }
    |> new()
    |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{meta: %{"cut_published" => true}}), do: :ok

  def perform(%Oban.Job{args: %{"mix_id" => mix_id} = args} = job) do
    case Mixes.get_with_dj_parts(mix_id) do
      nil -> {:cancel, :mix_not_found}
      mix -> run_cut(mix, args, persisted_id(job))
    end
  end

  # Inline execution has no row to record or retry.
  defp persisted_id(job), do: if(Ecto.get_meta(job, :state) == :loaded, do: job.id)

  defp run_cut(mix, args, job_id) do
    cut = %{
      job_id: job_id,
      start_ms: args["start_ms"],
      end_ms: args["end_ms"],
      artist: args["artist"] || "",
      title: args["title"],
      folder_key: args["folder_key"],
      segment_id: args["segment_id"]
    }

    case Mixes.cut_to_track(mix, cut) do
      {:ok, _track} -> :ok
      {:error, reason} when reason in [:no_audio, :unsafe_folder] -> {:cancel, reason}
      {:error, reason} -> {:error, reason}
    end
  end
end
