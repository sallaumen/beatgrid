# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/booth_placar.exs
alias Beatgrid.{BrowserFixture, Factory, Library, Repo}
alias Beatgrid.Library.TrackLyrics

BrowserFixture.run(fn url ->
  # 6 kHz keeps each 40 s record at 480 kB. At 8 kHz (640 kB) Linux WebKit stalled the
  # download at canplay in about 1 CI run in 25, and PLAY then held the clock at 0 s.
  rate = 6_000
  seconds = 40

  # A kick on every beat at 120 BPM over a quiet bed, so a transition has a program to
  # measure. The second record is mastered 18 dB quieter: cutting into it is a level drop
  # whatever the phase. Nothing is heard: the browser check keeps the graph off the speakers.
  wav = fn gain ->
    pcm =
      for n <- 0..(rate * seconds - 1), into: <<>> do
        t = n / rate
        beat = t - Float.floor(t * 2) / 2
        bed = 0.035 * :math.sin(2 * :math.pi() * 150 * t)
        kick = 0.52 * :math.exp(-beat * 22) * :math.sin(2 * :math.pi() * 110 * beat)
        <<round((bed + kick) * gain * 32_767)::signed-little-16>>
      end

    <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
      byte_size(pcm)::little-32, pcm::binary>>
  end

  [sung, next] =
    for {name, gain} <- [{"Cantada", 1.0}, {"Seguinte", 0.125}] do
      filename = name <> ".wav"
      File.write!(Path.join(Library.library_root(), filename), wav.(gain))

      Factory.insert(:track,
        rel_path: filename,
        filename: filename,
        format: :wav,
        tag_title: name,
        tag_artist: "Trio do ensaio",
        bpm_manual: 120.0,
        duration_ms: seconds * 1_000
      )
    end

  # Refined like the server does: where the voice stops and how long it rests.
  lines = [
    %{
      "ms" => 4_000,
      "end_ms" => 7_000,
      "voice_end_ms" => 6_900,
      "gap_ms" => 2_000,
      "label" => "Vem dançar comigo"
    },
    %{
      "ms" => 9_000,
      "end_ms" => 12_000,
      "voice_end_ms" => 11_800,
      "gap_ms" => 8_200,
      "label" => "Olha pro céu"
    },
    %{
      "ms" => 20_000,
      "end_ms" => 24_000,
      "voice_end_ms" => 23_800,
      "gap_ms" => 4_000,
      "label" => "Luz no salão"
    }
  ]

  Repo.insert!(%TrackLyrics{track_id: sung.id, sha256: "fixture", file: %{}, lines: lines})

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "booth_placar.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [
        {"BEATGRID_FIXTURE_URL", url},
        {"BEATGRID_FIXTURE_TRACK", sung.id},
        {"BEATGRID_FIXTURE_NEXT", next.id}
      ]
    )

  if status != 0, do: raise("booth placar browser check failed")
end)
