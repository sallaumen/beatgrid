# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/genres_desk.exs
alias Beatgrid.{BrowserFixture, Factory, Organization}

BrowserFixture.run(fn url ->
  folders = [
    {"mpb", "MPB", "Música popular brasileira de autor: voz e violão na frente."},
    {"forro_in_the_light", "Forró In The Light", "Forró de baile moderno, gravação limpa."},
    {"forro_roots", "Forró Roots", "Pé de serra antigo: sanfona, zabumba e triângulo."}
  ]

  for {{key, name, description}, order} <- Enum.with_index(folders) do
    Factory.insert(:genre_folder,
      key: key,
      display_name: name,
      dir_name: name,
      description: description,
      sort_order: order
    )
  end

  for n <- 1..14 do
    Factory.insert(:track,
      genre_folder: "forro_roots",
      tag_title: "Xote do terreiro #{n}",
      tag_artist: "Trio Nordeste",
      tag_genre: if(n < 6, do: nil, else: "Forró Roots"),
      quality_issues: if(n < 3, do: [:truncated], else: if(n < 8, do: [:low_bitrate], else: []))
    )
  end

  for n <- 1..5, do: Factory.insert(:track, genre_folder: "mpb", tag_title: "Canção #{n}")

  unfiled =
    for n <- 1..24 do
      Factory.insert(:track,
        genre_folder: nil,
        tag_title: "Gravação ao vivo no festival de inverno, parte #{n}",
        tag_artist: "Marinês e sua gente",
        bpm_manual: 98.0 + n,
        camelot_manual: "8A"
      )
    end

  suggest = fn track, folder, confidence ->
    {:ok, _} =
      Organization.create_suggestion(%{
        track_id: track.id,
        from_rel_path: track.rel_path,
        to_genre_folder: folder,
        source: :claude,
        confidence: confidence
      })
  end

  for track <- Enum.take(unfiled, 3), do: suggest.(track, "forro_roots", 0.65)

  for track <- Beatgrid.Library.Tracks.list_by(genre_folder: "mpb") |> Enum.take(2),
      do: suggest.(track, "forro_in_the_light", 0.74)

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "genres_desk.mjs"), url],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if status != 0, do: raise("Genres desk checks failed with status #{status}")
end)
