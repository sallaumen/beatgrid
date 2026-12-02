# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/import_versions.exs
alias Beatgrid.{BrowserFixture, Spotify, YouTube}

Application.ensure_all_started(:mox)
Mox.set_mox_global()

Mox.stub(Spotify.PlaylistMock, :fetch, fn {:track, "4uLU6hMCjMI75M1A2tKUQC"} ->
  {:ok, %{title: "Vem morena", tracks: [%{title: "Vem morena", artist: "Trio"}]}}
end)

Mox.stub(YouTube.DownloaderMock, :list_entries, fn "ytsearch3:Trio Vem morena" ->
  {:ok,
   [
     %{
       id: "aaaaaaaaaaa",
       title: "Vem morena (ao vivo)",
       channel: "Trio Oficial",
       duration_s: 198
     },
     %{
       id: "bbbbbbbbbbb",
       title: "Vem morena (estúdio)",
       channel: "Acervo de forró",
       duration_s: 173
     }
   ]}
end)

BrowserFixture.run(fn url ->
  {_, status} =
    System.cmd("node", [Path.join(__DIR__, "import_versions.mjs"), url],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if status != 0, do: raise("Import version review failed with status #{status}")
end)
