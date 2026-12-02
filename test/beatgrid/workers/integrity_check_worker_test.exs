defmodule Beatgrid.Workers.IntegrityCheckWorkerTest do
  use Beatgrid.DataCase, async: false, oban: true

  import Beatgrid.Factory
  import Mox

  alias Beatgrid.Audio.IntegrityCheckerMock
  alias Beatgrid.Library.Tracks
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

  test "a missing ffmpeg cancels without stamping corrupt", %{track: track} do
    expect(IntegrityCheckerMock, :check, fn _path -> {:error, {:unchecked, :tool_missing}} end)

    assert {:cancel, :tool_missing} = perform_job(IntegrityCheckWorker, %{track_id: track.id})
    assert Tracks.get(track.id).integrity_status == :ok
  end

  test "a real verdict is stored", %{track: track} do
    expect(IntegrityCheckerMock, :check, fn _path -> {:error, {:corrupt, "bad frame"}} end)

    assert :ok = perform_job(IntegrityCheckWorker, %{track_id: track.id})
    assert Tracks.get(track.id).integrity_status == :corrupt
  end
end
