# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/booth_reserve.exs
alias Beatgrid.{BrowserFixture, Factory, Library, Sets}

BrowserFixture.run(fn url ->
  {:ok, set} = Sets.create("Sem servidor")
  rate = 8_000
  seconds = 12

  # A quiet tone: the decks only need decodable files; the master stays at zero.
  pcm =
    for n <- 0..(rate * seconds - 1), into: <<>> do
      <<round(0.2 * :math.sin(2 * :math.pi() * 110 * n / rate) * 32_767)::signed-little-16>>
    end

  wav =
    <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
      byte_size(pcm)::little-32, pcm::binary>>

  tracks =
    for name <- ["Primeira", "Segunda", "Terceira", "Quebrada", "Quarta"] do
      filename = name <> ".wav"
      # The browser gets this one whole and cannot open it. It comes up with no server to skip it.
      audio = if name == "Quebrada", do: "not audio", else: wav
      File.write!(Path.join(Library.library_root(), filename), audio)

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

  for track <- tracks, do: {:ok, _} = Sets.append(set, track)
  {:ok, _} = Sets.connect_all(set)
  playable = Enum.reject(tracks, &(&1.tag_title == "Quebrada"))

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "booth_reserve.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [
        {"BEATGRID_FIXTURE_URL", url},
        {"BEATGRID_FIXTURE_SET", set.id},
        {"BEATGRID_TRACKS", Enum.map_join(playable, ",", & &1.id)}
      ]
    )

  if status != 0, do: raise("booth reserve browser check failed")
end)
