defmodule Beatgrid.Workers.DedupWorker do
  @moduledoc "Recomputes duplicate groups in the background."
  # Every import asks for a search. One still waiting covers them all, while a running one
  # may have read the library before the request.
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [
      period: :infinity,
      fields: [:worker],
      states: [:available, :scheduled, :retryable, :suspended]
    ]

  alias Beatgrid.Dedup

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    batch_id = args["batch_id"]
    Dedup.broadcast_progress(%{status: :running, batch_id: batch_id})

    case detect() do
      {:ok, %{exact: exact, fuzzy: fuzzy, near: near, title_duration: title} = result} ->
        :ok = Dedup.record_scan(result)

        Dedup.broadcast_progress(%{
          status: :done,
          batch_id: batch_id,
          groups: exact + fuzzy + near + title + result.import_meta
        })

      {:error, _reason} = error ->
        # Oban tries again until the last attempt: only then is the search over.
        if job.attempt >= job.max_attempts,
          do: Dedup.broadcast_progress(%{status: :failed, batch_id: batch_id})

        error
    end
  end

  defp detect do
    Dedup.detect()
  rescue
    error -> {:error, Exception.message(error)}
  end

  @spec enqueue(Ecto.UUID.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(batch_id \\ Uniq.UUID.uuid7()),
    do: %{batch_id: batch_id} |> new() |> Oban.insert()
end
