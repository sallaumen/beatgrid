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

    test "a relative name beginning with a dash is a single input, not an option", %{
      tmp_dir: dir,
      executable: bin
    } do
      write_script(bin, """
      previous=
      for arg; do
        if [ "$previous" = "-i" ] && [ "$arg" = "-Ação [2] d'água.wav" ]; then
          echo '{"streams":[{"codec_type":"audio","codec_name":"pcm_s16le"}],"format":{"format_name":"wav"}}'
          exit 0
        fi
        previous=$arg
      done
      exit 2
      """)

      File.cd!(dir, fn ->
        path = "-Ação [2] d'água.wav"
        File.write!(path, "fixture")
        assert {:ok, %Metadata{format_name: "wav"}} = Ffprobe.read_metadata(path)
      end)
    end

    test "retains the nonzero and malformed-output error contracts", %{
      audio: audio,
      executable: bin
    } do
      write_script(bin, "exit 3")
      assert {:error, :ffprobe_failed} = Ffprobe.read_metadata(audio)

      for output <- ["not json", "null", "[]", ~s({"streams":[false]})] do
        write_script(bin, "printf '%s' '#{output}'")
        assert {:error, :ffprobe_bad_output} = Ffprobe.read_metadata(audio)
      end
    end

    test "returns a timeout from a stalled command", %{audio: audio, executable: bin} do
      write_script(bin, "exec /bin/sleep 1")
      Application.put_env(:beatgrid, Ffprobe, timeout_ms: 40)

      assert {:error, :timeout} = Ffprobe.read_metadata(audio)
    end

    test "a timed-out probe stops its running child", %{audio: audio, executable: bin} do
      pipe = bin <> ".fifo"
      {_, 0} = System.cmd("/usr/bin/mkfifo", [pipe])

      write_script(bin, """
      /bin/sh -c 'printf R; exec /bin/sleep 30' > "$0.fifo" &
      wait
      """)

      Application.put_env(:beatgrid, Ffprobe, timeout_ms: 3_000)

      # Keep the FIFO open during startup. Once the child reports ready, only it
      # holds the write end, so the reader sees EOF as soon as the child dies.
      {reader, probe} =
        File.open!(pipe, [:read, :write], fn _guard ->
          reader =
            Port.open({:spawn_executable, "/bin/cat"}, [:binary, :exit_status, args: [pipe]])

          probe = Task.async(fn -> Ffprobe.read_metadata(audio) end)
          assert_receive {^reader, {:data, "R"}}, 5_000
          {reader, probe}
        end)

      assert {:error, :timeout} = Task.await(probe, 5_000)
      assert_receive {^reader, {:exit_status, 0}}, 2_000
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
