defmodule Beatgrid.Audio.FfprobeTest do
  # The bounded-command fixtures temporarily replace PATH and adapter settings.
  use ExUnit.Case, async: false

  alias Beatgrid.Audio.{Ffprobe, Metadata}

  @fixture Path.expand(Path.join([__DIR__, "..", "..", "support", "fixtures", "sample.mp3"]))

  @tag :ffprobe
  test "reads metadata from a real mp3 via ffprobe" do
    assert {:ok, %Metadata{} = m} = Ffprobe.read_metadata(@fixture)

    assert m.title == "Test Title"
    assert m.artist == "Test Artist"
    assert m.album == "Test Album"
    assert m.genre == "Forró"
    assert m.year == 2020
    assert m.track_no == 3
    assert m.sample_rate_hz == 44_100
    assert m.channels == 2
    assert m.format_name =~ "mp3"
    assert m.duration_ms in 900..1200
    assert m.bitrate_kbps in 300..360
  end

  @tag :ffprobe
  @tag :tmp_dir
  test "returns an error for a non-audio file", %{tmp_dir: dir} do
    path = Path.join(dir, "notes.txt")
    File.write!(path, "this is plainly not audio")

    assert {:error, _reason} = Ffprobe.read_metadata(path)
  end

  test "returns an error when the file does not exist" do
    assert {:error, :enoent} = Ffprobe.read_metadata("/no/such/file.mp3")
  end

  describe "bounded command execution" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      previous_path = System.get_env("PATH")
      previous_config = Application.get_env(:beatgrid, Ffprobe)
      System.put_env("PATH", dir)

      on_exit(fn ->
        if previous_path,
          do: System.put_env("PATH", previous_path),
          else: System.delete_env("PATH")

        if previous_config,
          do: Application.put_env(:beatgrid, Ffprobe, previous_config),
          else: Application.delete_env(:beatgrid, Ffprobe)
      end)

      audio = Path.join(dir, "track with spaces.mp3")
      File.write!(audio, "fixture")
      {:ok, audio: audio, executable: Path.join(dir, "ffprobe")}
    end

    test "retains the nonzero and malformed-output error contracts", %{
      audio: audio,
      executable: bin
    } do
      write_script(bin, "exit 3")
      assert {:error, :ffprobe_failed} = Ffprobe.read_metadata(audio)

      write_script(bin, "printf 'not json'")
      assert {:error, :ffprobe_bad_output} = Ffprobe.read_metadata(audio)
    end

    test "returns a timeout from a stalled command", %{audio: audio, executable: bin} do
      write_script(bin, "exec /bin/sleep 1")
      Application.put_env(:beatgrid, Ffprobe, timeout_ms: 40)

      assert {:error, :timeout} = Ffprobe.read_metadata(audio)
    end

    test "a timed-out probe cannot finish a late child write", %{
      tmp_dir: dir,
      audio: audio,
      executable: bin
    } do
      ready = Path.join(dir, "ready")
      late = Path.join(dir, "late")

      write_script(
        bin,
        ~s|(/bin/sleep 1; printf late > "#{late}") & printf ready > "#{ready}"; wait|
      )

      Application.put_env(:beatgrid, Ffprobe, timeout_ms: 500)

      assert {:error, :timeout} = Ffprobe.read_metadata(audio)
      assert File.exists?(ready)
      Process.sleep(1_100)
      refute File.exists?(late)
    end

    test "reports an unavailable executable without attempting a probe", %{audio: audio} do
      assert {:error, :ffprobe_not_found} = Ffprobe.read_metadata(audio)
    end

    defp write_script(path, body) do
      File.write!(path, "#!/bin/sh\n" <> body <> "\n")
      File.chmod!(path, 0o755)
    end
  end
end
