defmodule Beatgrid.Workers.VocalReviewWorker do
  @moduledoc "Runs requested local vocal transcription one at a time on its own queue."
  use Oban.Worker,
    queue: :lyrics,
    max_attempts: 2,
    unique: [period: :infinity, keys: [:track_id], states: :incomplete]

  alias Beatgrid.Library.Preparation
  alias Beatgrid.VocalReview

  @spec enqueue(Ecto.UUID.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(id, opts \\ []), do: Preparation.insert(__MODULE__, %{track_id: id}, opts)

  @impl Oban.Worker
  def perform(job) do
    case :global.trans({__MODULE__, self()}, fn -> VocalReview.transcribe(job) end, [node()], 0) do
      :aborted -> {:snooze, 10}
      result -> Preparation.advance(job, :lyrics, result)
    end
  end
end
