# Trocar in a live booth: with deck A playing, the armed Próxima hands its seat to
# another recording and deck B is re-armed with that file.
# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/booth_swap.exs
alias Beatgrid.{BrowserFixture, Factory, Library, Sets}

BrowserFixture.run(fn url ->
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
  flawed = record.("Roendo Unha.wav", "Roendo Unha", "Trio do ensaio", ["com defeito"])
  other = record.("_Inbox/Roendo Unha.wav", "Roendo Unha", "Luiz Gonzaga", [])
  last = record.("Fecho.wav", "Fecho", "Trio do ensaio", [])

  missing =
    Factory.insert(:track,
      tag_title: "Ausente",
      norm_title: "ausente",
      integrity_status: :missing_file
    )

  {:ok, set} = Sets.create_filled("Troca na cabine", [first, flawed, last, missing])
  {:ok, _} = Sets.connect_all(set)

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "booth_swap.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [
        {"BEATGRID_FIXTURE_URL", url},
        {"BEATGRID_FIXTURE_SET", set.id},
        {"BEATGRID_FIRST_TRACK", first.id},
        {"BEATGRID_FLAWED_TRACK", flawed.id},
        {"BEATGRID_LAST_TRACK", last.id},
        {"BEATGRID_MISSING_TRACK", missing.id},
        {"BEATGRID_OTHER_TRACK", other.id}
      ]
    )

  if status != 0, do: raise("booth swap browser check failed")
end)
