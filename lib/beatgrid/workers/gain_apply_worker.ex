defmodule Beatgrid.Workers.GainApplyWorker do
  @moduledoc """
  Applies the calculated loudness gain to one track, then broadcasts a loudness
  tick so dashboard counts refresh.
  """
  # The window deliberately includes completed jobs: a second click right after
  # an apply would remeasure the gained file and overwrite `gain_applied_db` with 0.
  use Oban.Worker,
    queue: :loudness,
    max_attempts: 3,
    unique: [period: 30, keys: [:track_id]]

  alias Beatgrid.Library.{Preparation, Tracks}
  alias Beatgrid.Loudness

  # Failures no retry can fix: they cancel instead of burning the attempts.
  @permanent [:ffmpeg_not_found, :unsupported_format, :loudness_not_measured, :track_unavailable]

  @spec enqueue(Ecto.UUID.t(), Ecto.UUID.t(), keyword()) ::
          {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(track_id, batch_id, opts \\ []),
    do: Preparation.insert(__MODULE__, %{track_id: track_id, batch_id: batch_id}, opts)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"track_id" => id} = args} = job) do
    result =
      case Tracks.get(id) do
        nil -> {:cancel, :track_not_found}
        track -> track |> Loudness.apply_gain(gain_opts(args)) |> finish()
      end

    Preparation.advance(job, :gain, result)
  end

  defp finish({:ok, _track}) do
    Loudness.broadcast_tick()
    :ok
  end

  defp finish({:error, :enoent}), do: {:cancel, :file_missing}
  defp finish({:error, reason}) when reason in @permanent, do: {:cancel, reason}
  defp finish({:error, reason}), do: {:error, reason}

  defp gain_opts(%{"batch_id" => batch_id}) when is_binary(batch_id), do: [batch_id: batch_id]
  defp gain_opts(_args), do: []
end
