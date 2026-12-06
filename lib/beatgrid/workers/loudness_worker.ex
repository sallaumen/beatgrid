defmodule Beatgrid.Workers.LoudnessWorker do
  @moduledoc """
  Measures one track's loudness (LUFS + true peak) in the background, broadcasting a
  progress tick so the Painel updates. Offline + quota-free; deduped per track while
  a job is in flight. A missing file or a missing ffmpeg cancels (a retry cannot
  fix either); any other measurement failure retries then discards. The track
  stays unmeasured and can be re-run from the Painel.
  """
  use Oban.Worker,
    queue: :loudness,
    max_attempts: 3,
    unique: [period: 30, keys: [:track_id], states: :incomplete]

  alias Beatgrid.Library.{Preparation, Tracks}
  alias Beatgrid.Loudness

  @spec enqueue(Ecto.UUID.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(track_id, opts \\ []),
    do: Preparation.insert(__MODULE__, %{track_id: track_id}, opts)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"track_id" => id}} = job) do
    result =
      case Tracks.get(id) do
        nil -> {:cancel, :track_not_found}
        track -> track |> Loudness.measure_track(background: true) |> finish()
      end

    Preparation.advance(job, :loudness, result)
  end

  defp finish({:ok, _track}) do
    Loudness.broadcast_tick()
    :ok
  end

  defp finish({:error, :playback_active}), do: {:snooze, 10}
  defp finish({:error, :enoent}), do: {:cancel, :file_missing}
  defp finish({:error, :ffmpeg_not_found}), do: {:cancel, :ffmpeg_not_found}
  defp finish({:error, reason}), do: {:error, reason}
end
