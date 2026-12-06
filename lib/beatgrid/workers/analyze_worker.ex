defmodule Beatgrid.Workers.AnalyzeWorker do
  @moduledoc """
  Runs local audio analysis (BPM + key) for one track in the background.
  The analysis context broadcasts progress after saving. Queued on `:analysis` (small local_limit — librosa
  is CPU-heavy), unique per track so a track isn't queued twice.
  """
  use Oban.Worker,
    queue: :analysis,
    max_attempts: 2,
    unique: [period: 300, keys: [:track_id], states: :incomplete]

  alias Beatgrid.Analysis
  alias Beatgrid.Library.{Preparation, Tracks}

  @spec enqueue(Ecto.UUID.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(track_id, opts \\ []),
    do: Preparation.insert(__MODULE__, %{track_id: track_id}, opts)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"track_id" => track_id}} = job) do
    result =
      case Tracks.get(track_id) do
        nil -> {:cancel, :track_not_found}
        track -> finish(Analysis.analyze_track(track))
      end

    Preparation.advance(job, :analysis, result)
  end

  defp finish({:ok, _track}), do: :ok
  defp finish({:error, :playback_active}), do: {:snooze, 10}
  defp finish({:error, :enoent}), do: {:cancel, :file_missing}
  defp finish({:error, reason}), do: {:error, reason}
end
