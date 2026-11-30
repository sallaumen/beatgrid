# MIX_ENV=test mix run --no-start test/browser/library_batch_move.exs
alias Beatgrid.{BrowserFixture, Factory}

BrowserFixture.run(fn url ->
  for {key, label} <- [{"forro", "Forró de raiz"}, {"baiao", "Baião"}] do
    Factory.insert(:genre_folder, key: key, display_name: label, dir_name: label)
  end

  for title <- ["Xote do terreiro", "Feira de mangaio"] do
    Factory.insert(:track, tag_title: title, tag_artist: "Trio Nordeste")
  end

  {_, status} =
    System.cmd("node", [Path.join(__DIR__, "library_batch_move.mjs"), url],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if status != 0, do: raise("Library batch move scenario failed with status #{status}")
end)
