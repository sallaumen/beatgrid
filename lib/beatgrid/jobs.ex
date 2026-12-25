defmodule Beatgrid.Jobs do
  @moduledoc """
  UI-facing read/control of background jobs — a thin wrapper over Oban's job table.
  The state shown is Oban's own (`available`/`executing`/`completed`/`retryable`/
  `discarded`/`cancelled`/`suspended`), so there is no parallel state machine to drift.
  """
  import Ecto.Query

  import Beatgrid.Jobs.Query, only: [errors?: 1]

  alias Beatgrid.{Error, Repo}
  alias Beatgrid.Jobs.{Failure, Query}

  # Keep incomplete phases in the order the DJ reads them in the task queue.
  @active_states ~w(available scheduled executing retryable suspended)
  # The two terminal give-up states — what "failed" means across the UI.
  @failed_states ~w(discarded cancelled)
  @retryable_states ["retryable" | @failed_states]
  # Not started yet: cancelling these never interrupts a write in progress.
  @waiting_states ~w(available scheduled retryable suspended)
  # shortcut: Oban jobs carry no run id, so an idle worker's last run is every job
  # inserted within this window of its newest one; store a run id if that misgroups.
  @run_window_s 120
  @max_job_id 9_223_372_036_854_775_807
  # Workers whose every run may spend AudD or Soundcharts calls. A bulk retry
  # skips them; the DJ retries those one job at a time.
  @paid_workers ~w(MixRecognizeWorker ReResolveWorker EnrichWorker)

  @doc "All job state names supported by Oban."
  @spec states() :: [String.t()]
  def states, do: Enum.map(Oban.Job.states(), &Atom.to_string/1)

  @doc "Incomplete phases in task-queue display order."
  @spec active_states() :: [String.t()]
  def active_states, do: @active_states

  @doc "Terminal failed states eligible for recovery."
  @spec failed_states() :: [String.t()]
  def failed_states, do: @failed_states

  @doc "Whether a job is unfinished and may be cancelled."
  @spec active_state?(term()) :: boolean()
  def active_state?(state), do: state in @active_states

  @doc "Whether a job has reached a terminal failure state."
  @spec failed_state?(term()) :: boolean()
  def failed_state?(state), do: state in @failed_states

  @doc "Whether the task queue offers an explicit retry for this state."
  @spec retryable_state?(term()) :: boolean()
  def retryable_state?(state), do: state in @retryable_states

  @doc "Most recent jobs, newest first; see `Beatgrid.Jobs.Query.list_recent/1` for the filters."
  defdelegate list_recent(opts \\ []), to: Query

  defdelegate tallies(), to: Query
  defdelegate counts(tallies, worker \\ nil), to: Query
  defdelegate worker_counts(tallies), to: Query
  defdelegate failure_groups(worker \\ nil), to: Query
  defdelegate active_batches(worker \\ nil), to: Query
  defdelegate lots(worker \\ nil), to: Query
  defdelegate last_completed_at(), to: Query

  @doc """
  Queues with unfinished work, each with whether its local producer is paused
  and how many jobs it runs at once. `status` asks the producer; a queue that
  is not running on this node reports neither.
  """
  @spec queue_overview((String.t() -> map())) :: [
          %{
            queue: String.t(),
            executing: [Oban.Job.t()],
            waiting: non_neg_integer(),
            paused: boolean(),
            limit: pos_integer() | nil
          }
        ]
  def queue_overview(status \\ &queue_status/1) do
    Enum.map(Query.queue_rows(), fn row ->
      status = status.(row.queue)

      Map.merge(row, %{
        paused: status[:paused] == true,
        limit: if(is_integer(status[:limit]), do: status[:limit])
      })
    end)
  end

  @doc "Whether this node takes jobs from a queue right now, with or without work in it."
  @spec queue_state(String.t()) :: :running | :paused | :stopped
  def queue_state(queue) do
    case queue_status(queue) do
      %{paused: false} -> :running
      %{paused: true} -> :paused
      _no_producer -> :stopped
    end
  end

  # One local GenServer call per queue that has work, none while the page is idle.
  defp queue_status(queue) do
    if Oban.Registry.whereis(Oban, {:producer, queue}),
      do: Oban.check_queue(queue: queue),
      else: %{}
  end

  @doc "All downloads in a reviewed batch, including jobs reused by Oban uniqueness."
  @spec downloads_in_batch(String.t()) :: [Oban.Job.t()]
  def downloads_in_batch(batch) do
    Oban.Job
    |> maybe_filter_worker("DownloadWorker")
    |> where([j], ^batch in j.tags)
    |> order_by([j], asc: j.id)
    |> Repo.all()
  end

  @doc "The persisted job for a confirmed local import batch, while its history exists."
  @spec local_import_in_batch(String.t()) :: Oban.Job.t() | nil
  def local_import_in_batch(batch) do
    Oban.Job.query(worker: Beatgrid.Workers.ImportWorker, args: %{batch_id: batch})
    |> order_by([j], desc: j.id)
    |> limit(1)
    |> Repo.one()
  end

  @doc "Newest explicit vocal analysis, including its bounded pending preview when complete."
  @spec vocal_review(Ecto.UUID.t()) :: Oban.Job.t() | nil
  def vocal_review(track_id) do
    Oban.Job.query(worker: Beatgrid.Workers.VocalReviewWorker, args: %{track_id: track_id})
    |> order_by([j], desc: j.id)
    |> limit(1)
    |> Repo.one()
  end

  @doc """
  Lock the selected download URLs for the current enqueue transaction.
  Oban can return a conflict without a job ID while another insert is uncommitted.
  Overlapping batches acquire keys in the same order, regardless of playlist order.
  Sharing 256 lock slots bounds database memory use even for very long playlists.
  """
  @spec lock_download_urls([String.t()]) :: :ok
  def lock_download_urls(urls) do
    Repo.query!(
      """
      SELECT pg_advisory_xact_lock(hashtext('beatgrid:download-url'), key)
      FROM (SELECT DISTINCT (hashtext(url) & 255) AS key FROM unnest($1::text[]) AS inputs(url)) AS keys
      ORDER BY key
      """,
      [urls]
    )

    :ok
  end

  @doc "Attach a second review batch to an in-flight download without changing its state."
  @spec follow_download(Oban.Job.t(), String.t() | nil) ::
          {:ok, Oban.Job.t()} | {:error, Error.t()}
  def follow_download(%Oban.Job{conflict?: true, id: nil}, _batch) do
    {:error, Error.new(:download_busy, "Outra importação está confirmando esta faixa.")}
  end

  def follow_download(%Oban.Job{conflict?: true} = job, batch) when is_binary(batch) do
    Oban.Job
    |> where([j], j.id == ^job.id and ^batch not in j.tags)
    |> Repo.update_all(push: [tags: batch])

    {:ok, job}
  end

  def follow_download(job, _batch), do: {:ok, job}

  @doc """
  Makes the waiting batch downloads wait at least `seconds` more, so a single song asks YouTube
  whether its limit is over. Songs requested one by one keep their own delay.
  """
  @spec hold_batch_downloads(pos_integer()) :: non_neg_integer()
  def hold_batch_downloads(seconds) do
    until = DateTime.add(DateTime.utc_now(), seconds)

    waiting =
      Oban.Job
      |> maybe_filter_worker("DownloadWorker")
      |> where([j], j.priority == 1 and j.state in ["available", "retryable"])
      |> where([j], j.scheduled_at < ^until)
      |> select([j], %{id: j.id})
      # Skipping rows held by a confirmation or a starting slot rules out a deadlock.
      |> lock("FOR UPDATE SKIP LOCKED")

    {count, _} =
      Oban.Job
      |> join(:inner, [j], w in subquery(waiting), on: w.id == j.id)
      |> Repo.update_all(set: [state: "retryable", scheduled_at: until])

    count
  end

  @doc "Whether a folder already has a recommendation search in flight."
  @spec folder_recommendation_pending?(String.t() | nil) :: boolean()
  def folder_recommendation_pending?(nil), do: false

  def folder_recommendation_pending?(folder) do
    Oban.Job.query(
      worker: Beatgrid.Workers.RecommendWorker,
      state: Oban.Job.unique_states(:incomplete),
      args: %{scope: "folder", folder: folder}
    )
    |> Repo.exists?()
  end

  defp maybe_filter_worker(query, nil), do: query

  defp maybe_filter_worker(query, worker),
    do: where(query, [j], j.worker == ^"Beatgrid.Workers.#{worker}")

  @doc "Whether a `worker` short name spends paid provider calls (AudD, Soundcharts) when it runs."
  @spec paid_worker?(String.t() | nil) :: boolean()
  def paid_worker?(worker), do: worker in @paid_workers

  @doc """
  Re-queues every failed (discarded/cancelled) job, optionally of one `worker`,
  except jobs that may spend provider quota directly or through import enrichment, and
  reanalyses that would replace the segments of a recorded set.
  Those jobs can be retried individually. Returns the count.
  """
  @spec retry_failed(String.t() | nil) :: non_neg_integer()
  def retry_failed(worker \\ nil),
    do: worker |> failed_query() |> where([j], is_nil(j.args["replaces"])) |> retry_unpaid()

  @doc "Re-queues the failed jobs among `ids` (one failure group), under the same paid-work rule."
  @spec retry_group([pos_integer()]) :: non_neg_integer()
  def retry_group(ids) when is_list(ids),
    do: nil |> failed_query() |> where([j], j.id in ^ids) |> retry_unpaid()

  defp retry_unpaid(query) do
    paid = Enum.map(@paid_workers, &"Beatgrid.Workers.#{&1}")

    {:ok, count} =
      query
      |> where([j], j.worker not in ^paid)
      # ImportWorker chains Soundcharts unless the option is false, null or absent.
      |> where(
        [j],
        j.worker != "Beatgrid.Workers.ImportWorker" or
          fragment("COALESCE(? -> 'resolve_soundcharts', 'null') IN ('false', 'null')", j.args)
      )
      |> Oban.retry_all_jobs()

    count
  end

  @doc """
  Deletes every failed (discarded/cancelled) job row, optionally of one `worker` —
  the permanent "limpar" for a failure list. Only terminal rows are touched; the
  jobs table is a log here, so deleting rows discards no pending work.
  """
  @spec clear_failed(String.t() | nil) :: non_neg_integer()
  def clear_failed(worker \\ nil) do
    {count, _} = Repo.delete_all(failed_query(worker))
    count
  end

  @doc """
  Deletes the cancelled jobs that recorded no error, optionally of one `worker`.
  They were stopped on purpose (by the DJ or by a newer request), so nothing is
  left to recover; failures with a reason stay.
  """
  @spec clear_cancelled(String.t() | nil) :: non_neg_integer()
  def clear_cancelled(worker \\ nil) do
    {count, _} =
      Oban.Job
      |> where([j], j.state == "cancelled" and not errors?(j.errors))
      |> maybe_filter_worker(worker)
      |> Repo.delete_all()

    count
  end

  @doc "Cancels what is left of a running batch: the unfinished plain jobs of one `worker`."
  @spec cancel_batch(String.t()) :: non_neg_integer()
  def cancel_batch(worker) when is_binary(worker) do
    {:ok, count} = worker |> Query.batch_remaining() |> Oban.cancel_all_jobs()
    count
  end

  defp failed_query(worker) do
    Oban.Job
    |> where([j], j.state in ^@failed_states)
    |> maybe_filter_worker(worker)
  end

  @doc "How many jobs of `worker` gave up (discarded or cancelled)."
  @spec failed_count(module()) :: non_neg_integer()
  def failed_count(worker) do
    Oban.Job
    |> where([j], j.worker == ^worker_name(worker) and j.state in ^@failed_states)
    |> Repo.aggregate(:count, :id)
  end

  @type run :: %{
          active: non_neg_integer(),
          done: non_neg_integer(),
          failed: non_neg_integer(),
          total: non_neg_integer(),
          started_at: DateTime.t() | nil,
          finished_at: DateTime.t() | nil,
          reasons: [{Failure.code(), pos_integer()}],
          eta_ms: non_neg_integer() | nil
        }

  @doc """
  The current run of `worker` while any of its jobs is unfinished, otherwise its
  last one, read from the job table so a reload shows the same thing. `nil` when
  the table holds no job of that worker (never ran, or already pruned).
  """
  @spec run(module()) :: run() | nil
  def run(worker) do
    jobs = where(Oban.Job, [j], j.worker == ^worker_name(worker))

    bounds =
      Repo.one(
        from j in jobs,
          select: %{
            active_since:
              type(filter(min(j.inserted_at), j.state in ^@active_states), :utc_datetime_usec),
            newest: type(max(j.inserted_at), :utc_datetime_usec)
          }
      )

    case bounds do
      %{newest: nil} -> nil
      %{active_since: nil, newest: newest} -> summarize(worker, jobs, shift(newest))
      %{active_since: since} -> summarize(worker, jobs, since)
    end
  end

  defp shift(newest), do: DateTime.add(newest, -@run_window_s, :second)

  defp summarize(worker, jobs, since) do
    rows =
      Repo.all(
        from j in jobs,
          where: j.inserted_at >= ^since,
          group_by: j.state,
          select: %{
            state: j.state,
            count: count(),
            started_at: type(min(j.attempted_at), :utc_datetime_usec),
            finished_at:
              type(
                max(coalesce(j.completed_at, coalesce(j.cancelled_at, j.discarded_at))),
                :utc_datetime_usec
              )
          }
      )

    count = fn states -> rows |> Enum.filter(&(&1.state in states)) |> Enum.sum_by(& &1.count) end
    active = count.(@active_states)
    stamps = fn key -> rows |> Enum.map(&Map.fetch!(&1, key)) |> Enum.reject(&is_nil/1) end

    %{
      active: active,
      done: count.(["completed"]),
      failed: count.(@failed_states),
      total: Enum.sum_by(rows, & &1.count),
      started_at: Enum.min(stamps.(:started_at), DateTime, fn -> nil end),
      finished_at: if(active == 0, do: Enum.max(stamps.(:finished_at), DateTime, fn -> nil end)),
      reasons: failure_reasons(jobs, since),
      eta_ms: if(active > 0, do: estimate_ms(worker, active))
    }
  end

  defp failure_reasons(jobs, since) do
    from(j in jobs,
      where: j.inserted_at >= ^since and j.state in ^@failed_states,
      order_by: [desc: j.id],
      limit: 500,
      select: map(j, [:errors, :meta])
    )
    |> Repo.all()
    |> Enum.frequencies_by(&Failure.cause(&1).code)
    |> Enum.sort_by(fn {_reason, count} -> -count end)
  end

  @doc """
  How long `count` jobs of `worker` should take, from the mean run time of its
  last 200 completed jobs and its queue's concurrency. `nil` without history.
  The mean includes time a job spent waiting for playback to stop.
  """
  @spec estimate_ms(module(), non_neg_integer()) :: non_neg_integer() | nil
  def estimate_ms(worker, count) do
    recent =
      from j in Oban.Job,
        where: j.worker == ^worker_name(worker) and j.state == "completed",
        where: not is_nil(j.attempted_at) and not is_nil(j.completed_at),
        order_by: [desc: j.id],
        limit: 200,
        select: %{
          seconds: fragment("EXTRACT(EPOCH FROM (? - ?))", j.completed_at, j.attempted_at)
        }

    case Repo.one(from r in subquery(recent), select: type(avg(r.seconds), :float)) do
      nil -> nil
      seconds -> round(seconds * 1000 * count / queue_limit(worker))
    end
  end

  defp queue_limit(worker) do
    queues = Application.get_env(:beatgrid, Oban, [])[:queues] || []

    case queues[worker.__opts__()[:queue]] do
      limit when is_integer(limit) and limit > 0 -> limit
      _unset -> 1
    end
  end

  @settled_topic "jobs:settled"

  @doc "Hear every job that ended, whatever the outcome (contract: `Beatgrid.Events.job_settled/0`)."
  @spec subscribe_settled() :: :ok | {:error, term()}
  def subscribe_settled, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @settled_topic)

  @doc false
  def attach_settled do
    :telemetry.attach_many(
      {__MODULE__, :settled},
      [[:oban, :job, :stop], [:oban, :job, :exception]],
      &__MODULE__.handle_settled/4,
      nil
    )
  end

  # Oban emits this after it stored the outcome, so whoever reads the job table on
  # hearing it finds the job finished. A worker announcing from `perform` cannot
  # promise that, and says nothing when it fails.
  @doc false
  def handle_settled(_event, _measurements, %{worker: worker, state: state}, _config)
      when state in [:success, :cancelled, :discard] do
    Phoenix.PubSub.broadcast(Beatgrid.PubSub, @settled_topic, {:job_settled, worker})
  rescue
    # PubSub may be down on shutdown; telemetry detaches a handler that raises.
    ArgumentError -> :ok
  end

  def handle_settled(_event, _measurements, _metadata, _config), do: :ok

  @doc "Cancels the jobs of `worker` that have not started; the ones executing finish."
  @spec cancel_waiting(module()) :: non_neg_integer()
  def cancel_waiting(worker) do
    {:ok, count} =
      Oban.Job
      |> where([j], j.worker == ^worker_name(worker) and j.state in ^@waiting_states)
      |> Oban.cancel_all_jobs()

    count
  end

  defp worker_name(worker), do: worker |> Module.split() |> Enum.join(".")

  @doc "Re-queue a retryable or failed job, reporting when that state is no longer eligible."
  @spec retry(term()) :: :ok | {:error, Error.t()}
  def retry(id), do: control_job(id, @retryable_states, &Oban.retry_all_jobs/1)

  @doc "Re-queue one stopped download only while it belongs to the given import batch."
  @spec retry_batch_download(term(), String.t()) :: :ok | {:error, Error.t()}
  def retry_batch_download(id, batch) when is_binary(batch) do
    downloads = where(Oban.Job, [j], ^batch in j.tags) |> maybe_filter_worker("DownloadWorker")
    control_job(id, @failed_states, &Oban.retry_all_jobs/1, downloads)
  end

  @doc "Cancel an unfinished job, reporting when it is no longer eligible."
  @spec cancel(term()) :: :ok | {:error, Error.t()}
  def cancel(id), do: control_job(id, @active_states, &Oban.cancel_all_jobs/1)

  # Oban's singular operations return :ok even for absent or ineligible jobs.
  # The counted operations preserve Oban's notifications and distinguish no effect.
  defp control_job(id, states, action, jobs \\ Oban.Job)

  defp control_job(id, states, action, jobs)
       when is_integer(id) and id > 0 and id <= @max_job_id do
    query = where(jobs, [j], j.id == ^id and j.state in ^states)

    case action.(query) do
      {:ok, 1} ->
        :ok

      {:ok, 0} ->
        {:error,
         Error.new(:job_not_actionable, "A tarefa não está mais disponível para esta ação.", %{
           job_id: id
         })}
    end
  end

  defp control_job(_id, _states, _action, _jobs),
    do: {:error, Error.new(:invalid_job_id, "Identificador da tarefa inválido.")}
end
