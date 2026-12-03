# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/import_versions.exs
alias Beatgrid.{Audio, BrowserFixture, Jobs, Spotify, YouTube}
alias Beatgrid.Library.Tracks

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

Mox.stub(YouTube.DownloaderMock, :download, fn "https://www.youtube.com/watch?v=bbbbbbbbbbb" = url,
                                               dest ->
  File.mkdir_p!(dest)
  path = Path.join(dest, "studio.mp3")
  File.cp!(Path.join(__DIR__, "../support/fixtures/sample.mp3"), path)
  {:ok, [%{path: path, title: "Trio - Vem morena (estúdio)", url: url}]}
end)

Mox.stub(Audio.Mock, :read_metadata, fn _path -> {:ok, %Audio.Metadata{duration_ms: 1000}} end)

BrowserFixture.run(fn url ->
  {_, status} =
    System.cmd("node", [Path.join(__DIR__, "import_versions.mjs"), url],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if status != 0, do: raise("Import version review failed with status #{status}")

  [%{args: %{"video_id" => "bbbbbbbbbbb"}}] = Jobs.list_recent(worker: "DownloadWorker")
  %{success: 1, failure: 0} = Oban.drain_queue(queue: :youtube)

  [%{raw_tags: %{"youtube_url" => "https://www.youtube.com/watch?v=bbbbbbbbbbb"}}] =
    Tracks.youtube_imports()

  IO.puts("One download job completed; the temporary library contains only the studio recording.")
end)
