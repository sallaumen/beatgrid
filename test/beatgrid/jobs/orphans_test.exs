defmodule Beatgrid.Jobs.OrphansTest do
  use Beatgrid.DataCase, async: false, oban: true

  import ExUnit.CaptureLog

  alias Beatgrid.Jobs.Orphans
  alias Beatgrid.Repo
  alias Beatgrid.Workers.{DownloadWorker, ImportWorker}

  @url "https://www.youtube.com/watch?v=abcdefghij1"

  defp run(job, producer, started_at) do
    job
    |> change(
      state: "executing",
      attempt: 1,
      attempted_at: started_at,
      attempted_by: ["mac", producer]
    )
    |> Repo.update!()
  end

  defp start_oban(name) do
    start_supervised!(
      {Oban,
       name: name,
       repo: Repo,
       queues: [youtube: 1],
       plugins: [],
       peer: false,
       notifier: Oban.Notifiers.Isolated,
       stage_interval: :infinity}
    )
  end

  defp requested, do: elem(DownloadWorker.enqueue(@url), 1)
  defp state(job), do: Repo.reload!(job).state

  test "a song requested again after a restart downloads instead of joining the dead job" do
    booted_at = DateTime.utc_now()
    dead = run(requested(), Ecto.UUID.generate(), DateTime.add(booted_at, -60))

    # The dead row answers the new request, so nothing would ever run.
    assert {:ok, %{id: id, conflict?: true}} = DownloadWorker.enqueue(@url)
    assert id == dead.id

    assert Orphans.recover(booted_at, []) == 1
    assert state(dead) == "available"
  end

  test "only jobs of a producer that is gone are recovered during the same boot" do
    booted_at = DateTime.add(DateTime.utc_now(), -3600)
    [gone, live] = [Ecto.UUID.generate(), Ecto.UUID.generate()]
    dead = run(requested(), gone, DateTime.utc_now())
    {:ok, other} = DownloadWorker.enqueue("https://www.youtube.com/watch?v=abcdefghij2")
    running = run(other, live, DateTime.utc_now())

    assert Orphans.recover(booted_at, [gone]) == 1
    assert state(dead) == "available"
    assert state(running) == "executing"
  end

  test "a job that must not repeat on its own is left for the DJ to retry" do
    {:ok, job} = ImportWorker.enqueue([], Ecto.UUID.generate())
    booted_at = DateTime.utc_now()
    job = run(job, Ecto.UUID.generate(), DateTime.add(booted_at, -60))

    assert Orphans.recover(booted_at, []) == 1
    assert state(job) == "discarded"
  end

  test "the running server recovers what a previous boot left behind" do
    booted_at = DateTime.utc_now()
    dead = run(requested(), Ecto.UUID.generate(), DateTime.add(booted_at, -1))
    pid = start_supervised!({Orphans, booted_at: booted_at})
    _ = :sys.get_state(pid)
    assert state(dead) == "available"
  end

  test "an error nobody expected costs one sweep and never the process" do
    log =
      capture_log(fn ->
        pid = start_supervised!({Orphans, booted_at: :not_a_date})
        send(pid, :sweep)
        assert %{booted_at: :not_a_date} = :sys.get_state(pid)
      end)

    assert log =~ "Orphan jobs not checked"
  end

  test "Oban going down does not make it forget whose jobs died" do
    oban = __MODULE__.GoneOban
    start_oban(oban)
    %{uuid: uuid} = Oban.check_queue(oban, queue: :youtube)
    booted_at = DateTime.add(DateTime.utc_now(), -3600)
    orphans = start_supervised!({Orphans, booted_at: booted_at, oban: oban})
    :sys.get_state(orphans)
    job = run(requested(), uuid, DateTime.utc_now())

    stop_supervised!(oban)

    capture_log(fn ->
      send(orphans, :sweep)
      :sys.get_state(orphans)
    end)

    assert state(job) == "available"
  end

  test "a producer too busy to answer keeps its jobs, and one that dies gives them back" do
    oban = __MODULE__.Oban
    start_oban(oban)
    producer = Oban.Registry.whereis(oban, {:producer, "youtube"})
    %{uuid: uuid} = Oban.check_queue(oban, queue: :youtube)
    booted_at = DateTime.add(DateTime.utc_now(), -3600)
    orphans = start_supervised!({Orphans, booted_at: booted_at, oban: oban})
    :sys.get_state(orphans)
    job = run(requested(), uuid, DateTime.utc_now())

    # As when its query waits for a Postgres that went away.
    :sys.suspend(producer)
    send(orphans, :sweep)
    :sys.get_state(orphans, 15_000)
    assert state(job) == "executing"

    ref = Process.monitor(producer)
    Process.exit(producer, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}
    send(orphans, :sweep)
    :sys.get_state(orphans, 15_000)
    assert state(job) == "available"
  end
end
