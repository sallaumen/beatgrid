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
end)
