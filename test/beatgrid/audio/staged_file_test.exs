defmodule Beatgrid.Audio.StagedFileTest do
  use ExUnit.Case, async: false

  alias Beatgrid.Audio.{GainApplierCli, MixCutterCli}
  alias Beatgrid.Tagging.Ffmpeg

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    original = System.get_env("PATH")
    on_exit(fn -> System.put_env("PATH", original) end)
    System.put_env("PATH", dir)

    fake(dir, "ffprobe", """
    echo '{"streams":[{"codec_type":"audio"}],"format":{"format_name":"wav","duration":"4"}}'
    """)

    for tool <- ~w(ffmpeg mp3gain) do
      fake(dir, tool, """
      for output; do :; done
      printf short > "$output"
      echo 'No space left on device' >&2
      exit 1
      """)
    end

    :ok
  end

  for {label, file, occupied} <- [
        {:tag, "Ação.mp3", ".tagging-Ação.mp3"},
        {:mp3gain, "Ação.mp3", ".gain-Ação.mp3"},
        {:ffmpeg, "Ação.wav", ".gain-Ação.wav"},
        {:cut, "Trecho.mp3", "Trecho.mp3.cutting"}
      ] do
    test "a failed #{label} never overwrites or removes a pre-existing sibling", %{tmp_dir: dir} do
      path = Path.join(dir, unquote(file))
      neighbor = Path.join(dir, unquote(occupied))
      File.write!(path, "original")
      File.write!(neighbor, "unrelated")
      before = Enum.sort(File.ls!(dir))
      assert {:error, _} = run_tool(unquote(label), path)
      assert File.read(path) == {:ok, "original"}
      assert File.read(neighbor) == {:ok, "unrelated"}
      assert Enum.sort(File.ls!(dir)) == before
    end
  end

  test "a stale tagging symlink cannot redirect staged writes into a different file", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "Ação.mp3")
    other = Path.join(dir, "other")
    link = Path.join(dir, ".tagging-Ação.mp3")
    File.write!(path, "original")
    File.write!(other, "unrelated")
    File.ln_s!(other, link)

    assert {:error, _} = Ffmpeg.write_genre(path, "Forró")
    assert File.read!(other) == "unrelated"
    assert File.read_link(link) == {:ok, other}
  end

  test "a silent success with no bytes never promotes a stale copy", %{tmp_dir: dir} do
    path = Path.join(dir, "Ação.mp3")
    old = Path.join(dir, ".tagging-Ação.mp3")
    File.write!(path, "original")
    File.write!(old, "other song")
    fake(dir, "ffmpeg", "exit 0")
    assert {:error, _} = Ffmpeg.write_genre(path, "Forró")
    assert File.read!(path) == "original"
    assert File.read!(old) == "other song"
  end

  test "successful writes publish only their own file and clean their staging directory", %{
    tmp_dir: dir
  } do
    for tool <- ~w(ffmpeg mp3gain) do
      fake(dir, tool, """
      for output; do :; done
      printf 'successful' > "$output"
      """)
    end

    for {kind, ext} <- [tag: ".mp3", ffmpeg: ".wav", mp3gain: ".mp3", cut: ".mp3"] do
      path = Path.join(dir, "#{kind}#{ext}")
      File.write!(path, "original")
      before = Enum.sort(File.ls!(dir))
      assert :ok = run_tool(kind, path)
      assert File.read!(path) == "successful"
      assert Enum.sort(File.ls!(dir)) == before
    end
  end

  defp run_tool(:tag, path), do: Ffmpeg.write_genre(path, "Forró")
  defp run_tool(:cut, path), do: MixCutterCli.cut("source.mp3", path, start_ms: 0, end_ms: 8000)
  defp run_tool(_, path), do: GainApplierCli.apply(path, 3.0)

  defp fake(dir, name, code) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> code <> "\n")
    File.chmod!(path, 0o700)
  end
end
