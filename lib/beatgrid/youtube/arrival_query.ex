defmodule Beatgrid.YouTube.ArrivalQuery do
  @moduledoc "Download progress and recent results backed by Oban's retained jobs."
  import Ecto.Query

  alias Beatgrid.{Jobs, Repo}
  alias Beatgrid.Workers.DownloadWorker
  alias Oban.Job

  @doc "Merge only our result, returning the priority at publication even after a late promotion."
  @spec record(Job.t(), map()) :: Ecto.Query.t()
  def record(job, result) do
    stamp = %{"attempt" => job.attempt, "at_us" => System.system_time(:microsecond)}
    patch = %{"arrival" => Map.merge(result, stamp)}

    Job.query(worker: DownloadWorker)
    |> where(
      [j],
      j.id == ^job.id and j.attempt == ^job.attempt and j.state in ^Jobs.active_states()
    )
    |> update([j], set: [meta: fragment("? || ?", j.meta, type(^patch, :map))])
    |> select([j], j.priority)
  end

  @doc "The executing job may have published its result just before Oban acknowledges it."
  @spec pending() :: [map()]
  def pending do
    Job.query(worker: DownloadWorker)
    |> where([j], j.state in ^Jobs.active_states())
    |> where(
      [j],
      j.state != "executing" or
        fragment("?->'arrival'->>'attempt' IS DISTINCT FROM ?::text", j.meta, j.attempt)
    )
    |> order_by([j],
      asc: j.priority,
      desc: j.state == "executing",
      asc: j.scheduled_at,
      asc: j.id
    )
    |> select([j], %{
      id: j.id,
      priority: j.priority,
      title: fragment("?->>'title'", j.args),
      state: j.state,
      attempted_at: j.attempted_at
    })
    |> Repo.all()
  end

  @doc "Recover the published attempt even before Oban acknowledges it, never a superseded failure."
  @spec recent(DateTime.t(), non_neg_integer()) :: [map()]
  def recent(since, receipt_job \\ 0) do
    since_us = DateTime.to_unix(since, :microsecond)

    Job.query(worker: DownloadWorker)
    |> where([j], j.state in ["executing", "completed", "cancelled", "discarded"])
    |> where(
      [j],
      j.id == ^receipt_job or fragment("(?->'arrival'->>'at_us')::bigint", j.meta) > ^since_us
    )
    |> where([j], fragment("?->'arrival'->>'attempt' = ?::text", j.meta, j.attempt))
    |> order_by([j], desc: fragment("(?->'arrival'->>'at_us')::bigint", j.meta), desc: j.id)
    |> limit(8)
    |> select([j], %{id: j.id, priority: j.priority, result: fragment("?->'arrival'", j.meta)})
    |> Repo.all()
    |> Enum.reverse()
  end
end
