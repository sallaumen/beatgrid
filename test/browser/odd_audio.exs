# Hosted only. The generator provides signals in an external, throwaway source directory.
alias Beatgrid.{Audio, BrowserFixture, Library, Operations, Sets}
alias Beatgrid.Library.Tracks

[signals, playwright] = System.argv()
sources = signals |> Path.join("*") |> Path.wildcard() |> Enum.sort()
8 = length(sources)
originals = Map.new(sources, fn path -> {path, File.read!(path)} end)

BrowserFixture.run(fn url ->
  Mox.stub_with(Audio.Mock, Audio.Ffprobe)
  Mox.stub_with(Audio.IntegrityCheckerMock, Audio.IntegrityCheckerCli)
  Mox.stub_with(Audio.LoudnessMock, Audio.FfmpegLoudness)
  Mox.stub_with(Audio.GainApplierMock, Audio.GainApplierCli)
  Mox.stub_with(Audio.AnalyzerMock, Audio.LibrosaCli)
  Mox.stub_with(Audio.MarkerDetectorMock, Audio.MarkerDetectorCli)
  Mox.stub_with(Audio.LyricTranscriberMock, Audio.WhisperCli)
  Application.put_env(:beatgrid, Audio.WhisperCli, model: Path.join(signals, "no-model"))

  items = Enum.map(sources, &%{"source_path" => &1})
  %{imported: 8, failed: 0, skipped: 0} = Library.import_files(items, Ecto.UUID.generate())

  for queue <- [:analysis, :loudness, :analysis, :lyrics, :analysis] do
    result = Oban.drain_queue(queue: queue, with_recursion: true)
    IO.puts("#{queue} #{inspect(result)}")
    %{failure: 0} = result
    if queue == :lyrics, do: 8 = result.cancelled, else: true = result.success >= 8
  end

  tracks =
    for {path, index} <- Enum.with_index(sources, 1) do
      track = Tracks.get_by_path("_Inbox/" <> Path.basename(path))

      IO.puts(
        "SIGNAL #{index} #{track.duration_ms} ms, #{track.bpm_detected} BPM, gain #{inspect(track.gain_applied_db)}"
      )

      :ok = track.integrity_status
      true = is_number(track.bpm_detected) and is_binary(track.camelot_detected)
      true = length(track.beat_times_ms) > 5 and match?([_ | _], track.cue_points)
      true = is_number(track.loudness_lufs) and is_number(track.true_peak_dbtp)
      true = track.sample_rate_hz == if(index == 6, do: 48_000, else: 44_100)
      true = track.channels == if(index == 5, do: 1, else: 2)
      true = File.read!(path) == originals[path]
      imported = File.read!(Path.join(Library.library_root(), track.rel_path))

      if index == 3 do
        true = is_number(track.gain_applied_db) and track.gain_applied_db < 0
        true = track.original_true_peak_dbtp >= 0 and track.true_peak_dbtp < -1
        true = imported != originals[path]
        [gain] = Operations.list_by(track_id: track.id, kind: :gain)
        true = File.read!(Path.join(Library.library_root(), gain.to)) == originals[path]
      else
        true = imported == originals[path]
      end

      track
    end

  {:ok, %{failed: []}} = Library.Scanner.scan(Library.library_root())
  tracks = Enum.map(tracks, &Tracks.get(&1.id))
  {:ok, set} = Sets.create_filled("Sinais", tracks)
  ids = Enum.map(tracks, & &1.id)
  ^ids = Enum.map(Sets.tracks(set), & &1.id)

  {_, 0} =
    System.cmd(
      "node",
      [Path.join(__DIR__, "odd_audio.mjs"), url, set.id | ids],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [{"PLAYWRIGHT_MODULE", playwright}]
    )

  for track <- tracks do
    unless abs(track.duration_ms - 16_000) < 100 do
      raise "Decoded 16 seconds but the library recorded #{track.duration_ms} ms for #{track.filename}"
    end
  end
end)
