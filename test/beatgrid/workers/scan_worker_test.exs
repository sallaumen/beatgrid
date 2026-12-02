defmodule Beatgrid.Workers.ScanWorkerTest do
  # The contention test uses a second, independent database connection.
  use Beatgrid.DataCase, async: false, oban: true

  alias Beatgrid.Audio.Metadata
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Workers.ScanWorker
  alias Ecto.Adapters.SQL.Sandbox

  @tag :tmp_dir
  test "perform/1 scans the given root", %{tmp_dir: root} do
    File.write!(Path.join(root, "a.mp3"), "data")

    stub(Beatgrid.Audio.Mock, :read_metadata, fn _path ->
      {:ok, %Metadata{title: "A", artist: "B", bitrate_kbps: 320, duration_ms: 200_000}}
    end)

    assert :ok = perform_job(ScanWorker, %{"root" => root, "mark_missing" => false})
    assert Tracks.count() == 1
  end

  @tag :tmp_dir
  test "a temporary row lock returns a retryable error and the next scan registers the file",
       %{tmp_dir: root} do
    rel = "#{Ecto.UUID.generate()}.mp3"
    File.write!(Path.join(root, rel), "audio")
    stub(Beatgrid.Audio.Mock, :read_metadata, fn _ -> {:ok, %Metadata{title: "Fixture"}} end)

    # Hold an uncommitted row with the same unique path on another connection.
    # The scan cannot see that row, but PostgreSQL must wait for it before inserting.
    caller = self()

    locker =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.transact(fn ->
            insert(:track, rel_path: rel)
            send(caller, :holding_path)

            receive do
              :release -> {:error, :release_fixture}
            after
              5_000 -> {:error, :fixture_timeout}
            end
          end)
        end)
      end)

    assert_receive :holding_path, 2_000
    absent = insert(:track, status: :present)
    args = %{"root" => root, "mark_missing" => true}
    Repo.query!("SET LOCAL lock_timeout = '100ms'")

    try do
      assert {:error, %Beatgrid.Error{code: :scan_database_failed, details: %{reason: message}}} =
               perform_job(ScanWorker, args)

      assert message =~ "55P03"

      assert Tracks.get(absent.id).status == :present
    after
      send(locker.pid, :release)
      Task.await(locker)
    end

    assert :ok = perform_job(ScanWorker, args)
    assert Tracks.get_by_path(rel).tag_title == "Fixture"
    assert Tracks.get(absent.id).status == :missing
  end

  test "enqueue/1 inserts a scan job carrying the root" do
    assert {:ok, %Oban.Job{}} = ScanWorker.enqueue(root: "/tmp/somewhere", mark_missing: false)
    assert_enqueued(worker: ScanWorker, args: %{"root" => "/tmp/somewhere"})
  end

  @tag :tmp_dir
  test "an unavailable library is retried without marking its tracks missing", %{tmp_dir: root} do
    track = insert(:track, rel_path: "MPB/song.mp3", status: :present)
    unavailable = Path.join(root, "unmounted")

    result = perform_job(ScanWorker, %{"root" => unavailable})

    assert Tracks.get(track.id).status == :present
    assert {:error, %Beatgrid.Error{details: %{path: ^unavailable, reason: :enoent}}} = result
  end
end
