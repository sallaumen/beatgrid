# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/booth_set_loop.exs
alias Beatgrid.{BrowserFixture, Factory, Library, Sets}

BrowserFixture.run(fn url ->
  {:ok, set} = Sets.create("Volta ao começo")
  # WebKit plays an 8 kHz file in silence, and the platter check measures what reaches the master.
  rate = 44_100
  seconds = 12

  pcm =
    for n <- 0..(rate * seconds - 1), into: <<>> do
      <<round(0.2 * :math.sin(2 * :math.pi() * 110 * n / rate) * 32_767)::signed-little-16>>
    end

  wav =
    <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
      byte_size(pcm)::little-32, pcm::binary>>

  [first, last] =
    for name <- ["Abertura", "Fecho"] do
      filename = name <> ".wav"
      File.write!(Path.join(Library.library_root(), filename), wav)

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

  {:ok, _} = Sets.append(set, first)
  {:ok, _} = Sets.append(set, last)
  {:ok, _} = Sets.connect_all(set)

  for script <- ["booth_set_loop.mjs", "booth_platter.mjs"] do
    {_output, status} =
      System.cmd("node", [Path.join(__DIR__, script)],
        into: IO.stream(),
        stderr_to_stdout: true,
        env: [
          {"BEATGRID_FIXTURE_URL", url},
          {"BEATGRID_FIXTURE_SET", set.id},
          {"BEATGRID_FIRST_TRACK", first.id},
          {"BEATGRID_LAST_TRACK", last.id}
        ]
      )

    if status != 0, do: raise("#{script} failed")
  end
end)
