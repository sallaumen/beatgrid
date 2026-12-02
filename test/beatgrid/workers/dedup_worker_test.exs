defmodule Beatgrid.Workers.DedupWorkerTest do
  use Beatgrid.DataCase, async: true, oban: true

  alias Beatgrid.Dedup
  alias Beatgrid.Workers.DedupWorker

  test "perform/1 detects duplicate groups" do
    insert(:track, content_sha256: "abc", rel_path: "a.mp3")
    insert(:track, content_sha256: "abc", rel_path: "b.mp3")

    assert :ok = perform_job(DedupWorker, %{})
    assert [_] = Dedup.list_groups()
  end

  test "enqueue/0 inserts a dedup job" do
    assert {:ok, %Oban.Job{}} = DedupWorker.enqueue()
    assert_enqueued(worker: DedupWorker)
  end

  test "perform/1 broadcasts :running then :done progress" do
    insert(:track, content_sha256: "abc", rel_path: "a.mp3")
    insert(:track, content_sha256: "abc", rel_path: "b.mp3")

    :ok = Dedup.subscribe()
    assert :ok = perform_job(DedupWorker, %{})

    assert_received {:dedup_progress, %{status: :running}}
    assert_received {:dedup_progress, %{status: :done, groups: 1}}
  end

  test "a failed detection retries quietly and reports :failed on the last attempt" do
    :ok = Dedup.subscribe()
    test = self()

    # A bare process is outside this async test's sandbox: the database refuses
    # it, which is what a lost connection looks like to the worker.
    perform_without_db = fn attempt ->
      spawn_link(fn ->
        send(test, {:result, perform_job(DedupWorker, %{batch_id: "b1"}, attempt: attempt)})
      end)

      assert_receive {:result, result}, 2_000
      result
    end

    assert {:error, _reason} = perform_without_db.(1)
    refute_received {:dedup_progress, %{status: :failed}}

    assert {:error, _reason} = perform_without_db.(3)
    assert_received {:dedup_progress, %{status: :failed, batch_id: "b1"}}
    refute_received {:dedup_progress, %{status: :done}}
  end
end
