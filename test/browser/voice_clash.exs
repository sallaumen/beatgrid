# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/voice_clash.exs
alias Beatgrid.{BrowserFixture, Factory, Library, Repo, Sets}
alias Beatgrid.Library.TrackLyrics

BrowserFixture.run(fn url ->
  {:ok, set} = Sets.create("Vozes que se cruzam")
  rate = 8_000
  seconds = 30

  # A quiet tone: the decks only need decodable files; nothing is played.
  pcm =
    for n <- 0..(rate * seconds - 1), into: <<>> do
      <<round(0.2 * :math.sin(2 * :math.pi() * 110 * n / rate) * 32_767)::signed-little-16>>
    end

  wav =
    <<"RIFF", 36 + byte_size(pcm)::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
      1::little-16, rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
      byte_size(pcm)::little-32, pcm::binary>>

  [first, second, third] =
    for name <- ["Despedida", "Chegada", "Sem letra"] do
      filename = name <> ".wav"
      File.write!(Path.join(Library.library_root(), filename), wav)

      track =
        Factory.insert(:track,
          rel_path: filename,
          filename: filename,
          format: :wav,
          tag_title: name,
          tag_artist: "Trio do ensaio",
          bpm_manual: 120.0,
          duration_ms: seconds * 1_000,
          cue_points: [%{"ms" => 22_000, "type" => "outro", "source" => "auto"}]
        )

      {:ok, _} = Sets.append(set, track)
      track
    end

  lyrics = fn track, lines ->
    Repo.insert!(%TrackLyrics{track_id: track.id, sha256: "fixture", file: %{}, lines: lines})
  end

  # The first record still sings after its exit and the second sings from its first second.
  lyrics.(first, [
    %{"ms" => 22_500, "end_ms" => 27_000, "label" => "Adeus, meu bem, até outro dia"}
  ])

  lyrics.(second, [
    %{"ms" => 500, "end_ms" => 7_000, "label" => "Cheguei agora no salão"},
    %{"ms" => 23_000, "end_ms" => 26_000, "label" => "Até mais ver"}
  ])

  {:ok, _} = Sets.connect(set, second, %{"type" => "crossfade", "breather" => false})
  {:ok, _} = Sets.connect(set, third, %{"type" => "fade", "breather" => false})

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "voice_clash.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [
        {"BEATGRID_FIXTURE_URL", url},
        {"BEATGRID_FIXTURE_SET", set.id},
        {"BEATGRID_FIXTURE_CLASH", second.id},
        {"BEATGRID_FIXTURE_UNKNOWN", third.id}
      ]
    )

  if status != 0, do: raise("voice clash browser check failed")
end)
