# One DJ night in a real browser, the room signal recorded. BROWSER=webkit|chromium SCENE=night|late
alias Beatgrid.{Audio, BrowserFixture, Factory, Library, Sets, YouTube}

Application.ensure_all_started(:mox)
Mox.set_mox_global()

seconds = 30
tone = fn path, mid, low ->
  {_, 0} =
    System.cmd("ffmpeg", ["-v", "error", "-f", "lavfi", "-i",
      "aevalsrc=0.25*sin(2*PI*#{mid}*t)+0.15*sin(2*PI*#{low}*t):s=44100:d=#{seconds}",
      "-ac", "2", "-b:a", "192k", path])
end

BrowserFixture.run(fn url ->
  root = Library.library_root()

  tracks =
    for {name, mid, low} <- [{"Uma", 330, 55}, {"Duas", 440, 65}, {"Sumida", 660, 85}, {"Falha", 770, 95},
                             {"Pausa", 880, 105}, {"Final", 990, 115}] do
      filename = name <> ".mp3"
      path = Path.join(root, filename)
      tone.(path, mid, low)
      # The library still lists it and the disk no longer has it.
      if name == "Sumida", do: File.rm!(path)

      Factory.insert(:track, rel_path: filename, filename: filename, format: :mp3, tag_title: name,
        tag_artist: "Trio da medida", bpm_manual: 120.0, duration_ms: seconds * 1000)
    end

  {:ok, set} = Sets.create_filled("Noite medida", tracks)
  {:ok, _} = Sets.connect_all(set)
  {:ok, _} = Sets.connect(set, Enum.at(tracks, 1), %{"enabled" => true, "type" => "crossfade"})

  sample = Path.join(root, "../pedido-#{System.unique_integer([:positive])}.mp3")
  tone.(sample, 550, 75)
  request = YouTube.Link.url({:video, "requested01"})
  Mox.stub(Audio.Mock, :read_metadata, fn _ -> {:ok, %Audio.Metadata{duration_ms: seconds * 1000}} end)
  Mox.stub(Audio.IntegrityCheckerMock, :check, fn _ -> :ok end)
  Mox.stub(Audio.LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -14.0, true_peak: -2.0, lra: 5.0}} end)
  Mox.stub(Audio.AnalyzerMock, :analyze, fn _ -> {:ok, %{bpm: 120.0, key: 0, mode: 1, beats: [0, 500]}} end)
  Mox.stub(Audio.LyricTranscriberMock, :transcribe, fn _ -> {:ok, []} end)
  Mox.stub(Audio.MarkerDetectorMock, :detect, fn _ -> {:ok, %{intro_ms: 0, sections: []}} end)
  # requested01 is the night's "Pedida"; requested02 and on are songs of their own.
  asked = fn url -> url |> URI.parse() |> Map.get(:query) |> URI.decode_query() |> Map.fetch!("v") end
  title = fn "requested01" -> "Trio - Pedida"; "requested" <> n -> "Trio - Pedida #{n}" end
  Mox.stub(YouTube.DownloaderMock, :list_entries, fn url -> {:ok, [%{id: asked.(url), title: title.(asked.(url))}]} end)

  Mox.stub(YouTube.DownloaderMock, :download, fn url, dest ->
    id = asked.(url)
    file = Path.join(dest, "#{id}.mp3")
    if id == "requested01", do: File.cp!(sample, file), else: tone.(file, 400 + 7 * String.to_integer(String.slice(id, 9, 2)), 75)
    {:ok, [%{path: file, title: title.(id), url: url}]}
  end)

  queues = [:youtube, :analysis, :loudness, :lyrics]
  for queue <- queues, do: :ok = Oban.start_queue(queue: queue, limit: 1, local_only: true)

  try do
    {_, status} =
      System.cmd("node", [Path.join(__DIR__, System.fetch_env!("SCENE") <> ".mjs")], into: IO.stream(), stderr_to_stdout: true,
        env: [{"BEATGRID_FIXTURE_URL", url}, {"BEATGRID_FIXTURE_SET", set.id}, {"REQUEST_URL", request}])

    if status != 0, do: raise("scene failed")
  after
    File.rm(sample)
    for queue <- queues, do: Oban.stop_queue(queue: queue, local_only: true)
    Process.sleep(1_500)
  end
end)
