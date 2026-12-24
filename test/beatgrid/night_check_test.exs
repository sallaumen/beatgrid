defmodule Beatgrid.NightCheckTest do
  # async: false: the library root, the executables and the queue are app-wide.
  use Beatgrid.DataCase, async: false

  import Beatgrid.NightCheckFixture

  alias Beatgrid.Audio.IntegrityCheckerMock
  alias Beatgrid.{BoothQueue, GroupSessions, Library, NightCheck, SetGroups, Sets}
  alias Beatgrid.Library.Tracks

  @moduletag :tmp_dir
  @moduletag :capture_log

  setup :isolate_library_root
  setup :machine_ready

  # The verdict follows the bytes at the path, as ffmpeg's does. Tells the test each decode.
  defp decode_files do
    test = self()

    stub(IntegrityCheckerMock, :check, fn path ->
      send(test, {:decoded, Path.basename(path)})

      case File.read(path) do
        {:ok, "damaged"} -> {:error, {:corrupt, "Header missing"}}
        {:ok, "slow"} -> {:error, {:unchecked, :timeout}}
        {:ok, "boom"} -> raise "decoder blew up"
        {:ok, _audio} -> :ok
        {:error, :enoent} -> {:error, :enoent}
      end
    end)
  end

  defp entries(tracks) do
    {:ok, set} = Sets.create_filled("Baile", tracks)
    set.id |> BoothQueue.get() |> BoothQueue.entries()
  end

  defp path(track), do: Path.join(Library.library_root(), track.rel_path)
  defp write(track, bytes), do: File.write!(path(track), bytes)

  defp ids(check), do: Enum.map(check.tracks, &{&1.id, &1.problems})

  describe "files" do
    test "are whole only after every one of them decodes, a few at a time" do
      test = self()
      decode_files()
      tracks = for _ <- 1..6, do: ready_track()

      check = NightCheck.run(:files, entries(tracks), &send(test, {:progress, &1, &2}))

      assert %{id: :files, state: :ok, tracks: [], action: nil} = check
      assert check.message =~ "6 faixas"

      for track <- tracks,
          name = Path.basename(track.rel_path),
          do: assert_received({:decoded, ^name})

      assert_received {:progress, 1, 6}
      assert_received {:progress, 6, 6}
      assert Enum.all?(tracks, &(Tracks.get(&1.id).integrity_status == :ok))
    end

    test "reuse a verdict newer than the file and decode again once the file changes" do
      decode_files()
      later = DateTime.utc_now() |> DateTime.add(60) |> DateTime.truncate(:second)
      known = ready_track(integrity_status: :ok, integrity_checked_at: later)
      stale = ready_track(integrity_status: :ok, integrity_checked_at: ~U[2026-01-01 00:00:00Z])

      assert %{state: :ok} = NightCheck.run(:files, entries([known, stale]))
      assert_received {:decoded, name}
      assert name == Path.basename(stale.rel_path)
      refute_received {:decoded, _known}
    end

    test "that sank, broke or are empty block the night and name the recording" do
      decode_files()
      [fine, gone, broken, empty] = tracks = for _ <- 1..4, do: ready_track()
      File.rm!(path(gone))
      write(broken, "damaged")
      write(empty, "")

      check = NightCheck.run(:files, entries(tracks))

      assert %{state: :blocking, action: :rescue} = check
      assert check.message =~ "3 de 4 faixas"

      assert ids(check) == [
               {gone.id, [:missing_file]},
               {broken.id, [:corrupt]},
               {empty.id, [:corrupt]}
             ]

      assert [%{position: 2, title: "Xote pronto"} | _] = check.tracks
      # The rescue page lists what the census knows, so the action lands somewhere.
      assert Tracks.get(gone.id).integrity_status == :missing_file
      assert Tracks.get(fine.id).integrity_status == :ok
    end

    test "nobody judged are neither whole nor corrupt, and one crash does not hide the rest" do
      decode_files()
      [_fine, slow, boom] = tracks = for _ <- 1..3, do: ready_track()
      write(slow, "slow")
      write(boom, "boom")

      check = NightCheck.run(:files, entries(tracks))

      assert %{state: :unknown, action: :rerun} = check
      assert check.message =~ "2 de 3"
      assert ids(check) == [{slow.id, [:unchecked]}, {boom.id, [:unchecked]}]
      assert Tracks.get(slow.id).integrity_status == :unchecked
    end

    test "on an unplugged disk block the night without marking the library as missing" do
      track = ready_track()
      found = entries([track])
      Application.put_env(:beatgrid, :library_root, "/nonexistent/disk")

      assert %{state: :blocking, action: :rerun, tracks: []} = NightCheck.run(:files, found)
      assert Tracks.get(track.id).integrity_status == :unchecked
    end

    test "of an empty set are not reported as fine" do
      assert %{state: :unknown} = NightCheck.run(:files, [])
    end
  end

  describe "set" do
    test "is ready when no recording has anything pending" do
      assert %{state: :ok, tracks: [], action: nil} =
               NightCheck.run(:set, entries([ready_track(), ready_track()]))
    end

    test "with unprepared recordings is playable, with what each one lacks" do
      bare = ready_track(bpm_detected: nil)

      assert %{state: :warning, action: :set} =
               check = NightCheck.run(:set, entries([ready_track(), bare]))

      assert ids(check) == [{bare.id, [:no_bpm]}]
      assert check.message =~ "1 de 2 faixas"
    end

    test "is not called ready while a recording's volume was never measured" do
      quiet = ready_track(loudness_lufs: nil, true_peak_dbtp: nil)

      assert %{state: :unknown, action: :loudness} =
               check = NightCheck.run(:set, entries([ready_track(), quiet]))

      assert check.message =~ "1 de 2 faixas nunca teve o volume medido"
    end

    test "with a recording out of the library, or refused by the booth, blocks" do
      out = ready_track(status: :quarantined)
      refused = ready_track(quality_issues: [:corrupt])

      assert %{state: :blocking} = check = NightCheck.run(:set, entries([out, refused]))
      assert ids(check) == [{out.id, [:not_in_library]}, {refused.id, [:corrupt]}]
    end

    test "leaves the files to their own check" do
      gone = ready_track(integrity_status: :missing_file)
      File.rm!(path(gone))
      assert %{state: :ok} = NightCheck.run(:set, entries([gone]))
    end

    test "keeps what an early seat lacks when the same recording also closes a queue" do
      endless = ready_track(duration_ms: nil, cue_points: [])
      [seat, between] = entries([endless, ready_track()])
      queue = [seat, between, %{seat | position: 3}]

      assert %{state: :warning, tracks: [concern]} = NightCheck.run(:set, queue)
      assert concern.id == endless.id
      assert :no_exit in concern.problems
    end

    test "without tracks blocks" do
      assert %{state: :blocking, action: :set} = NightCheck.run(:set, [])
    end

    test "reads a group's queue, naming a repeated recording once" do
      bare = ready_track(bpm_detected: nil)
      {:ok, set} = Sets.create_filled("MPB", [bare])
      {:ok, group} = SetGroups.create("Sexta", :planner)
      for _ <- 1..2, do: SetGroups.link(group.id, set.id, 30, :planner)
      {:ok, session} = GroupSessions.start(group.id, :booth)
      decode_files()

      queue = session.id |> BoothQueue.get() |> BoothQueue.entries()
      assert length(queue) == 2

      assert %{state: :warning, tracks: [%{id: id, position: 1}]} = NightCheck.run(:set, queue)
      assert id == bare.id
      assert %{state: :ok} = NightCheck.run(:files, queue)
    end
  end

  describe "disk" do
    test "with room and writable is fine, on a volume with a space in its name" do
      assert %{state: :ok, message: message} = NightCheck.run(:disk, [])
      assert message =~ "51,2 GB"
      # The write probe cleans up after itself.
      refute Enum.any?(File.ls!(Library.library_root()), &String.contains?(&1, "vistoria"))
    end

    test "running low warns, nearly full blocks" do
      tool(:df, df(1_000_000))
      assert %{state: :warning, action: :rerun} = NightCheck.run(:disk, [])
      tool(:df, df(100_000))
      assert %{state: :blocking, action: :rerun} = NightCheck.run(:disk, [])
    end

    test "that is gone or refuses a write blocks" do
      Application.put_env(:beatgrid, :library_root, "/nonexistent/disk")
      assert %{state: :blocking, message: message} = NightCheck.run(:disk, [])
      assert message =~ "disco externo"
    end

    @tag :tmp_dir
    test "that refuses a write blocks", %{tmp_dir: root} do
      File.chmod!(root, 0o500)
      on_exit(fn -> File.chmod!(root, 0o700) end)

      # A superuser writes anywhere, and then there is nothing to refuse.
      if match?({:error, _}, File.write(Path.join(root, "probe"), "")) do
        assert %{state: :blocking, message: message} = NightCheck.run(:disk, [])
        assert message =~ "não aceita gravação"
      end
    end

    test "nobody could measure is unknown" do
      for broken <- [script("df", "exit 1"), script("df", "echo nonsense"), "/nonexistent/df"] do
        tool(:df, broken)
        assert %{state: :unknown, action: :rerun} = NightCheck.run(:disk, [])
      end
    end
  end

  describe "requests" do
    test "need the tools and the queue, and never claim the internet was tested" do
      assert %{state: :ok, message: message} = NightCheck.run(:requests, [])
      assert message =~ "yt-dlp 2026.11.12"
      assert message =~ "A internet não foi testada"
    end

    test "warn with the name of the tool that does not answer" do
      tool(:yt_dlp, "/nonexistent/yt-dlp")
      tool(:ffprobe, script("ffprobe", "exit 3"))

      assert %{state: :warning, action: :rerun, message: message} = NightCheck.run(:requests, [])
      assert message =~ "yt-dlp e ffprobe"
      assert message =~ "A internet não foi testada"
    end

    test "warn when the download queue is paused or off" do
      queue(%{paused: true, limit: 2})

      assert %{state: :warning, action: :jobs, message: paused} = NightCheck.run(:requests, [])
      assert paused =~ "pausada"

      stop_queue()
      assert %{state: :warning, action: :jobs, message: off} = NightCheck.run(:requests, [])
      assert off =~ "desligada"
    end
  end

  describe "backup" do
    test "is fine for a day, then warns, and warns when there is none" do
      assert %{state: :ok, action: nil} = NightCheck.run(:backup, [])

      path = backup(30)
      assert %{state: :warning, action: :backup} = check = NightCheck.run(:backup, [])
      assert check.message =~ "30 horas"

      File.rm!(path)
      assert %{state: :warning, action: :backup} = NightCheck.run(:backup, [])
    end
  end

  describe "sound" do
    test "is unknown until the DJ answers" do
      assert %{state: :unknown, action: :sound} = NightCheck.sound(nil)
      assert %{state: :ok} = NightCheck.sound(true)
      assert %{state: :blocking, action: :sound} = NightCheck.sound(false)
    end
  end

  test "a check that crashed is unknown and says why" do
    crash = {%RuntimeError{message: "disk on fire"}, []}

    assert %{id: :disk, state: :unknown, action: :rerun} =
             check = NightCheck.crashed(:disk, crash)

    assert check.message =~ "disk on fire"
    assert %{state: :unknown} = NightCheck.crashed(:files, :killed)
  end

  describe "verdict/1" do
    defp check(id, state), do: %{NightCheck.sound(nil) | id: id, title: "#{id}", state: state}

    test "is safe only when every check passed" do
      checks = for id <- NightCheck.ids(), do: check(id, :ok)
      assert %{state: :safe} = NightCheck.verdict(checks)

      # A check that never reported is not a check that passed.
      assert %{state: :playable} = NightCheck.verdict(tl(checks))
    end

    test "counts what to look at and names what nobody checked" do
      checks =
        for id <- NightCheck.ids(),
            do: check(id, if(id in [:set, :backup], do: :warning, else: :ok))

      assert %{state: :playable, message: message} = NightCheck.verdict(checks)
      assert message =~ "2 pontos"

      assert %{state: :playable, message: message} =
               NightCheck.verdict(List.replace_at(checks, -1, NightCheck.sound(nil)))

      assert message =~ "Falta conferir"
      assert message =~ "Saída de som"
      refute message =~ "Dá para tocar"
    end

    test "one blocking check stops the night whatever the rest says" do
      checks =
        for id <- NightCheck.ids(), do: check(id, if(id == :disk, do: :blocking, else: :ok))

      assert %{state: :stop, message: message} = NightCheck.verdict(checks)
      assert message =~ "Não comece ainda"
    end
  end
end
