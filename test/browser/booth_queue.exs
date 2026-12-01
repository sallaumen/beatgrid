# The Fila edits the selected set in place: + / ⇧+ from the library, drag,
# Alt+↑/↓ and Delete. Nothing is loaded or played.
# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/booth_queue.exs
alias Beatgrid.{BrowserFixture, Factory, Sets}

BrowserFixture.run(fn url ->
  track = fn title ->
    Factory.insert(:track, status: :present, tag_title: title, bpm_manual: 120.0)
  end

  {:ok, set} = Sets.create_filled("Baile de teste", Enum.map(["Um", "Dois", "Três"], track))
  extra = track.("Logo")

  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "booth_queue.mjs")],
      into: IO.stream(),
      stderr_to_stdout: true,
      env: [
        {"BEATGRID_FIXTURE_URL", url},
        {"BEATGRID_FIXTURE_SET", set.id},
        {"BEATGRID_FIXTURE_EXTRA", extra.id}
      ]
    )

  if status != 0, do: raise("booth queue browser check failed")
end)
