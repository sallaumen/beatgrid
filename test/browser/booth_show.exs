# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/booth_show.exs
alias Beatgrid.{BrowserFixture, Factory, Library, Sets}

BrowserFixture.run(fn url ->
  {:ok, set} = Sets.create("Ensaio dos gestos")
  rate = 12_000

  # A mono pulse at 120 BPM. The level rises at 18 s and drops at 51 s.
  pcm =
    for {seconds, level} <- [{18, 0.24}, {33, 0.48}, {45, 0.14}], into: <<>> do
      beat =
        for n <- 0..(div(rate, 2) - 1), into: <<>> do
          t = n / rate
          sample = level * (0.35 + 0.65 * :math.exp(-18 * t)) * :math.sin(2 * :math.pi() * 96 * t)
          <<round(sample * 32_767)::signed-little-16>>
        end

      :binary.copy(beat, seconds * 2)
    end

  wav =
    <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
      byte_size(pcm)::little-32, pcm::binary>>

  for {filename, points} <- [{"Salão.wav", [18_000, 51_000, 81_000]}, {"Respiro.wav", []}] do
    File.write!(Path.join(Library.library_root(), filename), wav)

    track =
      Factory.insert(:track,
        rel_path: filename,
        filename: filename,
        format: :wav,
        tag_title: Path.rootname(filename),
        tag_artist: "Trio do ensaio",
        bpm_manual: 120.0,
        duration_ms: 96_000,
        cue_points: Enum.map(points, &%{"ms" => &1, "source" => "auto", "type" => "cue"})
      )

    {:ok, _} = Sets.append_quiet(set, track)
  end

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "booth_show.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [{"BEATGRID_FIXTURE_URL", url}, {"BEATGRID_FIXTURE_SET", set.id}]
    )

  if status != 0, do: raise("Booth FX check failed with status #{status}")
end)
