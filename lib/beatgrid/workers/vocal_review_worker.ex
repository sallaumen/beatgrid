defmodule Beatgrid.Workers.VocalReviewWorker do
  @moduledoc "Runs explicitly requested local vocal transcription on the analysis queue."
  use Oban.Worker,
    queue: :analysis,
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
