defmodule Beatgrid.Workers.IntegrityCheckWorkerTest do
  use Beatgrid.DataCase, async: false, oban: true

  import Beatgrid.Factory
  import Mox

  alias Beatgrid.Audio.IntegrityCheckerMock
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Rescue
  alias Beatgrid.Workers.IntegrityCheckWorker

  setup :verify_on_exit!

  setup do
    {:ok, track: insert(:track, status: :present, rel_path: "a.mp3", integrity_status: :ok)}
  end

  test "a decode timeout retries and leaves the verdict alone", %{track: track} do
    expect(IntegrityCheckerMock, :check, fn _path -> {:error, {:unchecked, :timeout}} end)

    assert {:error, {:unchecked, :timeout}} =
             perform_job(IntegrityCheckWorker, %{track_id: track.id})

    assert Tracks.get(track.id).integrity_status == :ok
  end

  test "an absent library folder says nothing about its songs", %{track: track} do
    root = Application.get_env(:beatgrid, :library_root)
    on_exit(fn -> Application.put_env(:beatgrid, :library_root, root) end)
    Application.put_env(:beatgrid, :library_root, Path.join(root, "unplugged"))
    expect(IntegrityCheckerMock, :check, fn _path -> {:error, :enoent} end)

    assert {:error, {:unchecked, :library_unavailable}} =
             perform_job(IntegrityCheckWorker, %{track_id: track.id})

    assert Tracks.get(track.id).integrity_status == :ok
  end

  test "a missing ffmpeg cancels without stamping corrupt", %{track: track} do
    expect(IntegrityCheckerMock, :check, fn _path -> {:error, {:unchecked, :tool_missing}} end)

    assert {:cancel, :tool_missing} = perform_job(IntegrityCheckWorker, %{track_id: track.id})
    assert Tracks.get(track.id).integrity_status == :ok
  end

  test "a corrupt file is flagged exactly once even when playback begins during the check", %{
    track: track
  } do
    observer = self()
    :ok = Rescue.subscribe()

    expect(IntegrityCheckerMock, :check, fn _path ->
      send(observer, {:decoding, self()})

      receive do
        :finish -> {:error, {:corrupt, "bad frame"}}
      end
    end)

    run = fn -> perform_job(IntegrityCheckWorker, %{track_id: track.id}) end
    worker = Task.async(run)
    assert_receive {:decoding, decoder}, 5_000
    :ok = QuietMode.activate()
    send(decoder, :finish)
    assert :ok = Task.await(worker)
    assert Tracks.get(track.id).integrity_status == :corrupt
    assert_receive {:integrity_checked, _}
    refute_received {:integrity_checked, _}
  end

  test "playback after a verdict has been written completes its notification once", %{
    track: track
  } do
    handler = {__MODULE__, make_ref()}
    event = [:beatgrid, :repo, :query]
    :ok = :telemetry.attach(handler, event, &__MODULE__.hold_verdict/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)
    :ok = Rescue.subscribe()
    expect(IntegrityCheckerMock, :check, fn _path -> :ok end)

    worker = Task.async(fn -> perform_job(IntegrityCheckWorker, %{track_id: track.id}) end)
    assert_receive {:verdict_written, writer}, 5_000
    :ok = QuietMode.activate()

    try do
      # Hold the update acknowledgement past a full quiet-mode polling interval.
      assert Task.yield(worker, 500) == nil
      send(writer, :acknowledge)
      assert :ok = Task.await(worker)
      assert_receive {:integrity_checked, _}
      refute_received {:integrity_checked, _}
    after
      send(writer, :acknowledge)
      QuietMode.deactivate()
    end
  end

  def hold_verdict(_event, _measurements, %{source: "tracks", query: "UPDATE" <> _}, caller) do
    send(caller, {:verdict_written, self()})

    receive do
      :acknowledge -> :ok
    after
      5_000 -> :ok
    end
  end

  def hold_verdict(_event, _measurements, _metadata, _caller), do: :ok

  test "a real verdict is stored", %{track: track} do
    expect(IntegrityCheckerMock, :check, fn _path -> {:error, {:corrupt, "bad frame"}} end)

    assert :ok = perform_job(IntegrityCheckWorker, %{track_id: track.id})
    assert Tracks.get(track.id).integrity_status == :corrupt
  end
end
