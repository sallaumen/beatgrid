defmodule Beatgrid.Workers.VocalReviewWorker do
  @moduledoc "Runs explicitly requested local vocal transcription on the analysis queue."
  use Oban.Worker,
    queue: :analysis,
    max_attempts: 2,
    unique: [period: :infinity, keys: [:track_id], states: :incomplete]

  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.VocalReview

  @spec enqueue(Ecto.UUID.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(id), do: %{track_id: id} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(job) do
    case :global.trans({__MODULE__, self()}, fn -> run_quietly(job) end, [node()], 0) do
      :aborted -> {:snooze, 10}
      result -> result
    end
  end

  defp run_quietly(job) do
    if QuietMode.active?() do
      {:snooze, 10}
    else
      task = Task.async(fn -> VocalReview.transcribe(job) end)
      await_preview(task)
    end
  end

  defp await_preview(task) do
    case Task.yield(task, 250) do
      {:ok, result} ->
        result

      nil ->
        if QuietMode.active?() do
          Task.shutdown(task, :brutal_kill)
          {:snooze, 10}
        else
          await_preview(task)
        end
    end
  end
end
