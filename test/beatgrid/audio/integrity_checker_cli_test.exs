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

  # What ffmpeg prints over a file whose container says 200 s, with a final code of 0.
  defp decoded(ctx, seconds, extra \\ "") do
    ffmpeg(ctx.dir, """
    cat <<'OUT'
    [info]     comment         :   Duration: 09:00:00.00, start: 0.000000
    #{extra}
    [info]   Duration: 00:03:20.00, start: 0.025057, bitrate: 192 kb/s
    out_time_us=1000000
    progress=continue
    out_time_us=#{round(seconds * 1_000_000)}
    progress=end
    OUT
    """)

    IntegrityCheckerCli.check(ctx.audio)
  end

  test "a file cut short is corrupt even though every frame left in it decodes", ctx do
    assert decoded(ctx, 99.8) ==
             {:error, {:corrupt, "Só 1:39 de 3:20 tocam."}}
  end

  test "an understated header reports the decoded length, ignoring padding-sized differences",
       ctx do
    assert :ok = decoded(ctx, 200.05)
    assert {:ok, 205_125} = decoded(ctx, 205.125)
    assert :ok = decoded(ctx, 205, "[error] Header missing")
  end

  test "a hole in the middle is corrupt and keeps what the decoder said", ctx do
    assert {:error, {:corrupt, message}} =
             decoded(ctx, 198.7, "[mp3float @ 0x1] [error] Header missing")

    assert message =~ "Header missing"
    refute message =~ "[info]"
  end

  test "junk that costs no music does not refuse a song that plays whole", ctx do
    assert :ok = decoded(ctx, 200, "[mp3float @ 0x1] [error] Header missing")
    assert :ok = decoded(ctx, 199.97, "[mp3float @ 0x1] [error] Header missing")
  end

  test "the picture of a clip may outlast its song, a cover may not hide a cut", ctx do
    video = "[info]   Stream #0:1(und): Video: h264 (High), yuv420p, 640x360, 24 fps"
    cover = "[info]   Stream #0:1: Video: png, rgb24(pc), 64x64, 25 fps (attached pic)"

    assert :ok = decoded(ctx, 180, video)
    assert {:error, {:corrupt, _}} = decoded(ctx, 180, cover)
  end

  test "a length ffmpeg only estimated condemns nothing by itself", ctx do
    guess = "[in#0/mp3 @ 0x1] [warning] Estimating duration from bitrate, this may be inaccurate"
    assert :ok = decoded(ctx, 140, guess)

    assert {:error, {:corrupt, _}} =
             decoded(ctx, 140, guess <> "\n[mp3float @ 0x1] [error] Header missing")
  end

  @tag :ffmpeg
  test "the real decoder tells a cut copy from a song with a lyrics tag after its end", ctx do
    song = Path.join(ctx.dir, "inteira.mp3")
    source = ~w(-v error -f lavfi -i sine=440:duration=12 -b:a 128k)
    assert {:ok, {_, 0}} = Beatgrid.Cli.command("ffmpeg", source ++ [song], 30_000)
    audio = File.read!(song)
    assert :ok = IntegrityCheckerCli.check(song)

    File.write!(song, [audio, "LYRICSBEGIN", String.duplicate("a", 3000), "003011LYRICS200"])
    assert :ok = IntegrityCheckerCli.check(song)

    File.write!(song, binary_part(audio, 0, div(byte_size(audio), 2)))
    assert {:error, {:corrupt, "Só 0:0" <> _}} = IntegrityCheckerCli.check(song)

    File.write!(song, "nada disto é áudio")
    assert {:error, {:corrupt, message}} = IntegrityCheckerCli.check(song)
    assert message =~ "Invalid data"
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
