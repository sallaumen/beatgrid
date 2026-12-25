defmodule Beatgrid.Video.FrameSampler.FfmpegCliTest do
  # These tests temporarily point the existing adapter executable settings at local fixtures.
  use ExUnit.Case, async: false
  alias Beatgrid.Video.FrameSampler.FfmpegCli

  test "build_montage_args includes all input paths and dest, uses xstack for multiple frames" do
    args = FfmpegCli.build_montage_args(["/a.jpg", "/b.jpg"], "/tmp/m.jpg")
    assert "/tmp/m.jpg" == List.last(args)
    assert "-nostdin" in args
    assert "-i" in args
    assert Enum.any?(args, &(&1 == "/a.jpg"))
    assert Enum.any?(args, &(&1 == "/b.jpg"))
    assert Enum.any?(args, &String.contains?(&1, "xstack"))
    refute Enum.any?(args, &String.contains?(&1, "drawtext"))
  end

  test "build_montage_args with a single frame does not use xstack and ends with dest" do
    args = FfmpegCli.build_montage_args(["/a.jpg"], "/tmp/m.jpg")
    assert "/tmp/m.jpg" == List.last(args)
    assert Enum.any?(args, &(&1 == "/a.jpg"))
    refute Enum.any?(args, &String.contains?(&1, "xstack"))
  end

  test "download_args resumes partial downloads and survives flaky networks" do
    args = FfmpegCli.download_args("https://youtu.be/x", "/tmp/d")
    assert List.last(args) == "https://youtu.be/x"
    # resume a partial file instead of restarting the multi-GB download
    assert "--continue" in args
    # don't hang forever on a stalled socket; retry transient failures
    assert "--socket-timeout" in args
    assert "--retries" in args
    # still a low-res, single-video download into the deterministic output template
    assert Enum.any?(args, &String.contains?(&1, "height<=720"))
    assert "--no-playlist" in args
    assert Enum.any?(args, &String.contains?(&1, "video.%(ext)s"))
  end

  describe "command results" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      previous = Application.get_env(:beatgrid, FfmpegCli)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:beatgrid, FfmpegCli, previous),
          else: Application.delete_env(:beatgrid, FfmpegCli)
      end)

      working = Path.join(dir, "frames with spaces")
      File.mkdir!(working)
      {:ok, working: working}
    end

    test "returns only a completed download and keeps the partial file", %{working: dir} do
      fake(dir, """
      while [ "$#" -gt 0 ]; do
        if [ "$1" = "-o" ]; then
          shift
          printf 'partial' > "${1%/*}/video.mp4.part"
          printf 'complete' > "${1%/*}/video.mp4"
          exit 0
        fi
        shift
      done
      exit 2
      """)

      assert {:ok, video} = FfmpegCli.download_video("https://youtu.be/fixture", dir)
      assert video == Path.join(dir, "video.mp4")
      assert File.read!(video) == "complete"
      assert File.read!(video <> ".part") == "partial"
    end

    test "downloads and frames stay inside the literal job directory", %{working: dir} do
      actual = Path.join(dir, "Ação [2]")
      neighbor = Path.join(dir, "Ação 2")

      for root <- [actual, neighbor] do
        File.mkdir!(root)
        File.write!(Path.join(root, "video.webm"), "complete")
        File.write!(Path.join(root, "f00001.jpg"), "frame")
      end

      File.write!(Path.join(actual, "flyer.jpg"), "unrelated")
      fake(dir, "exit 0")

      assert {:ok, video} = FfmpegCli.download_video("https://youtu.be/fixture", actual)
      assert video == Path.join(actual, "video.webm")

      assert {:ok, [frame]} =
               FfmpegCli.extract_frames(video, %{dir: actual, interval_ms: 30_000})

      assert frame == Path.join(actual, "f00001.jpg")
    end

    test "fragments, metadata, links and empty files cannot be reused as videos", %{working: dir} do
      for name <- ~w(video.mp4.part-Frag42 video.mp4.ytdl video.info.json video.temp.mp4) do
        File.write!(Path.join(dir, name), "partial")
      end

      File.write!(Path.join(dir, "video.mp4"), "")
      File.mkdir!(Path.join(dir, "video.mkv"))
      File.ln_s!("video.info.json", Path.join(dir, "video.webm"))
      fake(dir, "exit 0")
      assert {:error, :no_video_file} = FfmpegCli.download_video("https://youtu.be/fixture", dir)
    end

    test "an empty or incomplete frame sequence cannot give the wrong OCR times", %{working: dir} do
      fake(dir, "exit 0")
      opts = %{dir: dir, interval_ms: 30_000}
      assert {:error, :no_frames} = FfmpegCli.extract_frames("fixture.mp4", opts)
      File.write!(Path.join(dir, "f00001.jpg"), "one")
      File.write!(Path.join(dir, "f00002.jpg"), "")
      File.write!(Path.join(dir, "f00003.jpg"), "three")
      assert {:error, :incomplete_frames} = FfmpegCli.extract_frames("fixture.mp4", opts)
    end

    test "a success exit without a completed video does not return the partial", %{working: dir} do
      File.write!(Path.join(dir, "video.mp4.part"), "partial")
      fake(dir, "exit 0")

      assert {:error, :no_video_file} = FfmpegCli.download_video("https://youtu.be/fixture", dir)
    end

    test "all commands retain their original nonzero exit errors", %{working: dir} do
      fake(dir, "printf 'fixture failure\\n' >&2; exit 7")

      assert {:error, {:ytdlp_exit, 7, "fixture failure"}} =
               FfmpegCli.download_video("https://youtu.be/fixture", dir)

      assert {:error, {:ffmpeg_exit, 7, "fixture failure"}} =
               FfmpegCli.extract_frames(Path.join(dir, "video.mp4"), %{
                 interval_ms: 30_000,
                 dir: dir
               })

      assert {:error, {:ffmpeg_exit, 7, "fixture failure"}} =
               FfmpegCli.montage([Path.join(dir, "frame.jpg")], Path.join(dir, "montage.jpg"))
    end

    test "a stalled download returns a retryable timeout", %{working: dir} do
      fake(dir, "exec /bin/sleep 1", timeout_ms: 40)

      assert {:error, :timeout} = FfmpegCli.download_video("https://youtu.be/fixture", dir)
    end

    test "a stalled frame extraction returns a retryable timeout", %{working: dir} do
      fake(dir, "exec /bin/sleep 1", timeout_ms: 40)

      assert {:error, :timeout} =
               FfmpegCli.extract_frames(Path.join(dir, "video.mp4"), %{
                 interval_ms: 30_000,
                 dir: dir
               })
    end

    test "a stalled montage returns a retryable timeout", %{working: dir} do
      fake(dir, "exec /bin/sleep 1", timeout_ms: 40)

      assert {:error, :timeout} =
               FfmpegCli.montage([Path.join(dir, "frame.jpg")], Path.join(dir, "montage.jpg"))
    end

    test "an unavailable ffmpeg returns an error instead of crashing its worker", %{working: dir} do
      Application.put_env(:beatgrid, FfmpegCli, ffmpeg: Path.join(dir, "not-installed"))

      assert {:error, {:exit, _reason}} =
               FfmpegCli.extract_frames(Path.join(dir, "video.mp4"), %{
                 interval_ms: 30_000,
                 dir: dir
               })
    end

    @tag :ffmpeg
    test "extracts ordered frames and creates a montage using real ffmpeg", %{working: dir} do
      video = Path.join(dir, "video.mp4")

      assert {_, 0} =
               System.cmd(
                 "ffmpeg",
                 [
                   "-nostdin",
                   "-v",
                   "error",
                   "-f",
                   "lavfi",
                   "-i",
                   "color=c=black:s=64x64:d=2:r=1",
                   "-c:v",
                   "mpeg4",
                   video
                 ],
                 stderr_to_stdout: true
               )

      assert {:ok, frames} = FfmpegCli.extract_frames(video, %{interval_ms: 1_000, dir: dir})
      assert Enum.map(frames, &Path.basename/1) == ["f00001.jpg", "f00002.jpg"]
      dest = Path.join(dir, "montage.jpg")
      assert {:ok, ^dest} = FfmpegCli.montage(frames, dest)
      assert File.stat!(dest).size > 0
    end

    defp fake(dir, body, options \\ []) do
      path = Path.join(dir, "fake executable")
      File.write!(path, "#!/bin/sh\n" <> body <> "\n")
      File.chmod!(path, 0o755)

      Application.put_env(
        :beatgrid,
        FfmpegCli,
        Keyword.merge([ffmpeg: path, ytdlp: path], options)
      )
    end
  end
end
