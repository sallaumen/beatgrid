defmodule Beatgrid.Jobs.Query do
  @moduledoc """
  Reads behind the task queue page, all over Oban's own job table: what each
  queue is doing, running batches with their pace, history by lot, the failures
  that need the DJ, and the counts on the filters.

  A *lot* is derived, not stored: jobs of one worker inserted in the same minute,
  or the preparation steps of one imported track (`args.prepare`).
  """
  import Ecto.Query

  alias Beatgrid.Jobs.Failure
  alias Beatgrid.Repo

  @active ~w(available scheduled executing retryable suspended)
  @failed ~w(discarded cancelled)
  # Two downloads are not a batch; below this, jobs stay individual rows.
  @lot_min 3
  @pace_window_min 10
  @failure_scan 500

  @type tally :: %{
          worker: String.t(),
          state: String.t(),
          errors?: boolean(),
          count: non_neg_integer()
        }
  @type counts :: %{
          active: non_neg_integer(),
          needs_you: non_neg_integer(),
          cancelled_clean: non_neg_integer(),
          completed: non_neg_integer(),
          all: non_neg_integer()
        }
  @type subject :: {:track, String.t()} | {:url, String.t()} | {:job, pos_integer()}
  @type failure_group :: %{
          id: pos_integer(),
          subject: subject(),
          cause: Failure.t(),
          jobs: [Oban.Job.t(), ...]
        }
  @type pace ::
          :measuring
          | :stalled
          | %{per_min: float(), eta_min: pos_integer(), window_min: pos_integer()}
  @type batch :: %{
          worker: String.t(),
          queue: String.t(),
          remaining: pos_integer(),
          done: non_neg_integer(),
          failed: non_neg_integer(),
          started_at: DateTime.t(),
          pace: pace(),
          executing: Oban.Job.t() | nil
        }
  @type lot :: %{
          worker: String.t() | nil,
          minute: String.t() | nil,
          track_id: String.t() | nil,
          count: pos_integer(),
          completed: non_neg_integer(),
          failed: non_neg_integer(),
          active: non_neg_integer(),
          started_at: DateTime.t(),
          finished_at: DateTime.t() | nil
        }
  @type queue_row :: %{queue: String.t(), executing: [Oban.Job.t()], waiting: non_neg_integer()}

  @doc "Whether the job is a step of an imported track's preparation chain."
  defmacro prepare?(args) do
    quote do: fragment("coalesce(? ->> 'prepare', 'false') = 'true'", unquote(args))
  end

  @doc "Whether Oban recorded at least one failed attempt."
  defmacro errors?(errors) do
    quote do: fragment("cardinality(?) > 0", unquote(errors))
  end

  @doc "A failed job that carries a reason; a cancellation without one was a choice, not a failure."
  defmacro needs_attention?(job) do
    quote do
      unquote(job).state == "discarded" or
        (unquote(job).state == "cancelled" and errors?(unquote(job).errors))
    end
  end

  @doc "Restricts a job query to one worker's short name; `nil` keeps every worker."
  @spec for_worker(Ecto.Queryable.t(), String.t() | nil) :: Ecto.Query.t()
  def for_worker(query, nil), do: from(j in query)

  def for_worker(query, worker),
    do: where(query, [j], j.worker == ^"Beatgrid.Workers.#{worker}")

  @doc """
  Most recent jobs, newest first. Options: `:limit`, `:states`, `:worker` (short
  name), `:loose` (leave out jobs that belong to a lot), `:outside_batches`
  (leave out plain jobs of these workers), `:minute` (one lot's insertion minute)
  and `:search` (`%{track_ids: ids, text: text}`, matching the track or a
  download title).
  """
  @spec list_recent(keyword()) :: [Oban.Job.t()]
  def list_recent(opts \\ []) do
    Oban.Job
    |> for_worker(opts[:worker])
    |> order_by([j], desc: j.id)
    |> limit(^(opts[:limit] || 100))
    |> filter_states(opts[:states])
    |> filter_loose(opts[:loose], opts[:worker])
    |> filter_outside(opts[:outside_batches])
    |> filter_minute(opts[:minute])
    |> filter_search(opts[:search])
    |> Repo.all()
  end

  defp filter_states(query, nil), do: query
  defp filter_states(query, states), do: where(query, [j], j.state in ^states)

  defp filter_loose(query, true, worker) do
    sized =
      from k in subquery(keyed(worker)),
        select: %{id: k.id, size: over(count(), partition_by: [k.lot, k.slot])}

    loose = from s in subquery(sized), where: s.size < @lot_min, select: s.id
    where(query, [j], j.id in subquery(loose))
  end

  defp filter_loose(query, _loose, _worker), do: query

  defp filter_outside(query, workers) when workers in [nil, []], do: query

  defp filter_outside(query, workers) do
    modules = Enum.map(workers, &"Beatgrid.Workers.#{&1}")
    where(query, [j], prepare?(j.args) or j.worker not in ^modules)
  end

  defp filter_minute(query, nil), do: query

  defp filter_minute(query, minute) do
    where(
      query,
      [j],
      not prepare?(j.args) and
        fragment("to_char(date_trunc('minute', ?), 'YYYY-MM-DD\"T\"HH24:MI')", j.inserted_at) ==
          ^minute
    )
  end

  defp filter_search(query, nil), do: query

  defp filter_search(query, %{track_ids: ids, text: text}) do
    pattern = "%" <> String.replace(text, ~r/[\\%_]/, "\\\\\\0") <> "%"

    where(
      query,
      [j],
      fragment("? ->> 'track_id' = ANY(?)", j.args, ^ids) or
        ilike(fragment("? ->> 'title'", j.args), ^pattern)
    )
  end

  @doc "One row per worker, state and presence of errors: the source of every count on the page."
  @spec tallies() :: [tally()]
  def tallies do
    Oban.Job
    |> group_by([j], [j.worker, j.state, errors?(j.errors)])
    |> select([j], %{
      worker: j.worker,
      state: j.state,
      errors?: errors?(j.errors),
      count: count()
    })
    |> Repo.all()
  end

  @doc "Filter counts for one worker's short name, or for every worker."
  @spec counts([tally()], String.t() | nil) :: counts()
  def counts(tallies, worker \\ nil) do
    module = worker && "Beatgrid.Workers.#{worker}"

    tallies
    |> Enum.filter(&(is_nil(module) or &1.worker == module))
    |> Enum.reduce(%{active: 0, needs_you: 0, cancelled_clean: 0, completed: 0, all: 0}, fn
      tally, acc ->
        acc
        |> Map.update!(:all, &(&1 + tally.count))
        |> Map.update!(bucket(tally), &(&1 + tally.count))
    end)
  end

  defp bucket(%{state: state}) when state in @active, do: :active
  defp bucket(%{state: "completed"}), do: :completed
  defp bucket(%{state: "cancelled", errors?: false}), do: :cancelled_clean
  defp bucket(_failed), do: :needs_you

  @doc "Worker short names that have jobs, with their totals, largest first."
  @spec worker_counts([tally()]) :: [{String.t(), pos_integer()}]
  def worker_counts(tallies) do
    tallies
    |> Enum.group_by(&(&1.worker |> String.split(".") |> List.last()), & &1.count)
    |> Enum.map(fn {worker, counts} -> {worker, Enum.sum(counts)} end)
    |> Enum.sort_by(fn {worker, count} -> {-count, worker} end)
  end

  @doc """
  Failures that carry a reason, one group per subject (track, download URL or
  lone job) and cause, newest first.
  """
  @spec failure_groups(String.t() | nil) :: [failure_group()]
  def failure_groups(worker \\ nil) do
    # shortcut: groups the newest 500 failures in memory (the table keeps 7 days,
    # about ten real failures); group in SQL if failures ever reach that many.
    Oban.Job
    |> for_worker(worker)
    |> where([j], needs_attention?(j))
    |> order_by([j], desc: j.id)
    |> limit(@failure_scan)
    |> Repo.all()
    |> Enum.group_by(&{subject(&1), Failure.cause(&1).code})
    |> Enum.map(fn {{subject, _code}, [newest | _] = jobs} ->
      %{id: List.last(jobs).id, subject: subject, cause: Failure.cause(newest), jobs: jobs}
    end)
    |> Enum.sort_by(&hd(&1.jobs).id, :desc)
  end

  defp subject(%Oban.Job{args: %{"track_id" => id}}) when is_binary(id), do: {:track, id}
  defp subject(%Oban.Job{args: %{"url" => url}}) when is_binary(url), do: {:url, url}
  defp subject(%Oban.Job{id: id}), do: {:job, id}

  @doc """
  Batches still running: unfinished plain jobs of one worker. A batch starts at
  its oldest unfinished insertion; done and failed count what ended since then.
  """
  @spec active_batches(String.t() | nil, DateTime.t()) :: [batch()]
  def active_batches(worker \\ nil, now \\ DateTime.utc_now()) do
    Oban.Job
    |> for_worker(worker)
    |> where([j], j.state in ^@active and not prepare?(j.args))
    |> group_by([j], [j.worker, j.queue])
    |> having([j], count() >= @lot_min)
    |> select([j], %{
      worker: j.worker,
      queue: j.queue,
      remaining: count(),
      started_at: min(j.inserted_at)
    })
    |> Repo.all()
    |> Enum.map(&batch(&1, now))
    |> Enum.sort_by(& &1.started_at, DateTime)
  end

  defp batch(%{worker: module, started_at: since} = head, now) do
    # The pace is measured over the last ten minutes, or the batch's age if younger.
    window = min(@pace_window_min, max(DateTime.diff(now, since, :minute), 0))
    recent_since = DateTime.add(now, -window, :minute)
    plain = from j in Oban.Job, where: j.worker == ^module and not prepare?(j.args)

    stats =
      Repo.one(
        from j in plain,
          select: %{
            done: filter(count(), j.state == "completed" and j.completed_at >= ^since),
            recent: filter(count(), j.state == "completed" and j.completed_at >= ^recent_since),
            failed:
              filter(
                count(),
                j.state in ^@failed and
                  fragment("coalesce(?, ?)", j.cancelled_at, j.discarded_at) >= ^since
              )
          }
      )

    executing =
      Repo.one(
        from j in plain,
          where: j.state == "executing",
          order_by: [asc: j.attempted_at],
          limit: 1
      )

    %{
      worker: module |> String.split(".") |> List.last(),
      queue: head.queue,
      remaining: head.remaining,
      done: stats.done,
      failed: stats.failed,
      started_at: since,
      pace: pace(stats.recent, window, head.remaining),
      executing: executing
    }
  end

  defp pace(_recent, window, _remaining) when window < 2, do: :measuring
  defp pace(0, _window, _remaining), do: :stalled

  defp pace(recent, window, remaining) do
    per_min = recent / window
    %{per_min: per_min, eta_min: max(ceil(remaining / per_min), 1), window_min: window}
  end

  @doc "Query for a running batch's unfinished plain jobs: what \"cancelar o que falta\" stops."
  @spec batch_remaining(String.t()) :: Ecto.Query.t()
  def batch_remaining(worker) do
    Oban.Job
    |> for_worker(worker)
    |> where([j], j.state in ^@active and not prepare?(j.args))
  end

  @doc "History by lot, newest first: batches by worker and insertion minute, imports by track."
  @spec lots(String.t() | nil, pos_integer()) :: [lot()]
  def lots(worker \\ nil, limit \\ 30) do
    # shortcut: a batch inserted across a minute boundary shows as two lots;
    # tag the enqueue with a batch id (as DownloadWorker does) to make it exact.
    from(k in subquery(keyed(worker)),
      group_by: [k.lot, k.slot],
      having: count() >= @lot_min,
      order_by: [desc: max(k.id)],
      limit: ^limit,
      select: %{
        lot: k.lot,
        slot: k.slot,
        count: count(),
        completed: filter(count(), k.state == "completed"),
        failed: filter(count(), k.state in ^@failed),
        active: filter(count(), k.state in ^@active),
        started_at: type(min(k.inserted_at), :utc_datetime_usec),
        finished_at: type(max(k.finished_at), :utc_datetime_usec)
      }
    )
    |> Repo.all()
    |> Enum.map(fn
      %{lot: "prepare", slot: track_id} = lot ->
        lot
        |> Map.drop([:lot, :slot])
        |> Map.merge(%{worker: nil, minute: nil, track_id: track_id})

      %{lot: module, slot: minute} = lot ->
        worker = module |> String.split(".") |> List.last()

        lot
        |> Map.drop([:lot, :slot])
        |> Map.merge(%{worker: worker, minute: minute, track_id: nil})
    end)
  end

  # Every job with the lot it belongs to.
  defp keyed(worker) do
    from j in for_worker(Oban.Job, worker),
      select: %{
        id: j.id,
        state: j.state,
        inserted_at: j.inserted_at,
        finished_at:
          fragment("coalesce(?, ?, ?)", j.completed_at, j.cancelled_at, j.discarded_at),
        lot:
          fragment(
            "CASE WHEN coalesce(? ->> 'prepare', 'false') = 'true' THEN 'prepare' ELSE ? END",
            j.args,
            j.worker
          ),
        slot:
          fragment(
            "CASE WHEN coalesce(? ->> 'prepare', 'false') = 'true' THEN ? ->> 'track_id' ELSE to_char(date_trunc('minute', ?), 'YYYY-MM-DD\"T\"HH24:MI') END",
            j.args,
            j.args,
            j.inserted_at
          )
      }
  end

  @doc "Queues that have unfinished work: what executes now and how many wait."
  @spec queue_rows() :: [queue_row()]
  def queue_rows do
    executing =
      Oban.Job
      |> where([j], j.state == "executing")
      |> order_by([j], asc: j.attempted_at)
      |> Repo.all()
      |> Enum.group_by(& &1.queue)

    Oban.Job
    |> where([j], j.state in ^@active)
    |> group_by([j], j.queue)
    |> select([j], {j.queue, count()})
    |> Repo.all()
    |> Enum.map(fn {queue, total} ->
      running = Map.get(executing, queue, [])
      %{queue: queue, executing: running, waiting: total - length(running)}
    end)
    |> Enum.sort_by(&{-length(&1.executing), &1.queue})
  end

  @doc "When the latest job completed; `nil` with no completed job in the history."
  @spec last_completed_at() :: DateTime.t() | nil
  def last_completed_at, do: Repo.one(from j in Oban.Job, select: max(j.completed_at))
end
