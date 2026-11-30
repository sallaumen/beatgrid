defmodule Beatgrid.Workers.VocalReviewWorker do
  @moduledoc "Runs requested local vocal transcription one at a time on its own queue."
  use Oban.Worker,
    queue: :lyrics,
    max_attempts: 2,
    unique: [period: :infinity, keys: [:track_id], states: :incomplete]

  alias Beatgrid.VocalReview

  @spec enqueue(Ecto.UUID.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(id), do: %{track_id: id} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(job) do
    case :global.trans({__MODULE__, self()}, fn -> VocalReview.transcribe(job) end, [node()], 0) do
      :aborted -> {:snooze, 10}
      result -> result
    end
  end
end
