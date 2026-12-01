# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/lyric_correction.exs
alias Beatgrid.{BrowserFixture, Factory, Library, Repo, VocalReview}
alias Beatgrid.Library.{FileInfo, TrackLyrics}

BrowserFixture.run(fn url ->
  rate = 8_000
  seconds = 30

  # A quiet tone: the booth only needs a decodable file, nothing is played.
  pcm =
    for n <- 0..(rate * seconds - 1), into: <<>> do
      <<round(0.2 * :math.sin(2 * :math.pi() * 110 * n / rate) * 32_767)::signed-little-16>>
    end

  wav =
    <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
      byte_size(pcm)::little-32, pcm::binary>>

  path = Path.join(Library.library_root(), "cantada.wav")
  File.write!(path, wav)

  track =
    Factory.insert(:track,
      rel_path: "cantada.wav",
      filename: "cantada.wav",
      format: :wav,
      tag_title: "Cantada",
      tag_artist: "Trio do ensaio",
      bpm_manual: 120.0,
      genre_folder: "Forró Roots",
      duration_ms: seconds * 1_000,
      analyzed_at: DateTime.utc_now(:second)
    )

  lines = [
    %{"ms" => 4_000, "end_ms" => 7_000, "label" => "Vem dançar comigo"},
    %{"ms" => 9_000, "end_ms" => 12_000, "label" => "Lua no salão"},
    %{"ms" => 20_000, "end_ms" => 24_000, "voice_end_ms" => 23_200, "label" => "Olha pro céu"}
  ]

  # The track page only lists lines heard in the file as it is on disk now.
  stat = File.stat!(path, time: :posix)
  file = %{"mtime" => stat.mtime, "inode" => stat.inode, "size" => stat.size}

  Repo.insert!(%TrackLyrics{
    track_id: track.id,
    sha256: FileInfo.sha256(path),
    file: file,
    lines: lines
  })

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "lyric_correction.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [{"BEATGRID_FIXTURE_URL", url}, {"BEATGRID_FIXTURE_TRACK", track.id}]
    )

  if status != 0, do: raise("lyric correction browser check failed")

  [_, %{"ms" => 9_000, "end_ms" => 12_000, "label" => "Luz no salão", "edited" => true}, _] =
    VocalReview.lyrics(track)
end)
