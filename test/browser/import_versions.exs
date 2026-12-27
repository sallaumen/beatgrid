# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/import_versions.exs
alias Beatgrid.{Audio, BrowserFixture, Jobs, Spotify, YouTube}
alias Beatgrid.Library.Tracks
alias Beatgrid.Playback.QuietMode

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

run_browser = fn url, scenario ->
  {_, status} =
    System.cmd("node", [Path.join(__DIR__, "import_versions.mjs"), url, scenario],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if status != 0, do: raise("Import version review failed with status #{status}")
end

BrowserFixture.run(fn url ->
  run_browser.(url, "versions")

  [%{args: %{"video_id" => "bbbbbbbbbbb"}}] = Jobs.list_recent(worker: "DownloadWorker")
  %{success: 1, failure: 0} = Oban.drain_queue(queue: :youtube)

  [%{raw_tags: %{"youtube_url" => "https://www.youtube.com/watch?v=bbbbbbbbbbb"}}] =
    Tracks.youtube_imports()

  IO.puts("One download job completed; the temporary library contains only the studio recording.")
end)

Mox.stub(YouTube.DownloaderMock, :list_entries, fn
  "https://www.youtube.com/playlist?list=PLfirst" ->
    {:ok, [%{id: "ccccccccccc", title: "Faixa comum", playlist_title: "Primeira lista"}]}

  "https://www.youtube.com/playlist?list=PLsecond" ->
    {:ok,
     [
       %{id: "ccccccccccc", title: "Faixa comum", playlist_title: "Segunda lista"},
       %{
         id: "ddddddddddd",
         title: "Faixa exclusiva da segunda lista",
         playlist_title: "Segunda lista"
       }
     ]}
end)

BrowserFixture.run(fn url ->
  run_browser.(url, "replaced-review")

  [
    %{
      args: %{
        "video_id" => "ddddddddddd",
        "playlist_url" => "https://www.youtube.com/playlist?list=PLsecond",
        "playlist_index" => 2
      }
    }
  ] = Jobs.list_recent(worker: "DownloadWorker")

  IO.puts(
    "Only the fresh confirmation queued a download, at position two in the second playlist."
  )
end)

Mox.stub(Spotify.PlaylistMock, :fetch, fn
  "3rr0JHZ3xzT6YNlVAWIr74" ->
    {:ok, %{title: "Segundo baile", tracks: [%{title: "Outra", artist: "Trio"}]}}

  # One first playlist per browser engine, so each run creates its own set.
  "2qq0JHZ3xzT6YNlVAWIr7" <> engine ->
    {:ok, %{title: "Set do baile #{engine}", tracks: [%{title: "Nova", artist: "Trio"}]}}
end)

Mox.stub(YouTube.DownloaderMock, :list_entries, fn "ytsearch3:Trio Nova" ->
  {:ok, [%{id: "eeeeeeeeeee", title: "Nova (estúdio)", channel: "Trio Oficial"}]}
end)

BrowserFixture.run(fn url ->
  run_browser.(url, "next-playlist")
  [_ | _] = jobs = Jobs.list_recent(worker: "DownloadWorker")
  true = Enum.all?(jobs, &(&1.args["video_id"] == "eeeeeeeeeee"))
  IO.puts("Closing the receipt kept the queued download and reopened an empty link field.")
end)

# Exercise the empty library shortcut and actual copy worker. The files differ
# in length, so exact-content dedup leaves two distinct playable recordings.
local_import = fn url ->
  # The app holds maintenance during the first minute, even with no player.
  :ok = QuietMode.hold()
  true = QuietMode.active?()
  false = QuietMode.sounding?()

  source = Path.join(Beatgrid.Library.library_root(), "source")
  File.mkdir_p!(source)

  for seconds <- [30, 31] do
    rate = 8_000
    bytes = rate * seconds * 2

    File.write!(
      Path.join(source, "Ensaio #{seconds}.wav"),
      <<"RIFF", 36 + bytes::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
        rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
        bytes::little-32, 0::size(bytes)-unit(8)>>
    )
  end

  Mox.stub(Audio.Mock, :read_metadata, fn path ->
    seconds = div(File.stat!(path).size - 44, 16_000)

    {:ok,
     %Audio.Metadata{artist: "Dupla", title: "Ensaio #{seconds}", duration_ms: seconds * 1000}}
  end)

  browser =
    Task.async(fn ->
      System.cmd("node", [Path.join(__DIR__, "local_import.mjs"), url, source],
        into: IO.stream(),
        stderr_to_stdout: true
      )
    end)

  %{success: 1, failure: 0} =
    Enum.find_value(1..300, fn _ ->
      if Enum.any?(Jobs.list_recent(worker: "ImportWorker"), &(&1.state == "available")) do
        true = QuietMode.active?()
        false = QuietMode.sounding?()
        Oban.drain_queue(queue: :imports)
      else
        Process.sleep(100)
        nil
      end
    end)

  {_, 0} = Task.await(browser, 60_000)
end

quiet_mode = Application.fetch_env!(:beatgrid, QuietMode)

try do
  Application.put_env(:beatgrid, QuietMode, Keyword.put(quiet_mode, :grace_ms, 60_000))
  BrowserFixture.run(local_import)
after
  Application.put_env(:beatgrid, QuietMode, quiet_mode)
end
