# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/booth_lyrics.exs
alias Beatgrid.{BrowserFixture, Factory, Library, Repo}
alias Beatgrid.Library.TrackLyrics

BrowserFixture.run(fn url ->
  rate = 8_000
  seconds = 30

  # A quiet tone: the wave only needs a decodable file, nothing is played.
  pcm =
    for n <- 0..(rate * seconds - 1), into: <<>> do
      <<round(0.2 * :math.sin(2 * :math.pi() * 110 * n / rate) * 32_767)::signed-little-16>>
    end

  wav =
    <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
      byte_size(pcm)::little-32, pcm::binary>>

  File.write!(Path.join(Library.library_root(), "cantada.wav"), wav)

  track =
    Factory.insert(:track,
      rel_path: "cantada.wav",
      filename: "cantada.wav",
      format: :wav,
      tag_title: "Cantada",
      tag_artist: "Trio do ensaio",
      bpm_manual: 120.0,
      loudness_lufs: -9.4,
      genre_folder: "Forró Roots",
      duration_ms: seconds * 1_000
    )

  # A deck without lyrics says so in the same row, at every width.
  File.write!(Path.join(Library.library_root(), "instrumental.wav"), wav)

  plain =
    Factory.insert(:track,
      rel_path: "instrumental.wav",
      filename: "instrumental.wav",
      format: :wav,
      tag_title: "Instrumental",
      tag_artist: "Trio do ensaio",
      bpm_manual: 120.0,
      loudness_lufs: -11.2,
      genre_folder: "Forró Roots",
      duration_ms: seconds * 1_000
    )

  lines = [
    %{"ms" => 4_000, "end_ms" => 7_000, "label" => "Vem dançar comigo"},
    %{"ms" => 9_000, "end_ms" => 12_000, "label" => "Olha pro céu"},
    %{"ms" => 20_000, "end_ms" => 24_000, "voice_end_ms" => 23_200, "label" => "Luz no salão"}
  ]

  Repo.insert!(%TrackLyrics{track_id: track.id, sha256: "fixture", file: %{}, lines: lines})

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "booth_lyrics.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [
        {"BEATGRID_FIXTURE_URL", url},
        {"BEATGRID_FIXTURE_TRACK", track.id},
        {"BEATGRID_FIXTURE_PLAIN", plain.id}
      ]
    )

  if status != 0, do: raise("booth lyrics browser check failed")
end)
