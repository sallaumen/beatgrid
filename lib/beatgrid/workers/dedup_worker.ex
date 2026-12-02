defmodule Beatgrid.Workers.DedupWorker do
  @moduledoc "Recomputes duplicate groups in the background."
  use Oban.Worker, queue: :default, max_attempts: 3, unique: [period: 30, states: :incomplete]

  alias Beatgrid.Dedup

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    batch_id = args["batch_id"]
    Dedup.broadcast_progress(%{status: :running, batch_id: batch_id})
    {:ok, %{exact: exact, fuzzy: fuzzy, near: near}} = Dedup.detect()
    Dedup.broadcast_progress(%{status: :done, batch_id: batch_id, groups: exact + fuzzy + near})
    :ok
  end

  @spec enqueue(Ecto.UUID.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(batch_id \\ Uniq.UUID.uuid7()),
    do: %{batch_id: batch_id} |> new() |> Oban.insert()
end
