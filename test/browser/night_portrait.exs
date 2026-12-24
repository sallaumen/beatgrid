# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/night_portrait.exs
alias Beatgrid.{Audio, BrowserFixture, Factory, Library, Sets}

Application.ensure_all_started(:mox)
Mox.set_mox_global()
Mox.stub_with(Audio.WaveformMock, Audio.FfmpegWaveform)

BrowserFixture.run(fn url ->
  tracks =
    for n <- 1..5 do
      file = "faixa-#{n}.mp3"

      if n != 4 do
        {_, 0} =
          System.cmd(
            "ffmpeg",
            ~w(-loglevel error -f lavfi -i sine=frequency=#{100 * n}:duration=30 -q:a 9) ++
              [Path.join(Library.library_root(), file)]
          )
      end

      Factory.insert(:track,
        rel_path: file,
        filename: file,
        tag_title: "Xote do ensaio #{n}",
        tag_artist: "Trio do ensaio",
        duration_ms: 30_000,
        bpm_manual: 90.0 + n,
        camelot_manual: "#{n}A",
        integrity_status: if(n == 4, do: :missing_file, else: :ok)
      )
    end

  {:ok, set} = Sets.create_filled("Baile de São João", tracks)

  {_, status} =
    System.cmd("node", [Path.join(__DIR__, "night_portrait.mjs"), url, set.id],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if status != 0, do: raise("Night portrait checks failed with status #{status}")
end)
