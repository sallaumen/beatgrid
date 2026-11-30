# MIX_ENV=test mix run --no-start test/browser/review_batch.exs
alias Beatgrid.{BrowserFixture, Factory, Organization}
alias Beatgrid.Library.NameSync

BrowserFixture.run(fn url ->
  Factory.insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")

  track =
    Factory.insert(:track,
      filename: "coletânea 01.mp3",
      rel_path: "Acervo/Gravações do sertão/coletânea 01.mp3",
      tag_title: "Rosa do terreiro",
      tag_artist: "Trio do Vale",
      soundcharts_song:
        Factory.build(:soundcharts_song, credit_name: "Trio do Vale", name: "Rosa do terreiro"),
      sc_match_confidence: :high
    )

  {:ok, _} = NameSync.propose()
  [rename] = NameSync.list_by(status: :pending)

  {:ok, move} =
    Organization.create_suggestion(%{
      track_id: track.id,
      from_rel_path: track.rel_path,
      to_genre_folder: "mpb",
      source: :claude,
      confidence: 0.9
    })

  {_, status} =
    System.cmd("node", [Path.join(__DIR__, "review_batch.mjs"), url, rename.id, move.id],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if status != 0, do: raise("Review batch journey failed with status #{status}")
  true = NameSync.get(rename.id).status == :pending

  true =
    Enum.any?(
      Beatgrid.Review.queue_classifications(),
      &(&1.id == move.id and &1.status == :pending)
    )
end)
