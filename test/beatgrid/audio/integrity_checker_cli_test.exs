defmodule Beatgrid.Audio.IntegrityCheckerCliTest do
  use ExUnit.Case, async: false

  alias Beatgrid.Audio.IntegrityCheckerCli

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    original = Application.get_env(:beatgrid, IntegrityCheckerCli)

    on_exit(fn ->
      if original,
        do: Application.put_env(:beatgrid, IntegrityCheckerCli, original),
        else: Application.delete_env(:beatgrid, IntegrityCheckerCli)
    end)

    audio = Path.join(dir, "faixa.mp3")
    File.write!(audio, "audio")
    {:ok, dir: dir, audio: audio}
  end

  defp ffmpeg(dir, body, opts \\ []) do
    path = Path.join(dir, "ffmpeg")
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o700)
    Application.put_env(:beatgrid, IntegrityCheckerCli, [{:ffmpeg, path} | opts])
  end

  test "a clean decode is ok and a decoder failure is a corrupt verdict", ctx do
    ffmpeg(ctx.dir, "exit 0\n")
    assert :ok = IntegrityCheckerCli.check(ctx.audio)

    ffmpeg(ctx.dir, "echo 'Header missing'\nexit 1\n")
    assert {:error, {:corrupt, "Header missing" <> _}} = IntegrityCheckerCli.check(ctx.audio)
  end

  test "a file gone from disk is enoent", ctx do
    assert {:error, :enoent} = IntegrityCheckerCli.check(Path.join(ctx.dir, "sumiu.mp3"))
  end

  test "a decode that outlives the deadline is not a verdict", ctx do
    ffmpeg(ctx.dir, "sleep 5\n", timeout_ms: 100)
    assert {:error, {:unchecked, :timeout}} = IntegrityCheckerCli.check(ctx.audio)
  end

  test "a missing ffmpeg is not a verdict", ctx do
    Application.put_env(:beatgrid, IntegrityCheckerCli, ffmpeg: Path.join(ctx.dir, "no-ffmpeg"))
    assert {:error, {:unchecked, :tool_missing}} = IntegrityCheckerCli.check(ctx.audio)
  end

  test "only the audio stream is judged, a broken cover is not a broken song", ctx do
    ffmpeg(ctx.dir, """
    case "$*" in *"-map 0:a:0"*) exit 0 ;; esac
    echo "png error"
    exit 187
    """)

    assert :ok = IntegrityCheckerCli.check(ctx.audio)
  end
end
