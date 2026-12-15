# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/passage_feedback.exs
Beatgrid.BrowserFixture.run(fn url ->
  {_output, status} =
    System.cmd("node", [Path.join(__DIR__, "passage_feedback.mjs")],
      env: [{"BEATGRID_FIXTURE_URL", url}],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  unless status == 0, do: raise("passage feedback browser check failed")
end)
