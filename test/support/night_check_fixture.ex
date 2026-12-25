defmodule Beatgrid.NightCheckFixture do
  @moduledoc """
  A machine ready for the night: executables that answer, a running `youtube`
  queue and a fresh backup, under an isolated library root. A test breaks one
  piece at a time.
  """
  use GenServer

  import ExUnit.Callbacks

  alias Beatgrid.{Factory, Library, NightCheck}

  @doc "Everything the machine checks look at, healthy. Needs `isolate_library_root` first."
  def machine_ready(_context \\ %{}) do
    previous = Application.get_env(:beatgrid, NightCheck, [])
    on_exit(fn -> Application.put_env(:beatgrid, NightCheck, previous) end)

    Application.put_env(:beatgrid, NightCheck,
      yt_dlp: script("yt-dlp", "echo 2026.11.12"),
      ffmpeg: script("ffmpeg", "echo ffmpeg version 8"),
      ffprobe: script("ffprobe", "echo ffprobe version 8"),
      df: df(50_000_000)
    )

    queue(%{paused: false, limit: 2})
    backup()
    :ok
  end

  @doc "Replaces one executable of the ready machine."
  def tool(name, path) do
    config = Application.get_env(:beatgrid, NightCheck, [])
    Application.put_env(:beatgrid, NightCheck, Keyword.put(config, name, path))
  end

  @doc "A `df -Pk` that reports this many free KiB on a volume with a space in its name."
  def df(free_kib) do
    script("df", """
    echo "Filesystem   1024-blocks      Used Available Capacity  Mounted on"
    echo "//dj@nas/My Music 971350180 782726060 #{free_kib}    86%    /Volumes/My Music"
    """)
  end

  def script(name, body) do
    path =
      Path.join([Library.library_root(), "_bin", "#{name}-#{System.unique_integer([:positive])}"])

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n#{body}\n")
    File.chmod!(path, 0o755)
    path
  end

  @doc "Answers `Oban.check_queue(queue: :youtube)`; no queue runs under `testing: :manual`."
  def queue(state) do
    stop_supervised(__MODULE__)
    start_supervised!({__MODULE__, state})
  end

  def stop_queue, do: stop_supervised!(__MODULE__)

  def start_link(state) do
    GenServer.start_link(__MODULE__, state, name: Oban.Registry.via(Oban, {:producer, "youtube"}))
  end

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call(:check, _from, state), do: {:reply, state, state}

  @doc "A dump on disk, this many hours old."
  def backup(hours_ago \\ 1) do
    path = Path.join([Library.library_root(), "_Backups", "DB", "beatgrid-test.dump"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "dump")
    File.touch!(path, System.os_time(:second) - hours_ago * 3600)
    path
  end

  @doc "A record with its file on disk and nothing pending in `Library.Health`."
  def ready_track(attrs \\ []) do
    defaults = [
      tag_title: "Xote pronto",
      bpm_detected: 120.0,
      duration_ms: 180_000,
      loudness_lufs: Beatgrid.Loudness.target_lufs(),
      true_peak_dbtp: -6.0,
      cue_points: [%{"ms" => 150_000, "type" => "outro", "source" => "manual"}]
    ]

    track = Factory.insert(:track, Keyword.merge(defaults, attrs))
    path = Path.join(Library.library_root(), track.rel_path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "audio")

    {:ok, _} =
      Beatgrid.Lyrics.save_transcript(
        %{track_id: track.id, sha256: String.duplicate("a", 64), file: %{}, lines: []},
        origin: :transcription
      )

    track
  end
end
