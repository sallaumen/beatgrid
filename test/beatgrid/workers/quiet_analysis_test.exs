defmodule Beatgrid.Workers.QuietAnalysisTest do
  use Beatgrid.DataCase, async: false, oban: true

  alias Beatgrid.Analysis
  alias Beatgrid.Audio.{AnalyzerMock, LoudnessMock, LyricTranscriberMock, MarkerDetectorMock}
  alias Beatgrid.Cli
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Loudness
  alias Beatgrid.Markers
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.VocalReview
  alias Beatgrid.Workers.{AnalyzeWorker, LoudnessWorker, MarkerAnalyzeWorker}

  test "playback interrupts BPM analysis and the same job can finish after the last player releases" do
    caller = self()
    track = insert(:track)
    :ok = Analysis.subscribe()
    :ok = Analysis.subscribe_track(track.id)

    expect(AnalyzerMock, :analyze, fn _path ->
      send(caller, {:analyzing, self()})

      receive do
        :finish -> {:ok, %{bpm: 90.0, key: 0, mode: 1}}
      end
    end)

    run = fn -> perform_job(AnalyzeWorker, %{"track_id" => track.id}) end
    worker = Task.async(run)
    assert_receive {:analyzing, analyzer}, 5_000
    monitor = Process.monitor(analyzer)
    :ok = QuietMode.activate()

    try do
      assert {:snooze, seconds} = Task.await(worker, 5_000)
      assert seconds > 0
      assert_receive {:DOWN, ^monitor, :process, ^analyzer, _}
      assert {:snooze, ^seconds} = run.()
      assert is_nil(Tracks.get(track.id).analyzed_at)
      refute_received {:analysis_tick}
      refute_received {:analysis_finished, _, _, _}
    after
      QuietMode.deactivate()
    end

    expect(AnalyzerMock, :analyze, fn _ -> {:ok, %{bpm: 90.0, key: 0, mode: 1}} end)
    assert :ok = run.()
    assert Tracks.get(track.id).analyzed_at
    assert_receive {:analysis_tick}
    assert_receive {:analysis_finished, _, _, :done}
  end

  test "playback interrupts a loudness scan without marking the track measured" do
    track = insert(:track)
    caller = self()
    :ok = Loudness.subscribe()

    expect(LoudnessMock, :measure, fn _path ->
      send(caller, {:measuring, self()})

      receive do
        :finish -> {:ok, %{lufs: -18.0, true_peak: -5.0}}
      end
    end)

    run = fn -> perform_job(LoudnessWorker, %{"track_id" => track.id}) end
    worker = Task.async(run)
    assert_receive {:measuring, measurement}, 5_000
    :ok = QuietMode.activate()

    try do
      assert {:ok, {:snooze, seconds}} = Task.yield(worker, 2_000)
      assert seconds > 0
      assert {:snooze, ^seconds} = run.()
      assert is_nil(Tracks.get(track.id).loudness_attempted_at)
      refute_received {:loudness_tick}
    after
      send(measurement, :finish)
      QuietMode.deactivate()
      Task.shutdown(worker)
    end

    expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -18.0, true_peak: -5.0}} end)
    assert :ok = run.()
    assert Tracks.get(track.id).loudness_lufs == -18.0
    assert_receive {:loudness_tick}
  end

  test "playback reaps the marker command and its foreground child" do
    caller = self()
    track = insert(:track)
    {:ok, track} = Tracks.add_marker(track, 2_000, "Entrada")
    :ok = Markers.subscribe()

    expect(MarkerDetectorMock, :detect, fn _path ->
      args = ["-c", ~s|/bin/sleep 60 & echo $!; wait|]
      ready = fn output, _acc -> send(caller, {:detecting, String.trim(output)}) end
      {:ok, _} = Cli.reduce_command("/bin/sh", args, 65_000, nil, ready)
      {:ok, %{intro_ms: 0, sections: []}}
    end)

    run = fn -> perform_job(MarkerAnalyzeWorker, %{"track_id" => track.id}) end
    worker = Task.async(run)
    assert_receive {:detecting, child}, 10_000
    :ok = QuietMode.activate()

    try do
      assert {:snooze, seconds} = Task.await(worker, 5_000)
      assert {:snooze, ^seconds} = run.()
      assert Tracks.get(track.id).cue_points == track.cue_points
      refute_received {:markers_tick}
      assert_process_stopped(child)
    after
      QuietMode.deactivate()
    end
  end

  defp assert_process_stopped(pid, attempts \\ 100)
  defp assert_process_stopped(_pid, 0), do: flunk("marker command left its child running")

  defp assert_process_stopped(pid, attempts) do
    case System.cmd("/bin/ps", ["-p", pid, "-o", "stat="]) do
      {"", 1} ->
        :ok

      {state, 0} ->
        unless String.starts_with?(String.trim(state), "Z") do
          Process.sleep(20)
          assert_process_stopped(pid, attempts - 1)
        end
    end
  end

  @tag :tmp_dir
  test "playback after saving a vocal preview completes the job without scheduling another attempt",
       %{tmp_dir: dir} = context do
    isolate_library_root(context)
    track = insert(:track, rel_path: "vocal.wav")
    File.write!(Path.join(dir, track.rel_path), "fixture")
    line = %{"ms" => 0, "label" => "Na pista"}
    expect(LyricTranscriberMock, :transcribe, fn _ -> {:ok, [line]} end)
    {:ok, _job} = VocalReview.enqueue(track)

    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:beatgrid, :repo, :query],
        &__MODULE__.hold_saved_preview/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    worker = Task.async(fn -> Oban.drain_queue(queue: :lyrics) end)
    assert_receive {:saved_preview, writer}, 5_000
    :ok = QuietMode.activate()

    try do
      # Keep the writer at the acknowledgement boundary for a full quiet-mode check.
      assert Task.yield(worker, 500) == nil
      send(writer, :acknowledge)
      assert %{success: 1, snoozed: 0} = Task.await(worker, 5_000)
      assert {:ready, [^line]} = VocalReview.status(track)
    after
      send(writer, :acknowledge)
      QuietMode.deactivate()
    end
  end

  def hold_saved_preview(
        _event,
        _measurements,
        %{source: "track_lyrics", query: "INSERT" <> _},
        caller
      ) do
    send(caller, {:saved_preview, self()})

    receive do
      :acknowledge -> :ok
    after
      5_000 -> :ok
    end
  end

  def hold_saved_preview(_event, _measurements, _metadata, _config), do: :ok
end
