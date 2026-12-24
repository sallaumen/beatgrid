defmodule Beatgrid.JobsTest do
  use Beatgrid.DataCase, async: false, oban: true

  alias Beatgrid.{Error, Jobs, Mixes}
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

  test "a bulk retry never repeats a reanalysis the DJ gave up on, and one by one it can" do
    mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/set.mp3")
    insert(:mix_segment, mix: mix, title: "Lamento Sertanejo", name_source: :manual)
    {:ok, reanalysis} = Mixes.reanalyze_tracks(mix)
    {:ok, first_run} = Mixes.reanalyze_tracks(insert(:mix, audio_path: "/tmp/_Mixes/new.mp3"))
    for job <- [reanalysis, first_run], do: :ok = Jobs.cancel(job.id)

    assert Jobs.retry_failed() == 1
    assert Repo.get!(Oban.Job, first_run.id).state == "available"
    assert Repo.get!(Oban.Job, reanalysis.id).state == "cancelled"

    assert Jobs.retry_group([reanalysis.id]) == 1
    assert Repo.get!(Oban.Job, reanalysis.id).state == "available"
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

      removed =
        marker_job(
          state: "cancelled",
          inserted_at: now,
          cancelled_at: now,
          errors: [
            %{"attempt" => 1, "error" => "** (Oban.PerformError) {:cancel, :track_not_found}"}
          ]
        )

      assert %{active: 0, done: 1, failed: 3, total: 4, eta_ms: nil} =
               run = Jobs.run(MarkerAnalyzeWorker)

      assert DateTime.diff(run.finished_at, run.started_at, :second) == 18
      assert Enum.sort(run.reasons) == [cancelled: 1, file_missing: 1, track_not_found: 1]

      # The run summary and the failure list name the cause with the same code.
      assert [%{code: :track_not_found}, %{code: :file_missing}] =
               Enum.map(Jobs.failure_groups("MarkerAnalyzeWorker"), & &1.cause)

      assert Jobs.Failure.cause(removed).code == :track_not_found
      assert Jobs.Failure.label(:track_not_found) == "faixa removida"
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

  describe "the task queue page reads" do
    alias Beatgrid.Jobs.Failure

    @t0 ~U[2026-12-01 22:17:05.000000Z]

    defp job(worker, attrs) do
      Repo.insert!(
        struct!(
          %Oban.Job{worker: "Beatgrid.Workers.#{worker}", queue: "analysis", state: "completed"},
          attrs
        )
      )
    end

    defp oban_error(reason),
      do: [%{"attempt" => 1, "at" => "2026-12-01T22:00:00Z", "error" => reason}]

    defp failed(worker, args, reason, state \\ "cancelled") do
      job(worker,
        args: args,
        state: state,
        errors:
          oban_error("** (Oban.PerformError) Beatgrid.Workers.#{worker} failed with #{reason}")
      )
    end

    test "a failure cause comes from the worker's stamp or Oban's printed result, never a guess" do
      cause = fn attrs -> Failure.cause(struct!(%Oban.Job{errors: []}, attrs)) end

      assert %{code: :file_missing} =
               cause.(errors: oban_error("x failed with {:cancel, :file_missing}"))

      assert %{code: :file_missing} =
               cause.(errors: oban_error("x failed with {:error, :enoent}"))

      assert %{code: :preview_changed} = cause.(meta: %{"failure" => "preview_changed"})

      assert %{code: :video_unavailable, message: "O vídeo está privado."} =
               cause.(
                 errors:
                   oban_error(
                     ~s(x failed with {:cancel, %Beatgrid.Error{code: :video_unavailable, message: "O vídeo está privado.", details: %{output: "ERROR"}}})
                   )
               )

      assert %{code: :youtube_forbidden} =
               cause.(errors: oban_error("ERROR: unable to download: HTTP Error 403: Forbidden"))

      assert %{code: :unclassified, message: nil} =
               cause.(errors: oban_error("** (RuntimeError) boom"))

      assert %{code: :unclassified} = cause.(meta: %{"failure" => "not_a_known_code"})

      assert %{code: :track_not_found} =
               cause.(errors: oban_error("x failed with {:cancel, :track_not_found}"))

      # Stopped from the screen before it ran: no error and no stamp.
      assert %{code: :cancelled} = cause.([])
    end

    test "failures group by track and cause; a cancellation without an error is not a failure" do
      track = Ecto.UUID.generate()

      gain_old =
        failed("GainApplyWorker", %{"track_id" => track}, "{:error, :enoent}", "discarded")

      gain = failed("GainApplyWorker", %{"track_id" => track}, "{:cancel, :file_missing}")
      markers = failed("MarkerAnalyzeWorker", %{"track_id" => track}, "{:cancel, :file_missing}")
      changed = failed("VocalReviewWorker", %{"track_id" => track}, "{:cancel, :preview_changed}")

      download =
        failed("DownloadWorker", %{"url" => "https://y/1", "title" => "Clipe"}, "{:error, :boom}")

      lone = failed("DedupWorker", %{}, "{:error, :boom}")
      job("VocalReviewWorker", args: %{"track_id" => track}, state: "cancelled")

      assert [
               %{subject: {:job, lone_id}, jobs: [%{id: lone_id}]},
               %{subject: {:url, "https://y/1"}, cause: %{code: :unclassified}},
               %{
                 subject: {:track, ^track},
                 cause: %{code: :preview_changed},
                 jobs: [changed_job]
               },
               %{id: id, subject: {:track, ^track}, cause: %{code: :file_missing}, jobs: missing}
             ] = Jobs.failure_groups()

      assert {lone_id, changed_job.id, id} == {lone.id, changed.id, gain_old.id}
      assert Enum.map(missing, & &1.id) == [markers.id, gain.id, gain_old.id]
      assert [%{jobs: [%{id: download_id}]}] = Jobs.failure_groups("DownloadWorker")
      assert download_id == download.id

      counts = Jobs.counts(Jobs.tallies())
      assert %{needs_you: 6, cancelled_clean: 1, active: 0, completed: 0, all: 7} = counts
      assert %{needs_you: 2, all: 2} = Jobs.counts(Jobs.tallies(), "GainApplyWorker")

      assert [{"GainApplyWorker", 2}, {"VocalReviewWorker", 2} | _] =
               Jobs.worker_counts(Jobs.tallies())
    end

    test "clearing cancellations keeps every failure that has a reason" do
      clean = job("VocalReviewWorker", state: "cancelled")
      other = job("DownloadWorker", state: "cancelled")
      kept = failed("VocalReviewWorker", %{}, "{:cancel, :preview_changed}")

      assert Jobs.clear_cancelled("VocalReviewWorker") == 1
      refute Repo.get(Oban.Job, clean.id)
      assert Repo.get(Oban.Job, other.id)
      assert Repo.get(Oban.Job, kept.id)
      assert Jobs.clear_cancelled() == 1
    end

    test "a group retry re-queues only its own failed jobs and never the paid ones" do
      mine = failed("GainApplyWorker", %{}, "{:error, :boom}")
      paid = failed("ResolveSongWorker", %{}, "{:error, :boom}")
      other = failed("GainApplyWorker", %{}, "{:error, :boom}")
      done = job("GainApplyWorker", [])

      assert Jobs.retry_group([mine.id, paid.id, done.id]) == 1
      assert Repo.get!(Oban.Job, mine.id).state == "available"
      assert Repo.get!(Oban.Job, paid.id).state == "cancelled"
      assert Repo.get!(Oban.Job, other.id).state == "cancelled"
      assert Repo.get!(Oban.Job, done.id).state == "completed"
    end

    test "a running batch counts what ended since its oldest unfinished job, and its pace" do
      now = DateTime.add(@t0, 30, :minute)

      lyrics = fn attrs ->
        job("VocalReviewWorker", [queue: "lyrics", inserted_at: @t0] ++ attrs)
      end

      for _ <- 1..3, do: lyrics.(state: "available")
      running = lyrics.(state: "executing", attempted_at: DateTime.add(now, -14, :second))
      # before this batch began: not part of it
      lyrics.(
        inserted_at: DateTime.add(@t0, -1, :day),
        completed_at: DateTime.add(@t0, -1, :hour)
      )

      for minutes <- [3, 5, 8, 25],
          do: lyrics.(completed_at: DateTime.add(now, -minutes, :minute))

      lyrics.(state: "cancelled", cancelled_at: DateTime.add(now, -1, :minute))
      prepare = lyrics.(state: "available", args: %{"prepare" => true, "track_id" => "t"})
      # two unfinished jobs are not a batch
      for _ <- 1..2, do: job("DedupWorker", state: "available", inserted_at: @t0)

      assert [batch] = Jobs.Query.active_batches(nil, now)

      assert %{worker: "VocalReviewWorker", queue: "lyrics", remaining: 4, done: 4, failed: 1} =
               batch

      assert batch.executing.id == running.id
      assert batch.started_at == @t0
      # 3 finished in the last 10 minutes → 0.3 per minute → 4 left take 14 minutes
      assert %{per_min: 0.3, eta_min: 14, window_min: 10} = batch.pace

      assert [%{pace: :measuring}] = Jobs.Query.active_batches(nil, DateTime.add(@t0, 1, :minute))
      assert [%{pace: :stalled}] = Jobs.Query.active_batches(nil, DateTime.add(now, 1, :hour))
      assert Jobs.Query.active_batches("DedupWorker", now) == []

      assert Jobs.cancel_batch("VocalReviewWorker") == 4
      assert Repo.get!(Oban.Job, prepare.id).state == "available"
      assert Jobs.Query.active_batches(nil, now) == []
    end

    test "history groups a worker's minute and an imported track into lots; the rest stay loose" do
      track = Ecto.UUID.generate()
      done = DateTime.add(@t0, 62, :minute)

      batch =
        for _ <- 1..3 do
          job("VocalReviewWorker", inserted_at: @t0, completed_at: done)
        end

      job("VocalReviewWorker", inserted_at: @t0, state: "cancelled", cancelled_at: @t0)
      next_minute = job("VocalReviewWorker", inserted_at: DateTime.add(@t0, 60, :second))
      pair = for _ <- 1..2, do: job("DownloadWorker", inserted_at: @t0)

      steps =
        for {worker, offset} <- [
              {"IntegrityCheckWorker", 0},
              {"LoudnessWorker", 90},
              {"AnalyzeWorker", 200}
            ] do
          job(worker,
            args: %{"prepare" => true, "track_id" => track},
            inserted_at: DateTime.add(@t0, offset, :second)
          )
        end

      assert [
               %{worker: nil, track_id: ^track, count: 3, completed: 3},
               %{
                 worker: "VocalReviewWorker",
                 minute: "2026-12-01T22:17",
                 count: 4,
                 completed: 3,
                 failed: 1,
                 active: 0,
                 started_at: @t0,
                 finished_at: ^done
               }
             ] = Jobs.lots()

      assert [%{worker: "VocalReviewWorker"}] = Jobs.lots("VocalReviewWorker")

      loose = Jobs.list_recent(loose: true) |> Enum.map(& &1.id) |> Enum.sort()
      assert loose == Enum.sort([next_minute.id | Enum.map(pair, & &1.id)])

      in_lot = Jobs.list_recent(worker: "VocalReviewWorker", minute: "2026-12-01T22:17")
      assert length(in_lot) == 4
      assert Enum.all?(batch, &(&1.id in Enum.map(in_lot, fn job -> job.id end)))

      # one worker's steps of an import are no lot on their own
      assert [step] = Jobs.list_recent(loose: true, worker: "LoudnessWorker")
      assert step.id == Enum.at(steps, 1).id
    end

    test "search finds a track's jobs and downloads by title, treating wildcards literally" do
      track = Ecto.UUID.generate()
      measured = job("LoudnessWorker", args: %{"track_id" => track})

      download =
        job("DownloadWorker", args: %{"url" => "https://y/1", "title" => "Sabiá 100% ao vivo"})

      job("LoudnessWorker", args: %{"track_id" => Ecto.UUID.generate()})
      job("DownloadWorker", args: %{"url" => "https://y/2", "title" => "Outra"})

      found = fn ids, text -> Jobs.list_recent(search: %{track_ids: ids, text: text}) end

      assert Enum.map(found.([track], "sabiá"), & &1.id) == [download.id, measured.id]
      assert Enum.map(found.([], "100%"), & &1.id) == [download.id]
      assert Enum.map(found.([], "%"), & &1.id) == [download.id]
      assert found.([], "_") == []
    end

    test "the queue overview lists only queues with work, running first, with the producer's pause" do
      now = DateTime.utc_now()
      running = job("VocalReviewWorker", queue: "lyrics", state: "executing", attempted_at: now)
      for _ <- 1..2, do: job("VocalReviewWorker", queue: "lyrics", state: "available")
      job("AnalyzeWorker", queue: "analysis", state: "scheduled")
      job("DownloadWorker", queue: "youtube", completed_at: now)

      status = fn
        "analysis" -> %{paused: true, limit: 5}
        _queue -> %{}
      end

      assert [
               %{
                 queue: "lyrics",
                 executing: [%{id: running_id}],
                 waiting: 2,
                 paused: false,
                 limit: nil
               },
               %{queue: "analysis", executing: [], waiting: 1, paused: true, limit: 5}
             ] = Jobs.queue_overview(status)

      assert running_id == running.id
      # no producer runs under manual testing: the default status reports nothing
      assert [%{paused: false, limit: nil} | _] = Jobs.queue_overview()
      assert DateTime.compare(Jobs.last_completed_at(), now) == :eq
    end
  end
end
