# The booth's layout at the DJ's two screens: a 14" MacBook and a 3440 ultrawide.
# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/booth_columns.exs
alias Beatgrid.{BrowserFixture, Factory, Library, Repo}
alias Beatgrid.Library.TrackLyrics

BrowserFixture.run(fn url ->
  # Exercise short seeks with music-rate PCM. At 8 kHz Linux WebKit can
  # advance by 1.28 s in one block and stall after a sub-second cue seek.
  rate = 44_100
  seconds = 30

  # A quiet tone for the waveform and the muted transport check.
  pcm =
    for n <- 0..(rate * seconds - 1), into: <<>> do
      <<round(0.2 * :math.sin(2 * :math.pi() * 110 * n / rate) * 32_767)::signed-little-16>>
    end

  wav =
    <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
      byte_size(pcm)::little-32, pcm::binary>>

  File.write!(Path.join(Library.library_root(), "cantada.wav"), wav)
  File.write!(Path.join(Library.library_root(), "resposta.wav"), wav)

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

  Repo.insert!(%TrackLyrics{track_id: track.id, sha256: "fixture", file: %{}, lines: lines})

  other =
    Factory.insert(:track,
      rel_path: "resposta.wav",
      filename: "resposta.wav",
      format: :wav,
      tag_title: "Resposta do salão",
      tag_artist: "Conjunto da noite",
      bpm_manual: 118.0,
      duration_ms: seconds * 1_000
    )

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "booth_columns.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [
        {"BEATGRID_FIXTURE_URL", url},
        {"BEATGRID_FIXTURE_TRACK", track.id},
        {"BEATGRID_FIXTURE_OTHER", other.id}
      ]
    )

  if status != 0, do: raise("booth columns browser check failed")
end)
