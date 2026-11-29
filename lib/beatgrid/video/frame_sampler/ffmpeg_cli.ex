defmodule Beatgrid.Video.FrameSampler.FfmpegCli do
  @moduledoc """
  FrameSampler adapter: three-step pipeline.

  1. `download_video/2` — yt-dlp downloads a low-res (<=720p) copy of the video into a
     local directory. Downloading beats googlevideo stream throttling (which limits to
     ~realtime, making frame extraction from a 4h video take ~3 hours). It resumes a
     partial file (`--continue`) and rides out flaky networks (`--socket-timeout`/`--retries`).
  2. `extract_frames/2` — ONE sequential ffmpeg pass from the LOCAL file (no random -ss
     seeks): extracts a cropped lower-third frame every N seconds into a local directory.
     Reading from disk is instant compared to streaming over HTTP.
  3. `montage/2` — assembles already-extracted local frames into one xstack image for OCR.

  No `drawtext` (not all ffmpeg builds ship libfreetype) — tiles are ordered
  left-to-right/top-to-bottom and the caller aligns them to timestamps by position.
  """
  @behaviour Beatgrid.Video.FrameSampler

  alias Beatgrid.Cli

  # Do not shorten the existing 70-minute OCR worker budget: long video downloads
  # and a sequential extraction can legitimately take a substantial part of it.
  @default_timeout_ms :timer.minutes(70)

  @impl true
  def download_video(url, dir) do
    # Keep stdin closed, passing every executable and input as a separate argv
    # element (the shell program itself is fixed).
    argv = ["-c", ~s|exec "$@" < /dev/null|, "sh", ytdlp() | download_args(url, dir)]
    command = fn -> System.cmd("/bin/sh", argv, stderr_to_stdout: true) end

    case Cli.run(command, timeout()) do
      {:ok, {_o, 0}} ->
        case completed_video(dir) do
          nil -> {:error, :no_video_file}
          path -> {:ok, path}
        end

      {:ok, {o, code}} ->
        {:error, {:ytdlp_exit, code, tail_excerpt(o)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "yt-dlp argv: a low-res, single-video download that resumes partials and retries flaky sockets."
  @spec download_args(String.t(), String.t()) :: [String.t()]
  def download_args(url, dir) do
    out = Path.join(dir, "video.%(ext)s")

    [
      "-f",
      "bv*[height<=720]/b[height<=720]/worst",
      "--no-playlist",
      "--continue",
      "--socket-timeout",
      "30",
      "--retries",
      "10",
      "-o",
      out,
      url
    ]
  end

  defp completed_video(dir) do
    dir
    |> Path.join("video.*")
    |> Path.wildcard()
    |> Enum.reject(&(String.ends_with?(&1, ".part") or String.ends_with?(&1, ".ytdl")))
    |> List.first()
  end

  @impl true
  def extract_frames(video_path, %{interval_ms: interval_ms, dir: dir}) do
    secs = max(1, div(interval_ms, 1000))
    pattern = Path.join(dir, "f%05d.jpg")

    args = [
      "-nostdin",
      "-i",
      video_path,
      "-vf",
      "fps=1/#{secs},crop=iw:ih/4:0:ih*3/4,scale=640:-2",
      "-q:v",
      "2",
      pattern
    ]

    with :ok <- run_ffmpeg(args) do
      {:ok, dir |> Path.join("f*.jpg") |> Path.wildcard() |> Enum.sort()}
    end
  end

  @impl true
  def montage(frame_paths, dest) do
    with :ok <- run_ffmpeg(build_montage_args(frame_paths, dest)), do: {:ok, dest}
  end

  defp run_ffmpeg(args) do
    command = fn -> System.cmd(ffmpeg(), args, stderr_to_stdout: true) end

    case Cli.run(command, timeout()) do
      {:ok, {_out, 0}} -> :ok
      {:ok, {out, code}} -> {:error, {:ffmpeg_exit, code, tail_excerpt(out)}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "ffmpeg argv to xstack already-cropped local frames into one reading-order montage."
  @spec build_montage_args([String.t()], String.t()) :: [String.t()]
  def build_montage_args(frame_paths, dest) do
    inputs = Enum.flat_map(frame_paths, fn p -> ["-i", p] end)
    n = length(frame_paths)

    filter =
      if n == 1 do
        "[0:v]copy[out]"
      else
        cols = max(1, round(:math.sqrt(n)))
        tags = Enum.map_join(0..(n - 1), "", &"[#{&1}:v]")
        "#{tags}xstack=inputs=#{n}:layout=#{xstack_layout(n, cols)}[out]"
      end

    ["-nostdin" | inputs] ++
      ["-filter_complex", filter, "-map", "[out]", "-frames:v", "1", "-y", dest]
  end

  defp xstack_layout(n, cols) do
    Enum.map_join(0..(n - 1), "|", fn i -> xstack_cell(i, cols) end)
  end

  defp xstack_cell(i, cols) do
    col = rem(i, cols)
    row = div(i, cols)
    "#{xstack_coord(col, "w0")}_#{xstack_coord(row, "h0")}"
  end

  defp xstack_coord(0, _unit), do: "0"
  defp xstack_coord(n, unit), do: Enum.map_join(1..n, "+", fn _ -> unit end)

  defp tail_excerpt(out),
    do:
      out
      |> String.split("\n", trim: true)
      |> Enum.take(-4)
      |> Enum.join(" | ")
      |> String.slice(0, 500)

  defp ytdlp, do: Application.get_env(:beatgrid, __MODULE__, [])[:ytdlp] || "yt-dlp"
  defp ffmpeg, do: Application.get_env(:beatgrid, __MODULE__, [])[:ffmpeg] || "ffmpeg"

  defp timeout,
    do: Application.get_env(:beatgrid, __MODULE__, [])[:timeout_ms] || @default_timeout_ms
end
