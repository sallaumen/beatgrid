# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/library_keys.exs
alias Beatgrid.{BrowserFixture, Factory, Sets}

BrowserFixture.run(fn url ->
  {:ok, _} = Sets.create("Sexta")

  for n <- 1..60 do
    Factory.insert(:track,
      tag_title: "Xote #{String.pad_leading("#{n}", 2, "0")}",
      tag_artist: "Trio Nordeste",
      norm_artist: "trio nordeste",
      norm_title: "xote #{String.pad_leading("#{n}", 2, "0")}",
      bpm_manual: 90.0 + n,
      duration_ms: 180_000
    )
  end

  {_, status} =
    System.cmd("node", [Path.join(__DIR__, "library_keys.mjs"), url],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if status != 0, do: raise("Library keys scenario failed with status #{status}")
end)
