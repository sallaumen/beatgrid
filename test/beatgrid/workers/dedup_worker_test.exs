# Not async: the search records itself in Settings, whose cache belongs to the whole node.
# An async test reading any setting would refill it from its own transaction.
defmodule Beatgrid.Workers.DedupWorkerRecordTest do
  use Beatgrid.DataCase, async: false, oban: true

  alias Beatgrid.Dedup
  alias Beatgrid.Workers.DedupWorker

  setup do
    on_exit(fn -> Beatgrid.Settings.invalidate() end)
  end

  test "perform/1 records the search so the screen can date it" do
    insert(:track, content_sha256: "abc", rel_path: "a.mp3")
    insert(:track, content_sha256: "abc", rel_path: "b.mp3")
    insert(:track, content_sha256: "xyz", rel_path: "c.mp3")

    assert :ok = perform_job(DedupWorker, %{})
    assert %{tracks: 3, groups: 1, new_tracks: 0} = Dedup.last_scan()
  end
end

defmodule Beatgrid.Workers.DedupWorkerTest do
  use Beatgrid.DataCase, async: true, oban: true

  alias Beatgrid.Dedup
  alias Beatgrid.Workers.DedupWorker

  # The search records itself in Settings: its cached copy must not outlive the test.
  setup do
    on_exit(fn -> Beatgrid.Settings.invalidate() end)
  end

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

  test "imports waiting for a set to end share one search, and one made during a search waits" do
    {:ok, first} = DedupWorker.enqueue()
    assert {:ok, %{conflict?: true}} = DedupWorker.enqueue()

    first |> Ecto.Changeset.change(state: "executing") |> Repo.update!()
    assert {:ok, %{conflict?: false}} = DedupWorker.enqueue()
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

  describe "last_scan/0" do
    test "no date before any search: every present track is still to compare" do
      insert(:track, rel_path: "a.mp3")
      assert %{at: nil, new_tracks: 1, present: 1} = Dedup.last_scan()
    end

    test "falls back to the newest group when the search predates the record" do
      insert(:track, content_sha256: "abc", rel_path: "a.mp3")
      insert(:track, content_sha256: "abc", rel_path: "b.mp3")
      {:ok, _} = Dedup.detect()

      assert %{at: %DateTime{}, tracks: nil, groups: nil} = Dedup.last_scan()
    end

    test "record_scan/1 keeps when, how many tracks and how many groups are pending" do
      insert(:track, content_sha256: "abc", rel_path: "a.mp3")
      insert(:track, content_sha256: "abc", rel_path: "b.mp3")
      {:ok, result} = Dedup.detect()
      :ok = Dedup.record_scan(result)

      assert %{at: %DateTime{}, tracks: 2, groups: 1, new_tracks: 0} = Dedup.last_scan()
    end
  end
end
