defmodule Beatgrid.AnalysisTest do
  use Beatgrid.DataCase, async: true, oban: true

  alias Beatgrid.Analysis
  alias Beatgrid.Audio.AnalyzerMock
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Workers.AnalyzeWorker

  test "analyze_track stores the detected bpm + camelot (key 9 minor → 8A)" do
    track = insert(:track, rel_path: "MPB/x.mp3")
    expect(AnalyzerMock, :analyze, fn _path -> {:ok, %{bpm: 92.5, key: 9, mode: 0}} end)

    assert {:ok, t} = Analysis.analyze_track(track)
    assert t.bpm_detected == 92.5
    assert t.camelot_detected == "8A"
    assert t.analyzed_at
    assert t.beat_times_ms == [], "analysed, and no beats were found"
  end

  test "analyze_track stores the beats the record was tracked on" do
    track = insert(:track)

    expect(AnalyzerMock, :analyze, fn _path ->
      {:ok, %{bpm: 93.96, key: 0, mode: 1, beats: [370, 1009, 1648]}}
    end)

    assert {:ok, t} = Analysis.analyze_track(track)
    assert Tracks.get(t.id).beat_times_ms == [370, 1009, 1648]
  end

  test "propagates an analyzer error and stores nothing" do
    track = insert(:track)
    expect(AnalyzerMock, :analyze, fn _path -> {:error, :boom} end)

    assert {:error, :boom} = Analysis.analyze_track(track)
    assert is_nil(Tracks.get(track.id).bpm_detected)
  end

  describe "progress/0 + enqueue_pending/0" do
    test "progress counts the present tracks analysed with their beats" do
      insert(:track,
        status: :present,
        analyzed_at: ~U[2026-01-01 00:00:00Z],
        beat_times_ms: [500]
      )

      insert(:track, status: :present, analyzed_at: ~U[2026-01-01 00:00:00Z], beat_times_ms: [])
      insert(:track, status: :present)
      insert(:track, status: :missing)

      assert %{analyzed: 2, total: 3} = Analysis.progress()
    end

    test "enqueue_pending enqueues one job per present track not yet analysed with its beats" do
      never = insert(:track, status: :present)

      insert(:track,
        status: :present,
        analyzed_at: ~U[2026-01-01 00:00:00Z],
        beat_times_ms: [500]
      )

      insert(:track, status: :missing)

      assert {:ok, 1} = Analysis.enqueue_pending()
      assert_enqueued(worker: AnalyzeWorker, args: %{track_id: never.id})
    end

    test "a track analysed before beats were stored is pending again: its tempo was a rounded step" do
      legacy =
        insert(:track,
          status: :present,
          analyzed_at: ~U[2026-01-01 00:00:00Z],
          bpm_detected: 152.0
        )

      assert is_nil(Tracks.get(legacy.id).beat_times_ms)

      assert %{analyzed: 0, total: 1} = Analysis.progress()
      assert {:ok, 1} = Analysis.enqueue_pending()
      assert_enqueued(worker: AnalyzeWorker, args: %{track_id: legacy.id})
    end
  end
end
