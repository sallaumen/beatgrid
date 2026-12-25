defmodule Beatgrid.Workers.IntegrityCheckWorker do
  @moduledoc """
  Checks one track's file playability for the Resgate census (full ffmpeg
  decode). Queued on `:analysis`, unique per track.
  """
  use Oban.Worker,
    queue: :analysis,
    max_attempts: 2,
    unique: [period: :infinity, keys: [:track_id], states: :incomplete]

  alias Beatgrid.Library.{Preparation, Tracks}
  alias Beatgrid.Rescue

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"track_id" => track_id}} = job) do
    result =
      case Tracks.get(track_id) do
        nil -> :ok
        track -> check(track)
      end

    Preparation.advance(job, :integrity, result)
  end

  defp check(track) do
    case Rescue.check(track) do
      {:ok, _updated} -> :ok
      # No retry installs ffmpeg; a timeout or a failed run deserves another go.
      {:error, {:unchecked, :tool_missing}} -> {:cancel, :tool_missing}
      # The file was swapped meanwhile: read the one there now. Not a failure of this job.
      {:error, :recording_changed} -> {:snooze, 1}
      {:error, _reason} = error -> error
    end
  end

  @spec enqueue(Ecto.UUID.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(track_id, opts \\ []),
    do: Preparation.insert(__MODULE__, %{track_id: track_id}, opts)
end
