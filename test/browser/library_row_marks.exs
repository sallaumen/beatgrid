# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/library_row_marks.exs
alias Beatgrid.{BrowserFixture, Factory}

BrowserFixture.run(fn url ->
  Factory.insert(:genre_folder, key: "forro", display_name: "Forró de raiz", dir_name: "Forró")

  for {title, artist, n} <- [
        {"Xote do terreiro", "Trio Nordeste", 1},
        {"Feira de mangaio", "Trio Nordeste", 2},
        {"Pagode russo com um título comprido para medir a linha", "Trio Nordeste", 3},
        {"Sem dono", nil, 4}
      ] do
    Factory.insert(:track,
      tag_title: title,
      tag_artist: artist,
      norm_artist: artist && "trio nordeste",
      norm_title: String.downcase(title),
      genre_folder: if(n < 3, do: "forro"),
      duration_ms: 180_000 + n * 1_000,
      tags: if(n == 2, do: ["com defeito"], else: []),
      gold_status: if(n == 1, do: :candidate),
      source_playlist: if(n == 1, do: "youtube")
    )
  end

  {_, status} =
    System.cmd("node", [Path.join(__DIR__, "library_row_marks.mjs"), url],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if status != 0, do: raise("Library row marks scenario failed with status #{status}")
end)
