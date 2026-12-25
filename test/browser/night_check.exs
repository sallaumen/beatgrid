# From a worktree with its MIX_TEST_PARTITION test database prepared (see AGENTS.md):
# MIX_ENV=test mix assets.build
# MIX_ENV=test PLAYWRIGHT_MODULE=/path/to/playwright mix run --no-start test/browser/night_check.exs
# The tools, the queue and the backup are stand-ins; the sound test runs with the speakers muted.
import Beatgrid.NightCheckFixture

alias Beatgrid.Audio.IntegrityCheckerMock
alias Beatgrid.{BrowserFixture, Library, NightCheck, Sets}

BrowserFixture.run(fn url ->
  Mox.stub(IntegrityCheckerMock, :check, fn path ->
    if File.regular?(path), do: :ok, else: {:error, :enoent}
  end)

  Application.put_env(:beatgrid, NightCheck,
    yt_dlp: script("yt-dlp", "echo 2026.11.12"),
    ffmpeg: script("ffmpeg", "echo ffmpeg version 8"),
    ffprobe: script("ffprobe", "echo ffprobe version 8"),
    df: df(50_000_000)
  )

  {:ok, _} = start_link(%{paused: false, limit: 2})
  backup()

  {:ok, ready} = Sets.create_filled("Baile pronto", for(_ <- 1..6, do: ready_track()))
  long = "Uma gravação de título comprido o bastante para não caber na largura do celular"
  gone = ready_track(tag_title: long)
  bare = for n <- 1..8, do: ready_track(tag_title: "Sem tempo #{n}", bpm_detected: nil)
  {:ok, broken} = Sets.create_filled("Baile com falhas", [gone | bare])
  File.rm!(Path.join(Library.library_root(), gone.rel_path))

  {_, status} =
    System.cmd("node", [Path.join(__DIR__, "night_check.mjs"), url, ready.id, broken.id],
      into: IO.stream(),
      stderr_to_stdout: true
    )

  if status != 0, do: raise("Night check browser run failed with status #{status}")
end)
