defmodule Beatgrid.Library.PreparationTest do
  use Beatgrid.DataCase, async: false, oban: true

  alias Beatgrid.Audio.{
    AnalyzerMock,
    GainApplierMock,
    IntegrityCheckerMock,
    LoudnessMock,
    LyricTranscriberMock,
    MarkerDetectorMock
  }

  alias Beatgrid.Library.{Preparation, Tracks}
  alias Beatgrid.{Lyrics, Operations}
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Sets.EntryCue

  alias Beatgrid.Workers.{
    AnalyzeWorker,
    GainApplyWorker,
    IntegrityCheckWorker,
    LoudnessWorker,
    MarkerAnalyzeWorker,
    VocalReviewWorker
  }

  @moduletag :tmp_dir
  setup :verify_on_exit!
  setup :isolate_library_root

  @later [LoudnessWorker, GainApplyWorker, AnalyzeWorker, VocalReviewWorker, MarkerAnalyzeWorker]

  setup %{tmp_dir: root} do
    track = insert(:track, status: :present, rel_path: "_Inbox/nova.mp3", duration_ms: 90_000)
    path = Path.join(root, track.rel_path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "imported audio")
    %{track: track, path: path}
  end

  defp drain(queue), do: Oban.drain_queue(queue: queue, with_recursion: true)
  defp step(track), do: %{track_id: track.id, prepare: true}

  test "an import queues only the integrity check; the rest waits for its verdict", %{
    track: track
  } do
    assert :ok = Preparation.start(track)

    assert_enqueued(worker: IntegrityCheckWorker, args: step(track))
    for worker <- @later, do: refute_enqueued(worker: worker)
  end

  test "a quiet file is checked, corrected, measured, transcribed and only then marked", %{
    track: track,
    path: path
  } do
    :ok = QuietMode.activate()
    line = %{"ms" => 9_000, "label" => "Luz no salão"}

    expect(IntegrityCheckerMock, :check, fn ^path ->
      assert File.read!(path) == "imported audio"
      :ok
    end)

    # The import measurement, then the gain writer's own before and after.
    expect(LoudnessMock, :measure, 2, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 5.0}} end)

    expect(GainApplierMock, :apply, fn stage, 6.0 -> File.write!(stage, "corrected audio") end)
    expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -14.0, true_peak: -2.0, lra: 5.0}} end)

    expect(AnalyzerMock, :analyze, fn ^path ->
      assert File.read!(path) == "corrected audio"
      {:ok, %{bpm: 90.0, key: 0, mode: 1}}
    end)

    # The transcript is keyed on the file's bytes: it must hear the corrected file.
    expect(LyricTranscriberMock, :transcribe, fn ^path ->
      assert File.read!(path) == "corrected audio"
      {:ok, [line]}
    end)

    expect(MarkerDetectorMock, :detect, fn ^path ->
      assert Lyrics.lines(track.id) == [line]
      {:ok, %{intro_ms: 1_000, outro_ms: 80_000, beat_ms: 500, bpm: 90.0, sections: []}}
    end)

    assert :ok = Preparation.start(track)
    assert %{success: 1} = drain(:analysis)
    assert %{success: 2} = drain(:loudness)
    assert %{success: 1} = drain(:analysis)
    assert %{success: 1} = drain(:lyrics)
    assert %{success: 1} = drain(:analysis)
    for queue <- [:analysis, :loudness, :lyrics], do: assert(%{success: 0} = drain(queue))

    ready = Tracks.get(track.id)
    assert ready.integrity_status == :ok
    assert ready.loudness_lufs == -14.0
    assert ready.gain_applied_db == 6.0
    assert ready.bpm_detected == 90.0
    assert Enum.any?(ready.cue_points, &(&1["ms"] == 1_000))

    assert [gain] = Operations.list_by(track_id: track.id, kind: :gain)
    assert File.read!(Path.join(Beatgrid.Library.library_root(), gain.to)) == "imported audio"
  end

  test "YouTube preparation stores the safe head separately from a change after voice", %{
    track: track,
    path: path
  } do
    track
    |> Ecto.Changeset.change(source_playlist: "youtube", content_sha256: "take")
    |> Repo.update!()

    expect(IntegrityCheckerMock, :check, fn ^path -> :ok end)

    expect(LoudnessMock, :measure, fn ^path ->
      {:ok, %{lufs: -14.0, true_peak: -3.0, lra: 5.0}}
    end)

    expect(AnalyzerMock, :analyze, fn ^path -> {:ok, %{bpm: 90.0, key: 0, mode: 1}} end)

    expect(LyricTranscriberMock, :transcribe, fn ^path ->
      {:ok, [%{"ms" => 4300, "label" => "Teste"}]}
    end)

    expect(MarkerDetectorMock, :detect, fn ^path ->
      {:ok, %{opening: %{"ms" => 9795, "silence_ms" => 4098, "reason" => "change"}}}
    end)

    assert :ok = Preparation.start(track)

    for queue <- [:analysis, :loudness, :analysis, :lyrics, :analysis],
        do: assert(%{success: 1} = drain(queue))

    ready = Tracks.get(track.id)

    assert %{start_ms: 4098, suggested_ms: 9795, reason: :voice} =
             EntryCue.opening_info(ready)

    assert EntryCue.opening_ms(ready) == 4098
    assert File.read!(path) == "imported audio"
  end

  test "a corrupt file stops there", %{track: track} do
    expect(IntegrityCheckerMock, :check, fn _ -> {:error, {:corrupt, "bad frame"}} end)

    assert :ok = perform_job(IntegrityCheckWorker, step(track))

    assert Tracks.get(track.id).integrity_status == :corrupt
    for worker <- @later, do: refute_enqueued(worker: worker)
  end

  test "a file the checker could not judge is still prepared", %{track: track} do
    expect(IntegrityCheckerMock, :check, fn _ -> {:error, {:unchecked, :tool_missing}} end)

    assert {:cancel, :tool_missing} = perform_job(IntegrityCheckWorker, step(track))
    assert_enqueued(worker: LoudnessWorker, args: step(track))
  end

  test "a file already within tolerance is never handed to the gain writer", %{track: track} do
    expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -14.4, true_peak: -3.0, lra: 5.0}} end)

    assert :ok = perform_job(LoudnessWorker, step(track))

    refute_enqueued(worker: GainApplyWorker)
    assert_enqueued(worker: AnalyzeWorker, args: step(track))
  end

  test "a gain the tool cannot apply leaves the file alone and the chain moving", %{track: track} do
    expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 5.0}} end)
    expect(GainApplierMock, :apply, fn _stage, _gain -> {:error, :unsupported_format} end)

    assert {:cancel, :unsupported_format} =
             perform_job(GainApplyWorker, Map.put(step(track), :batch_id, Ecto.UUID.generate()))

    assert_enqueued(worker: AnalyzeWorker, args: step(track))
  end

  test "a failing step holds the chain until its last attempt", %{track: track} do
    stub(AnalyzerMock, :analyze, fn _ -> {:error, :librosa_crashed} end)

    assert {:error, :librosa_crashed} = perform_job(AnalyzeWorker, step(track), attempt: 1)
    refute_enqueued(worker: VocalReviewWorker)

    assert {:error, :librosa_crashed} = perform_job(AnalyzeWorker, step(track), attempt: 2)
    assert_enqueued(worker: VocalReviewWorker, args: step(track))
  end

  test "a new import starts and advances during playback", %{track: track} do
    :ok = QuietMode.activate()

    try do
      expect(IntegrityCheckerMock, :check, fn _ -> :ok end)
      assert :ok = perform_job(IntegrityCheckWorker, step(track))
      assert_enqueued(worker: LoudnessWorker, args: step(track))
    after
      QuietMode.deactivate()
    end
  end

  test "a vanished file ends the preparation", %{track: track, path: path} do
    File.rm!(path)
    expect(AnalyzerMock, :analyze, fn _ -> {:error, :enoent} end)

    assert {:cancel, :file_missing} = perform_job(AnalyzeWorker, step(track))
    refute_enqueued(worker: VocalReviewWorker)
  end

  test "Manutenção's own jobs never start a chain", %{track: track} do
    expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 5.0}} end)

    assert :ok = perform_job(LoudnessWorker, %{track_id: track.id})

    refute_enqueued(worker: GainApplyWorker)
    refute_enqueued(worker: AnalyzeWorker)
  end

  defp next_job(queue) do
    Repo.one(
      from j in Oban.Job,
        where: j.queue == ^queue and j.state == "available",
        order_by: [asc: j.priority, asc: j.scheduled_at, asc: j.id],
        limit: 1
    )
  end

  # Oban's own fetch order; the sweep's jobs are the older ones.
  test "a song that just arrived is prepared ahead of a whole-library sweep", %{track: track} do
    others = insert_list(3, :track)

    for {worker, queue} <- [
          {IntegrityCheckWorker, "analysis"},
          {LoudnessWorker, "loudness"},
          {VocalReviewWorker, "lyrics"}
        ] do
      for other <- others, do: {:ok, _} = worker.enqueue(other.id)
      {:ok, _} = worker.enqueue(track.id, prepare: true)
      assert next_job(queue).args["track_id"] == track.id
    end
  end

  test "a sweep's job that takes the preparation takes its place in the queue too", %{
    track: track
  } do
    for id <- [insert(:track).id, track.id], do: {:ok, _} = VocalReviewWorker.enqueue(id)
    {:ok, _} = VocalReviewWorker.enqueue(track.id, prepare: true)
    # A sweep started later neither strips it nor sends it back.
    {:ok, _} = VocalReviewWorker.enqueue(track.id)

    assert %{args: %{"track_id" => id, "prepare" => true}} = next_job("lyrics")
    assert id == track.id
  end

  test "a step that finds the sweep's job already running still hands over", %{track: track} do
    {:ok, sweep} = AnalyzeWorker.enqueue(track.id)
    running = Oban.Job |> Repo.get!(sweep.id) |> Ecto.Changeset.change(state: "executing")
    running = Repo.update!(running)
    {:ok, %{conflict?: true}} = AnalyzeWorker.enqueue(track.id, prepare: true)

    expect(AnalyzerMock, :analyze, fn _ -> {:ok, %{bpm: 90.0, key: 0, mode: 1}} end)
    assert :ok = AnalyzeWorker.perform(running)
    assert_enqueued(worker: VocalReviewWorker, args: step(track))
  end

  test "a step already waiting from a Manutenção sweep carries the preparation on", %{
    track: track
  } do
    {:ok, waiting} = LoudnessWorker.enqueue(track.id)
    {:ok, _same} = LoudnessWorker.enqueue(track.id, prepare: true)
    # A later sweep must not strip it again.
    {:ok, _same} = LoudnessWorker.enqueue(track.id)

    assert [%{id: id, args: %{"prepare" => true}}] = all_enqueued(worker: LoudnessWorker)
    assert id == waiting.id
  end
end
