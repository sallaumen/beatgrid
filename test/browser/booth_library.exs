alias Beatgrid.{BrowserFixture, Factory, Library, Sets}

BrowserFixture.run(fn url ->
  # Match booth_placar's 480 kB fixture. Linux WebKit stalled the larger
  # response at canplay with a live AudioContext and a stationary media clock.
  rate = 6_000
  seconds = 40

  # Measure this tone at the receiver and master before the muted hardware output.
  pcm =
    for n <- 0..(rate * seconds - 1), into: <<>> do
      <<round(0.2 * :math.sin(2 * :math.pi() * 110 * n / rate) * 32_767)::signed-little-16>>
    end

  wav =
    <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
      byte_size(pcm)::little-32, pcm::binary>>

  record = fn file, title, artist, tags ->
    path = Path.join(Library.library_root(), file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, wav)

    Factory.insert(:track,
      rel_path: file,
      filename: Path.basename(file),
      format: :wav,
      tag_title: title,
      tag_artist: artist,
      norm_title: String.downcase(title),
      norm_artist: String.downcase(artist),
      tags: tags,
      bpm_manual: 120.0,
      duration_ms: seconds * 1_000
    )
  end

  first = record.("Abertura.wav", "Abertura", "Trio do ensaio", [])
  last = record.("Fecho.wav", "Fecho", "Trio do ensaio", [])
  {:ok, set} = Sets.create_filled("Baile de teste", [first, last])
  {:ok, _} = Sets.connect_all(set)

  for n <- 1..202 do
    artist = Enum.at(["Banda da Feira", "Trio da Serra", "Duo do Sertão"], rem(n, 3))

    title =
      Enum.at(
        ["No caminho de casa", "Chuva no terreiro", "Xote do mercado", "Baile da estação"],
        rem(n, 4)
      ) <> " #{n}"

    Factory.insert(:track,
      tag_title: title,
      norm_title: String.downcase(title),
      tag_artist: artist,
      norm_artist: String.downcase(artist),
      status: :present,
      duration_ms: 1000 * (480 + n),
      bpm_manual: 90.0 + rem(n, 51),
      rating: rem(n, 11),
      camelot_manual: "8A"
    )
  end

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "booth_library.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [
        {"BEATGRID_FIXTURE_URL", url},
        {"BEATGRID_FIXTURE_SET", set.id},
        {"BEATGRID_FIRST_TRACK", first.id}
      ]
    )

  if status != 0, do: raise("booth library browser check failed")
end)
