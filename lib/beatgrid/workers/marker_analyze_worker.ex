defmodule Beatgrid.Workers.MarkerAnalyzeWorker do
  @moduledoc """
  Detects cue markers (intro / outro / sections) for one track via audio analysis,
  in the background. Queued on `:analysis` (librosa is CPU-heavy), unique per track.
  `Markers.detect/1` persists the auto markers and broadcasts, so subscribed pages
  refresh live when it finishes.
  """
  use Oban.Worker,
    queue: :analysis,
    max_attempts: 2,
    unique: [period: 300, keys: [:track_id], states: :incomplete]

  alias Beatgrid.Library.{Preparation, Tracks}
  alias Beatgrid.Markers

  @spec enqueue(Ecto.UUID.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(track_id, opts \\ []),
    do: Preparation.insert(__MODULE__, %{track_id: track_id}, opts)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"track_id" => track_id}} = job) do
    result =
      case Tracks.get(track_id) do
        nil -> {:cancel, :track_not_found}
        track -> finish(Markers.detect(track))
      end

    Preparation.advance(job, :markers, result)
  end

  defp finish({:ok, _track}), do: :ok
  defp finish({:error, :playback_active}), do: {:snooze, 10}
  defp finish({:error, :enoent}), do: {:cancel, :file_missing}
  defp finish({:error, reason}), do: {:error, reason}
end
