# MIX_ENV=test mix run --no-start test/browser/set_running_order_focus.exs
alias Beatgrid.{BrowserFixture, Factory, Sets}

BrowserFixture.run(fn url ->
  opening = Factory.insert(:track, tag_title: "Abertura do baile")
  closing = Factory.insert(:track, tag_title: "Último xote")

  sets =
    for engine <- ~w(chromium webkit), focus <- ~w(inside outside), into: %{} do
      {:ok, set} = Sets.create("Baile #{engine} #{focus}")
      {:ok, _} = Sets.append_quiet(set, opening)
      {:ok, _} = Sets.append_quiet(set, closing)
      {"#{engine}-#{focus}", set.id}
    end

  fixture = %{url: url, sets: sets, opening: opening.id, closing: closing.id}

  {_, status} =
    System.cmd(
      "node",
      [Path.join(__DIR__, "set_running_order_focus.mjs"), Jason.encode!(fixture)],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if status != 0, do: raise("Set running order focus journey failed with status #{status}")
end)
