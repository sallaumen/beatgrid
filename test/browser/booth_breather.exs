# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/booth_breather.exs
alias Beatgrid.{BrowserFixture, Factory, Library, Repo, Sets}
alias Beatgrid.Library.TrackLyrics

BrowserFixture.run(fn url ->
  {:ok, set} = Sets.create("Respiro com voz")
  rate = 8_000
  seconds = 30

  # A quiet tone: the decks only need decodable files; the master stays at zero.
  pcm =
    for n <- 0..(rate * seconds - 1), into: <<>> do
      <<round(0.2 * :math.sin(2 * :math.pi() * 110 * n / rate) * 32_767)::signed-little-16>>
    end

  wav =
    <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
      byte_size(pcm)::little-32, pcm::binary>>

  [first, second] =
    for name <- ["Despedida", "Próxima"] do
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

  # The voice stops at 20 s and never returns: the last 10 s are instrumental,
  # so the breather's own echo (the last 4 s) would miss it.
  lines = [
    %{
      "ms" => 4_000,
      "end_ms" => 7_000,
      "voice_end_ms" => 6_900,
      "gap_ms" => 9_100,
      "label" => "Vem dançar"
    },
    %{"ms" => 16_000, "end_ms" => 19_800, "voice_end_ms" => 20_000, "label" => "Até a próxima"}
  ]

  Repo.insert!(%TrackLyrics{track_id: first.id, sha256: "fixture", file: %{}, lines: lines})

  {:ok, _} = Sets.append(set, first)
  {:ok, _} = Sets.append(set, second)
  # A boundary lives on the entry it leads into: the breather belongs to the second record.
  {:ok, _} = Sets.connect(set, second, %{"type" => "echo", "breather" => true})

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "booth_breather.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [{"BEATGRID_FIXTURE_URL", url}, {"BEATGRID_FIXTURE_SET", set.id}]
    )

  if status != 0, do: raise("booth breather browser check failed")
end)
