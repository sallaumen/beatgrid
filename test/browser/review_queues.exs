# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/review_queues.exs
alias Beatgrid.{BrowserFixture, Dedup, Factory, Organization}

BrowserFixture.run(fn url ->
  walk = fn phase ->
    {_output, status} =
      System.cmd("node", [Path.join(__DIR__, "review_queues.mjs"), phase],
        into: IO.stream(),
        stderr_to_stdout: true,
        env: [{"BEATGRID_FIXTURE_URL", url}]
      )

    if status != 0, do: raise("Queue checks failed in #{phase} with status #{status}")
  end

  walk.("empty")

  Factory.insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")

  for bitrate <- [128, 320] do
    track =
      Factory.insert(:track,
        rel_path:
          if(bitrate == 128,
            do: "_Inbox/Sina.mp3",
            else:
              "Acervo/Gravações ao vivo/Coletânea de festivais e apresentações especiais/Trio do Vale e convidados/Sina (gravação integral e restaurada).mp3"
          ),
        tag_title: "Sina",
        tag_artist: "Djavan",
        personal_note:
          if(bitrate == 128,
            do: "Conferir a abertura e a fala antes do refrão nesta versão da apresentação."
          ),
        content_sha256: "duplicate-fixture",
        bitrate_kbps: bitrate
      )

    {:ok, _} =
      Organization.create_suggestion(%{
        track_id: track.id,
        from_rel_path: track.rel_path,
        to_genre_folder: "mpb",
        source: :claude,
        confidence: 0.9
      })
  end

  {:ok, _} = Dedup.detect()
  [group] = Dedup.list_pending()
  walk.("populated")
  [%{id: group_id}] = Dedup.list_pending()
  true = group.id == group_id

  for {title, size} <- [{"Flor do sertão", 4}, {"Luar do terreiro", 6}], i <- 1..size do
    filename = "#{title} · gravação #{i}.mp3"

    Factory.insert(:track,
      filename: filename,
      rel_path: "Acervo/Gravações ao vivo/Festivais de sanfona/Volume #{i}/#{filename}",
      tag_artist: "Trio do Vale",
      tag_title: title,
      norm_artist: "trio do vale",
      norm_title: String.downcase(title),
      duration_ms: 185_000 + i * 1_000,
      bitrate_kbps: 96 + 32 * i
    )
  end

  {:ok, %{fuzzy: 2}} = Dedup.detect()
  walk.("comparison")
end)
