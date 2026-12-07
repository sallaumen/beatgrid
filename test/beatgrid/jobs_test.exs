defmodule Beatgrid.JobsTest do
  use Beatgrid.DataCase, async: false, oban: true

  alias Beatgrid.{Error, Jobs}
  alias Beatgrid.Workers.{DedupWorker, DownloadWorker}

  defp insert_job(args, state \\ "available") do
    args
    |> DownloadWorker.new()
    |> Oban.insert!()
    |> Ecto.Changeset.change(state: state)
    |> Repo.update!()
  end

  test "a conflict without a persisted download cannot be attached to a batch" do
    conflict = %Oban.Job{conflict?: true}

    assert {:error, %Error{code: :download_busy}} =
             Jobs.follow_download(conflict, Ecto.UUID.generate())

    assert {:error, %Error{code: :download_busy}} = Jobs.follow_download(conflict, nil)
  end

  test "state groups match Oban without changing the order of active phases" do
    assert Jobs.active_states() == ~w(available scheduled executing retryable suspended)

    assert MapSet.new(Jobs.active_states()) ==
             MapSet.new(Enum.map(Oban.Job.unique_states(:incomplete), &Atom.to_string/1))

    assert MapSet.new(Jobs.states()) == MapSet.new(Enum.map(Oban.Job.states(), &Atom.to_string/1))
    assert Jobs.failed_states() == ~w(discarded cancelled)
    assert Jobs.active_state?("retryable")
    assert Jobs.retryable_state?("retryable")
    assert Jobs.retryable_state?("discarded")
    assert Jobs.retryable_state?("cancelled")
    refute Jobs.retryable_state?("completed")
    refute Jobs.active_state?("completed")
    refute Jobs.failed_state?("available")
  end

  test "list_recent returns jobs newest-first" do
    _old = insert_job(%{url: "https://y/1"})
    new = insert_job(%{url: "https://y/2"})

    assert [first, _] = Jobs.list_recent()
    assert first.id == new.id
    assert first.args == %{"url" => "https://y/2"}
  end

  test "list_recent filters by state" do
    insert_job(%{url: "https://y/ok"}, "completed")
    insert_job(%{url: "https://y/bad"}, "discarded")

    states = Jobs.list_recent(states: ["discarded"]) |> Enum.map(& &1.state)
    assert states == ["discarded"]
  end

  test "list_recent filters by worker short name" do
    insert_job(%{url: "https://y/dl"}, "discarded")

    %{}
    |> DedupWorker.new()
    |> Oban.insert!()

    assert [only] = Jobs.list_recent(worker: "DownloadWorker")
    assert only.worker == "Beatgrid.Workers.DownloadWorker"
    assert Jobs.list_recent(worker: "DedupWorker") |> length() == 1
  end

  test "retry reports exactly one eligible job changed and refuses a stale state" do
    for state <- ~w(discarded cancelled retryable) do
      job = insert_job(%{url: "https://y/retry-#{state}"}, state)
      assert :ok = Jobs.retry(job.id)
      assert Repo.get!(Oban.Job, job.id).state == "available"
      assert {:error, %Error{code: :job_not_actionable}} = Jobs.retry(job.id)
    end

    for state <- ~w(completed scheduled suspended executing) do
      job = insert_job(%{url: "https://y/no-retry-#{state}"}, state)
      assert {:error, %Error{code: :job_not_actionable}} = Jobs.retry(job.id)
      assert Repo.get!(Oban.Job, job.id).state == state
    end
  end

  test "cancel reports exactly one incomplete job changed and refuses terminal jobs" do
    for state <- Jobs.active_states() do
      job = insert_job(%{url: "https://y/cancel-#{state}"}, state)
      assert :ok = Jobs.cancel(job.id)
      assert Repo.get!(Oban.Job, job.id).state == "cancelled"
      assert {:error, %Error{code: :job_not_actionable}} = Jobs.cancel(job.id)
    end

    for state <- ~w(completed discarded cancelled) do
      job = insert_job(%{url: "https://y/no-cancel-#{state}"}, state)
      assert {:error, %Error{code: :job_not_actionable}} = Jobs.cancel(job.id)
      assert Repo.get!(Oban.Job, job.id).state == state
    end
  end

  test "invalid and absent job ids are errors without changing any jobs" do
    job = insert_job(%{url: "https://y/untouched"}, "discarded")

    for action <- [&Jobs.retry/1, &Jobs.cancel/1] do
      for id <- [nil, "not-an-integer", 0, -1, 9_223_372_036_854_775_808] do
        assert {:error, %Error{code: :invalid_job_id}} = action.(id)
      end

      assert {:error, %Error{code: :job_not_actionable}} = action.(9_223_372_036_854_775_807)
    end

    assert Repo.get!(Oban.Job, job.id).state == "discarded"
  end

  test "retry_failed re-queues and clear_failed deletes only terminal jobs" do
    insert_job(%{url: "https://y/keep"}, "available")
    insert_job(%{url: "https://y/dead1"}, "discarded")
    insert_job(%{url: "https://y/dead2"}, "cancelled")

    assert Jobs.retry_failed("DownloadWorker") == 2
    assert Jobs.list_recent(states: ["discarded", "cancelled"]) == []

    [j_1, j_2] = Jobs.list_recent(states: ["available"], worker: "DownloadWorker") |> Enum.take(2)
    assert j_1.state == "available" and j_2.state == "available"
  end

  test "retry_failed leaves paid workers alone, even when filtered to one" do
    paid =
      for worker <- ~w(MixRecognizeWorker ResolveSongWorker ReResolveWorker EnrichWorker) do
        Repo.insert!(%Oban.Job{
          worker: "Beatgrid.Workers.#{worker}",
          queue: "default",
          args: %{},
          state: "cancelled"
        })
      end

    insert_job(%{url: "https://y/dead"}, "discarded")

    assert Jobs.retry_failed() == 1
    assert Jobs.retry_failed("MixRecognizeWorker") == 0
    for job <- paid, do: assert(Repo.get!(Oban.Job, job.id).state == "cancelled")

    # the per-job retry stays available
    assert :ok = Jobs.retry(hd(paid).id)
    assert Repo.get!(Oban.Job, hd(paid).id).state == "available"
  end

  test "bulk retry skips Soundcharts imports and keeps ordinary and older imports eligible" do
    [paid_import | free_imports] =
      for opt_in <- [
            %{resolve_soundcharts: true},
            %{resolve_soundcharts: false},
            %{resolve_soundcharts: nil},
            %{}
          ] do
        Repo.insert!(%Oban.Job{
          worker: "Beatgrid.Workers.ImportWorker",
          queue: "scan",
          state: "discarded",
          args: Map.merge(%{items: [], batch_id: Ecto.UUID.generate()}, opt_in)
        })
      end

    assert Jobs.retry_failed("ImportWorker") == 3
    for job <- free_imports, do: assert(Repo.get!(Oban.Job, job.id).state == "available")
    assert Jobs.retry_failed() == 0
    assert Repo.get!(Oban.Job, paid_import.id).state == "discarded"

    assert :ok = Jobs.retry(paid_import.id)
    assert Repo.get!(Oban.Job, paid_import.id).state == "available"
  end

  test "clear_failed removes the failure rows without touching live jobs" do
    live = insert_job(%{url: "https://y/live"}, "executing")
    insert_job(%{url: "https://y/dead"}, "discarded")

    assert Jobs.clear_failed("DownloadWorker") == 1

    assert [only] = Jobs.list_recent(worker: "DownloadWorker")
    assert only.id == live.id
  end

  describe "run/1" do
    alias Beatgrid.Workers.MarkerAnalyzeWorker

    defp marker_job(attrs) do
      %{track_id: Ecto.UUID.generate()}
      |> MarkerAnalyzeWorker.new()
      |> Ecto.Changeset.change(attrs)
      |> Repo.insert!()
    end

    test "is nil for a worker without jobs" do
      assert Jobs.run(MarkerAnalyzeWorker) == nil
    end

    test "an idle worker reports its last run and why jobs gave up" do
      now = DateTime.utc_now()
      old = DateTime.add(now, -3600, :second)

      marker_job(state: "completed", inserted_at: old, attempted_at: old, completed_at: old)

      marker_job(
        state: "completed",
        inserted_at: now,
        attempted_at: DateTime.add(now, 2, :second),
        completed_at: DateTime.add(now, 12, :second)
      )

      marker_job(
        state: "cancelled",
        inserted_at: now,
        cancelled_at: DateTime.add(now, 20, :second),
        errors: [%{"attempt" => 1, "error" => "** (Oban.PerformError) {:cancel, :file_missing}"}]
      )

      marker_job(state: "cancelled", inserted_at: now, cancelled_at: now)

      assert %{active: 0, done: 1, failed: 2, total: 3, eta_ms: nil} =
               run = Jobs.run(MarkerAnalyzeWorker)

      assert DateTime.diff(run.finished_at, run.started_at, :second) == 18
      assert Enum.sort(run.reasons) == [cancelled: 1, file_missing: 1]
    end

    test "an active run counts from its oldest unfinished job and estimates what is left" do
      now = DateTime.utc_now()
      before = DateTime.add(now, -3600, :second)
      start = DateTime.add(now, -30, :second)

      # five jobs at a time on the analysis queue, ten seconds each
      marker_job(
        state: "completed",
        inserted_at: before,
        attempted_at: before,
        completed_at: DateTime.add(before, 10, :second)
      )

      marker_job(
        state: "completed",
        inserted_at: now,
        attempted_at: now,
        completed_at: DateTime.add(now, 10, :second)
      )

      marker_job(state: "available", inserted_at: start)
      marker_job(state: "executing", inserted_at: now, attempted_at: now)

      assert %{active: 2, done: 1, failed: 0, total: 3, finished_at: nil, eta_ms: 4000} =
               Jobs.run(MarkerAnalyzeWorker)

      assert Jobs.estimate_ms(MarkerAnalyzeWorker, 50) == 100_000
      assert Jobs.estimate_ms(DedupWorker, 50) == nil
    end

    test "cancel_waiting stops what has not started and leaves the executing job" do
      marker_job(state: "available")
      marker_job(state: "scheduled")
      running = marker_job(state: "executing", attempted_at: DateTime.utc_now())

      assert Jobs.cancel_waiting(MarkerAnalyzeWorker) == 2
      assert Repo.reload!(running).state == "executing"
      assert %{active: 1, failed: 2} = Jobs.run(MarkerAnalyzeWorker)
    end
  end
end
