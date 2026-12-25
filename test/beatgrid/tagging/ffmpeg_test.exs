defmodule Beatgrid.Tagging.FfmpegTest do
  # `:ffmpeg`-tagged: shells out to the real ffmpeg/ffprobe binaries; excluded by
  # default (run with `mix test --include ffmpeg`).
  # async: false because the short-copy test swaps the configured executable.
  use ExUnit.Case, async: false

  alias Beatgrid.Audio.{Ffprobe, Metadata}
  alias Beatgrid.Tagging.Ffmpeg

  @fixture Path.expand(Path.join([__DIR__, "..", "..", "support", "fixtures", "sample.mp3"]))

  @tag :ffmpeg
  @tag :tmp_dir
  test "rewrites the ID3 genre in place via a stream copy, leaving the audio intact", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "song.mp3")
    File.cp!(@fixture, path)

    assert {:ok, %Metadata{genre: "Forró", duration_ms: original_ms}} =
             Ffprobe.read_metadata(path)

    assert :ok = Ffmpeg.write_genre(path, "Forró MPB")
    refute File.exists?(Path.join(dir, ".tagging-song.mp3"))

    assert {:ok, %Metadata{genre: "Forró MPB", duration_ms: new_ms}} = Ffprobe.read_metadata(path)
    # audio untouched — duration is unchanged by a metadata-only stream copy
    assert_in_delta new_ms, original_ms, 60
  end

  # A disk that fails half way can look like the end of the song to ffmpeg.
  @tag :tmp_dir
  test "a copy cut short never replaces the song", %{tmp_dir: dir} do
    path = Path.join(dir, "song.mp3")
    audio = :crypto.strong_rand_bytes(4_000)
    File.write!(path, audio)

    tool = Path.join(dir, "ffmpeg")

    File.write!(tool, """
    #!/bin/sh
    echo "$@" > "#{dir}/args"
    while [ $# -gt 1 ]; do [ "$1" = "-i" ] && source="$2"; shift; done
    head -c 2000 "$source" > "$1"
    """)

    File.chmod!(tool, 0o755)
    previous = Application.get_env(:beatgrid, Ffmpeg)
    on_exit(fn -> Application.put_env(:beatgrid, Ffmpeg, previous || []) end)
    Application.put_env(:beatgrid, Ffmpeg, executable: tool)

    assert {:error, :short_copy} = Ffmpeg.write_genre(path, "Forró")
    assert File.read!(path) == audio
    refute File.exists?(Path.join(dir, ".tagging-song.mp3"))
    # A read error ends the run with a failure instead of a shorter song.
    assert File.read!(Path.join(dir, "args")) =~ "-xerror"
  end
end
