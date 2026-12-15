# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/booth_lyric_search.exs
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
      duration_ms: seconds * 1_000
    )

  # A title hit beside the lyric hit: only the sung one explains itself with a line.
  Factory.insert(:track,
    rel_path: "Xote/olha-pro-ceu.wav",
    filename: "olha-pro-ceu.wav",
    format: :wav,
    tag_title: "Olha pro céu",
    norm_title: "olha pro ceu",
    tag_artist: "Sanfona do ensaio",
    bpm_manual: 96.0,
    duration_ms: 200_000
  )

  lines = [
    %{"ms" => 4_000, "end_ms" => 7_000, "label" => "Vem dançar comigo"},
    %{
      "ms" => 9_000,
      "end_ms" => 12_000,
      "label" => "Olha, pro céu, meu amor, vê como ele está lindo"
    },
    %{"ms" => 20_000, "end_ms" => 24_000, "label" => "Olha pro céu"},
    %{"ms" => 25_000, "label" => "Na rua azul"}
  ]

  Repo.insert!(%TrackLyrics{track_id: track.id, sha256: "fixture", file: %{}, lines: lines})

  # Both recordings match a second query, each with a different cue.
  File.write!(Path.join(Library.library_root(), "outra.wav"), wav)

  other =
    Factory.insert(:track,
      rel_path: "outra.wav",
      filename: "outra.wav",
      format: :wav,
      tag_title: "Outra",
      tag_artist: "Trio do ensaio",
      bpm_manual: 120.0,
      duration_ms: seconds * 1_000
    )

  Repo.insert!(%TrackLyrics{
    track_id: other.id,
    sha256: "fixture",
    file: %{},
    lines: [
      %{"ms" => 14_000, "end_ms" => 17_000, "label" => "Vem dançar comigo"},
      %{"ms" => 26_000, "label" => "Na rua azul"}
    ]
  })

  # Put two verses across the 50-track page boundary.
  for n <- 1..49 do
    Factory.insert(:track, tag_title: "Na rua azul #{n}", norm_artist: "banda")
  end

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "booth_lyric_search.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [{"BEATGRID_FIXTURE_URL", url}, {"BEATGRID_FIXTURE_TRACK", track.id}]
    )

  if status != 0, do: raise("booth lyric search browser check failed")
end)
