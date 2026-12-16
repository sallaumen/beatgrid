# From a worktree with its MIX_TEST_PARTITION test database prepared (see AGENTS.md):
# MIX_ENV=test mix assets.build
# MIX_ENV=test mix run --no-start test/browser/notebook_viewports.exs
# Playwright and its Chromium and WebKit binaries must be available to Node.
# BEATGRID_BROWSER=webkit checks one engine (CI installs WebKit only).
alias Beatgrid.{BrowserFixture, Factory, SetGroups, Sets}
alias BeatgridWeb.Router

BrowserFixture.run(fn url ->
  {:ok, set} = Sets.create("Ensaio de repertório")
  recording = Factory.insert(:mix)
  genre = Factory.insert(:genre_folder, key: "baiao", display_name: "Baião", dir_name: "Baião")

  for index <- 1..24 do
    track =
      Factory.insert(:track,
        tag_title: "Faixa #{index} do ensaio de repertório",
        tag_artist: "Trio do ensaio",
        genre_folder: genre.key,
        source_playlist: "youtube",
        duration_ms: 95_000,
        bpm_manual: 108.0
      )

    {:ok, _} = Sets.append_quiet(set, track)

    Factory.insert(:mix_segment,
      mix: recording,
      position: index - 1,
      start_ms: (index - 1) * 95_000,
      title: track.tag_title,
      matched_track_id: track.id
    )
  end

  {:ok, group} = SetGroups.create("Ensaio por blocos", :planner)
  {:ok, _} = SetGroups.link(group.id, set.id, 40, :planner)
  {:ok, _} = SetGroups.link(group.id, set.id, 40, :planner)

  routes =
    for %{plug: Phoenix.LiveView.Plug, path: path} <- Phoenix.Router.routes(Router),
        into: MapSet.new(),
        do: path

  for engine <- String.split(System.get_env("BEATGRID_BROWSER", "chromium webkit")) do
    {json, status} =
      System.cmd("node", [Path.join(__DIR__, "notebook_viewports.mjs")],
        env: [{"BEATGRID_URL", url}, {"BEATGRID_BROWSER", engine}]
      )

    IO.write(json)
    if status != 0, do: raise("#{engine} viewport checks failed")

    covered =
      json
      |> Jason.decode!()
      |> Map.fetch!("paths")
      |> MapSet.new(fn path ->
        Phoenix.Router.route_info(Router, "GET", URI.parse(path).path, "localhost").route
      end)

    if routes != covered,
      do:
        raise(
          "Unexpected route coverage: #{inspect(MapSet.symmetric_difference(routes, covered))}"
        )
  end
end)
