defmodule Beatgrid.Workers.AnalysisProgressTest do
  use Beatgrid.DataCase, async: false, oban: true

  alias Beatgrid.Analysis
  alias Beatgrid.Audio.{AnalyzerMock, MarkerDetectorMock}
  alias Beatgrid.Markers
  alias Beatgrid.Workers.{AnalyzeWorker, MarkerAnalyzeWorker}

  test "retryable analysis attempts only publish progress when the retry saves its results" do
    track = insert(:track, status: :present)
    :ok = Analysis.subscribe()
    :ok = Analysis.subscribe_track(track.id)
    :ok = Markers.subscribe()
    {:ok, %{id: bpm_job}} = AnalyzeWorker.enqueue(track.id)
    {:ok, %{id: marker_job}} = MarkerAnalyzeWorker.enqueue(track.id)

    expect(AnalyzerMock, :analyze, fn _ -> {:error, :timeout} end)
    expect(MarkerDetectorMock, :detect, fn _ -> {:error, :timeout} end)

    assert %{failure: 2} = Oban.drain_queue(queue: :analysis)

    for id <- [bpm_job, marker_job] do
      assert %{state: "retryable", attempt: 1, max_attempts: 2} = Repo.get!(Oban.Job, id)
    end

    assert %{analyzed: 0} = Analysis.progress()
    assert %{mapped: 0} = Markers.progress()
    refute_received {:analysis_finished, _, _, _}
    refute_received {:markers_tick}
    refute_received {:analysis_tick}

    expect(AnalyzerMock, :analyze, fn _ -> {:ok, %{bpm: 92.0, key: 9, mode: 0}} end)
    expect(MarkerDetectorMock, :detect, fn _ -> {:ok, %{intro_ms: 1000, sections: []}} end)

    assert %{success: 2} = Oban.drain_queue(queue: :analysis, with_scheduled: true)
    assert %{analyzed: 1} = Analysis.progress()
    assert %{mapped: 1} = Markers.progress()
    assert_received {:analysis_finished, _, ^bpm_job, :done}
    assert_received {:analysis_tick}
    assert_received {:markers_tick}
    refute_received {:analysis_tick}
    refute_received {:markers_tick}
  end
end
