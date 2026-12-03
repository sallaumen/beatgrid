# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/lyric_correction.exs
import ExUnit.Assertions
alias Beatgrid.{BrowserFixture, Factory, Library, Lyrics, Repo}
alias Beatgrid.Library.{FileInfo, TrackLyrics}

BrowserFixture.run(fn url ->
  rate = 8_000
  seconds = 30

  # A decodable fixture for both decks. The browser mutes the hardware output.
  pcm =
    for n <- 0..(rate * seconds - 1), into: <<>> do
      <<round(0.2 * :math.sin(2 * :math.pi() * 110 * n / rate) * 32_767)::signed-little-16>>
    end

  wav =
    <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
      byte_size(pcm)::little-32, pcm::binary>>

  insert_track = fn filename, title, lines ->
    path = Path.join(Library.library_root(), filename)
    File.write!(path, wav)

    track =
      Factory.insert(:track,
        rel_path: filename,
        filename: filename,
        format: :wav,
        tag_title: title,
        tag_artist: "Trio do ensaio",
        bpm_manual: 120.0,
        genre_folder: "Forró Roots",
        duration_ms: seconds * 1_000,
        analyzed_at: DateTime.utc_now(:second)
      )

    stat = File.stat!(path, time: :posix)

    Repo.insert!(%TrackLyrics{
      track_id: track.id,
      sha256: FileInfo.sha256(path),
      file: %{"mtime" => stat.mtime, "inode" => stat.inode, "size" => stat.size},
      lines: lines
    })

    track
  end

  chorus = "Costura a garoa de cobre"
  first = %{"ms" => 4_000, "end_ms" => 9_000, "label" => chorus}
  second = %{"ms" => 9_000, "end_ms" => 12_000, "voice_end_ms" => 11_700, "label" => chorus}
  last = %{"ms" => 20_000, "end_ms" => 24_000, "label" => "Dobra o mapa de feltro"}
  track = insert_track.("cantada.wav", "Cantada", [first, second, last])
  control = insert_track.("controle.wav", "Controle", [second])

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "lyric_correction.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [
        {"BEATGRID_FIXTURE_URL", url},
        {"BEATGRID_FIXTURE_TRACK", track.id},
        {"BEATGRID_FIXTURE_CONTROL", control.id}
      ]
    )

  if status != 0, do: raise("lyric correction browser check failed")

  corrected =
    Map.merge(second, %{
      "label" => "Costura a coroa de cobre",
      "heard" => chorus,
      "edited" => true
    })

  assert Lyrics.lines(track.id) == [first, corrected, last]
  assert Lyrics.lines(control.id) == [second]
end)
