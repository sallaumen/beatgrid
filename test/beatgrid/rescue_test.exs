defmodule Beatgrid.RescueTest do
  # async: false — isolate_library_root swaps a GLOBAL app env; a concurrent
  # test file reading the root mid-swap sees the wrong library.
  use Beatgrid.DataCase, async: false, oban: true

  import Beatgrid.Factory
  import Mox

  @moduletag :tmp_dir

  setup :verify_on_exit!
  setup :isolate_library_root

  alias Beatgrid.Audio.IntegrityCheckerMock
  alias Beatgrid.Audio.LoudnessMock
  alias Beatgrid.Audio.Metadata
  alias Beatgrid.Audio.Mock, as: AudioMock
  alias Beatgrid.GroupSessions
  alias Beatgrid.Library
  alias Beatgrid.Operations
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Rescue
  alias Beatgrid.SetGroups
  alias Beatgrid.Sets.RecSetQuery

  alias Beatgrid.Workers.{
    AnalyzeWorker,
    IntegrityCheckWorker,
    LoudnessWorker,
    RestoreBackupsWorker
  }

  defp root, do: Library.library_root()

  defp write_file(rel, content) do
    path = Path.join(root(), rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    path
  end

  defp gain_backup!(track, content \\ "original-bytes") do
    backup_rel = Path.join(["_Backups", "Gain", track.id, Uniq.UUID.uuid7(), track.rel_path])
    write_file(backup_rel, content)

    {:ok, _op} =
      Operations.record(%{
        track_id: track.id,
        kind: :gain,
        status: :applied,
        from: "3.5",
        to: backup_rel,
        batch_id: Uniq.UUID.uuid7()
      })

    backup_rel
  end

  # The verdict follows the bytes at the path, as ffmpeg's does.
  defp judge_files do
    stub(IntegrityCheckerMock, :check, fn path ->
      case File.read(path) do
        {:ok, "damaged" <> _rest} -> {:error, {:corrupt, "Header missing"}}
        {:ok, _audio} -> :ok
        {:error, :enoent} -> {:error, :enoent}
      end
    end)
  end

  describe "check/1" do
    test "persists ok, corrupt, and missing-file verdicts" do
      track = insert(:track, status: :present, rel_path: "a.mp3")

      expect(IntegrityCheckerMock, :check, fn _path -> :ok end)
      assert {:ok, %{integrity_status: :ok, integrity_error: nil}} = Rescue.check(track)

      expect(IntegrityCheckerMock, :check, fn _path -> {:error, {:corrupt, "bad frame"}} end)
      assert {:ok, checked} = Rescue.check(track)
      assert checked.integrity_status == :corrupt
      assert checked.integrity_error == "bad frame"
      assert checked.integrity_checked_at

      expect(IntegrityCheckerMock, :check, fn _path -> {:error, :enoent} end)
      assert {:ok, %{integrity_status: :missing_file}} = Rescue.check(track)
    end

    test "an unjudged file keeps its stored verdict and broadcasts nothing" do
      :ok = Rescue.subscribe()
      track = insert(:track, status: :present, rel_path: "ok.mp3", integrity_status: :ok)

      for reason <- [:timeout, :tool_missing, "port died"] do
        expect(IntegrityCheckerMock, :check, fn _path -> {:error, {:unchecked, reason}} end)
        assert {:error, {:unchecked, ^reason}} = Rescue.check(track)
      end

      assert %{integrity_status: :ok, integrity_error: nil} = Library.Tracks.get(track.id)
      refute_receive {:integrity_checked, _id}, 50
    end

    test "broadcasts the verdict for the live census" do
      :ok = Rescue.subscribe()
      track = insert(:track, status: :present, rel_path: "b.mp3")

      expect(IntegrityCheckerMock, :check, fn _path -> :ok end)
      {:ok, _} = Rescue.check(track)

      assert_receive {:integrity_checked, id}
      assert id == track.id
    end
  end

  test "enqueue_check_all targets every present track" do
    present = insert(:track, status: :present, rel_path: "p.mp3")
    _quarantined = insert(:track, status: :quarantined, rel_path: "_Quarantine/q.mp3")

    assert {:ok, 1} = Rescue.enqueue_check_all()
    assert_enqueued(worker: IntegrityCheckWorker, args: %{track_id: present.id})

    # the job is still queued: a second request creates nothing and says so
    assert {:ok, 0} = Rescue.enqueue_check_all()
  end

  describe "reread/1" do
    setup do
      path = write_file("MPB/take.mp3", "original take")

      track =
        insert(:track,
          rel_path: "MPB/take.mp3",
          filename: "take.mp3",
          tag_title: "Título revisto",
          duration_ms: 180_000,
          content_sha256: Library.FileInfo.sha256(path)
        )

      judge_files()

      stub(AudioMock, :read_metadata, fn _ ->
        {:ok, %Metadata{duration_ms: 180_020, title: "Título do arquivo"}}
      end)

      %{track: track, path: path}
    end

    test "a file another program tagged is known again, and stays the same import", ctx do
      File.write!(ctx.path, "original take, tagged by another program")
      refute Library.known_bytes?(ctx.track, Library.FileInfo.sha256(ctx.path))

      assert {:ok, read} = Rescue.reread(ctx.track)
      assert read.content_sha256 == ctx.track.content_sha256
      assert read.file_size_bytes == File.stat!(ctx.path).size
      assert read.tag_title == "Título revisto"
      assert Library.known_bytes?(read, Library.FileInfo.sha256(ctx.path))
    end

    test "beats of bytes that are gone are measured again, known bytes keep theirs", ctx do
      {:ok, track} = Library.Tracks.update(ctx.track, %{beat_times_ms: [500, 1000]})
      assert {:ok, %{beat_times_ms: [500, 1000]}} = Rescue.reread(track)
      refute_enqueued(worker: AnalyzeWorker)

      File.write!(ctx.path, "original take, tagged by another program")
      assert {:ok, %{beat_times_ms: nil}} = Rescue.reread(track)
      assert_enqueued(worker: AnalyzeWorker, args: %{track_id: track.id})
    end

    test "beats still being read from the old bytes do not come back", ctx do
      File.write!(ctx.path, "original take, tagged by another program")

      expect(Beatgrid.Audio.AnalyzerMock, :analyze, fn _path ->
        {:ok, _} = Rescue.reread(Library.Tracks.get(ctx.track.id))
        {:ok, %{bpm: 90.0, key: 0, mode: 1, beats: [300, 967]}}
      end)

      assert {:snooze, 1} = perform_job(AnalyzeWorker, %{track_id: ctx.track.id})
      assert %{beat_times_ms: nil, bpm_detected: nil} = Library.Tracks.get(ctx.track.id)
    end

    test "a later change is not known until it is read too", ctx do
      File.write!(ctx.path, "original take, tagged by another program")
      assert {:ok, read} = Rescue.reread(ctx.track)
      File.write!(ctx.path, "something else")
      refute Library.known_bytes?(read, Library.FileInfo.sha256(ctx.path))
    end

    test "checking a broken file the DJ repaired elsewhere clears what the scan said of it",
         ctx do
      scanned = %{quality_issues: [:corrupt, :low_bitrate], integrity_status: :corrupt}
      {:ok, broken} = Library.Tracks.update(ctx.track, scanned)
      File.write!(ctx.path, "damaged, and still so")
      assert {:ok, %{integrity_status: :corrupt} = broken} = Rescue.check(broken)
      assert Library.Health.blocking_problem(broken) == :corrupt

      File.write!(ctx.path, "repaired in another program")
      stub(AudioMock, :read_metadata, fn _ -> {:error, :unreadable} end)
      assert {:ok, unread} = Rescue.check(broken)
      assert Library.Health.blocking_problem(unread) == :corrupt

      stub(AudioMock, :read_metadata, fn _ -> {:ok, %Metadata{duration_ms: 240_000}} end)
      assert {:ok, repaired} = Rescue.check(broken)
      assert Library.Health.blocking_problem(repaired) == nil
      assert repaired.quality_issues == [:low_bitrate]

      # Neither its bytes nor another length are taken in: they guard a deletion.
      assert repaired.duration_ms == 180_000
      refute Library.known_bytes?(repaired, Library.FileInfo.sha256(ctx.path))

      {:ok, unmeasured} = Library.Tracks.update(broken, %{duration_ms: nil})
      assert {:ok, %{duration_ms: 240_000}} = Rescue.check(unmeasured)
    end

    test "another recording, a damaged or absent file and a link are not taken in", ctx do
      stub(AudioMock, :read_metadata, fn _ -> {:ok, %Metadata{duration_ms: 240_000}} end)
      File.write!(ctx.path, "a longer song")
      assert {:error, :different_take} = Rescue.reread(ctx.track)

      stub(AudioMock, :read_metadata, fn _ -> {:ok, %Metadata{duration_ms: 180_000}} end)
      File.write!(ctx.path, "damaged")
      assert {:error, :copy_corrupt} = Rescue.reread(ctx.track)

      File.rename!(ctx.path, ctx.path <> ".real")
      assert {:error, :source_missing} = Rescue.reread(ctx.track)
      File.ln_s!(ctx.path <> ".real", ctx.path)
      assert {:error, :copy_changed} = Rescue.reread(ctx.track)

      assert %{written_sha256: nil, duration_ms: 180_000} = Library.Tracks.get(ctx.track.id)
    end

    test "the bytes of another track are not taken in", ctx do
      File.write!(ctx.path, "the other song")
      sha = Library.FileInfo.sha256(ctx.path)
      other = insert(:track, content_sha256: "imported", written_sha256: sha)
      assert {:error, :different_take} = Rescue.reread(ctx.track)

      {:ok, _} = Library.Tracks.delete(other)
      assert {:ok, %{written_sha256: ^sha}} = Rescue.reread(ctx.track)
    end

    test "a file still being written is not taken in", ctx do
      stub(IntegrityCheckerMock, :check, fn path ->
        File.write!(path, "still writing")
        :ok
      end)

      assert {:error, :copy_changed} = Rescue.reread(ctx.track)
      assert Library.Tracks.get(ctx.track.id).written_sha256 == nil
    end

    test "a header shorter than the length already decoded is the same recording", ctx do
      stub(AudioMock, :read_metadata, fn _ -> {:ok, %Metadata{duration_ms: 170_000}} end)
      stub(IntegrityCheckerMock, :check, fn _ -> {:ok, 180_000} end)
      File.write!(ctx.path, "tagged")
      assert {:ok, %{duration_ms: 180_000, integrity_status: :ok}} = Rescue.reread(ctx.track)

      # Never decoded before: the catalogue still holds what the short header said.
      {:ok, unchecked} = Library.Tracks.update(ctx.track, %{duration_ms: 170_000})
      assert {:ok, %{duration_ms: 180_000}} = Rescue.reread(unchecked)
    end
  end

  describe "damaged/0" do
    test "lists ghosts and corrupt tracks with backup availability" do
      with_backup =
        insert(:track,
          status: :present,
          rel_path: "Forró/com.mp3",
          integrity_status: :missing_file
        )

      gain_backup!(with_backup)

      no_backup =
        insert(:track, status: :present, rel_path: "Forró/sem.mp3", integrity_status: :corrupt)

      _healthy = insert(:track, status: :present, rel_path: "ok.mp3", integrity_status: :ok)

      damaged = Rescue.damaged()

      assert Enum.sort(Enum.map(damaged, &{&1.track.id, is_binary(&1.backup_rel)})) ==
               Enum.sort([{with_backup.id, true}, {no_backup.id, false}])

      %{backup_rel: rel} = Enum.find(damaged, &(&1.track.id == with_backup.id))
      assert String.starts_with?(rel, "_Backups/Gain/")
    end

    test "a backup whose file was pruned from disk counts as no backup" do
      track =
        insert(:track, status: :present, rel_path: "Forró/x.mp3", integrity_status: :corrupt)

      backup_rel = gain_backup!(track)
      File.rm!(Path.join(root(), backup_rel))

      assert [%{backup_rel: nil}] = Rescue.damaged()
    end
  end

  describe "restore_from_backup/1" do
    test "a file that became another recording during the check is not replaced" do
      path = write_file("a.mp3", "damaged")
      track = insert(:track, rel_path: "a.mp3", filename: "a.mp3", content_sha256: "before")
      gain_backup!(track)

      stub(IntegrityCheckerMock, :check, fn _path ->
        {:ok, _} =
          Library.Tracks.update(Library.Tracks.get(track.id), %{content_sha256: "after"})

        {:error, {:corrupt, "Header missing"}}
      end)

      assert {:error, :recording_changed} = Rescue.restore_from_backup(track)
      assert File.read!(path) == "damaged"
    end

    test "brings the file back, resets gain, and re-checks integrity" do
      track =
        insert(:track,
          status: :present,
          rel_path: "Forró/fantasma.mp3",
          integrity_status: :missing_file,
          gain_applied_db: 3.5
        )

      gain_backup!(track, "original-audio")

      expect(LoudnessMock, :measure, fn _path ->
        {:ok, %{lufs: -16.2, true_peak: -2.0, lra: 5.0}}
      end)

      judge_files()

      # The explicit restore finishes checking the recovered file even while a set is playing.
      :ok = QuietMode.activate()

      restored =
        try do
          assert {:ok, restored} = Rescue.restore_from_backup(track)
          restored
        after
          QuietMode.deactivate()
        end

      assert File.read!(Path.join(root(), track.rel_path)) == "original-audio"
      assert restored.integrity_status == :ok
      assert restored.gain_applied_db == nil
    end

    test "restores the backup offered in the census when two gains share a timestamp" do
      track = insert(:track, integrity_status: :corrupt)
      timestamp = ~U[2026-01-01 00:00:00Z]

      versions = [
        {"019b76da-a800-7000-8000-000000000001", "older"},
        {"019b76da-a800-7000-8000-000000000002", "newer"}
      ]

      for {id, name} <- versions do
        rel = "_Backups/Gain/#{track.id}/#{name}.mp3"
        write_file(rel, name)

        Repo.insert!(%Operations.Operation{
          id: id,
          track_id: track.id,
          kind: :gain,
          batch_id: Uniq.UUID.uuid7(),
          to: rel,
          inserted_at: timestamp
        })
      end

      assert [%{backup_rel: offered}] = Rescue.damaged()
      assert Path.basename(offered) == "newer.mp3"
      expect(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -16.2, true_peak: -2.0}} end)
      judge_files()
      assert {:ok, restored} = Rescue.restore_from_backup(track)
      assert File.read!(Path.join(root(), restored.rel_path)) == "newer"
    end

    test "a re-check that could not judge still reports the restore and queues the check" do
      track =
        insert(:track, status: :present, rel_path: "Forró/volta.mp3", integrity_status: :corrupt)

      gain_backup!(track, "original-audio")

      expect(LoudnessMock, :measure, fn _path ->
        {:ok, %{lufs: -16.2, true_peak: -2.0, lra: 5.0}}
      end)

      stub(IntegrityCheckerMock, :check, fn _path -> {:error, {:unchecked, :timeout}} end)

      assert {:ok, restored} = Rescue.restore_from_backup(track)
      assert File.read!(Path.join(root(), track.rel_path)) == "original-audio"
      assert restored.gain_applied_db == nil
      assert_enqueued(worker: IntegrityCheckWorker, args: %{track_id: track.id})
    end

    test "without a backup on disk it refuses instead of guessing" do
      track = insert(:track, status: :present, rel_path: "s.mp3", integrity_status: :corrupt)
      assert {:error, :no_backup} = Rescue.restore_from_backup(track)
    end

    test "a file put back by hand stays, whatever the old verdict says" do
      judge_files()
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -16.0, true_peak: -2.0, lra: 4.0}} end)

      for verdict <- [:corrupt, :missing_file] do
        track = insert(:track, rel_path: "Forró/#{verdict}.mp3", integrity_status: verdict)
        path = write_file(track.rel_path, "good-replacement")
        gain_backup!(track, "old-original")

        assert %{restored: 0, failed: 0} = Rescue.restore_from_backups([track.id])
        assert File.read!(path) == "good-replacement"
        assert Library.Tracks.get(track.id).integrity_status == :ok
        assert {:error, :file_healthy} = Rescue.restore_from_backup(track)
      end
    end

    test "the damaged file a backup replaces waits in the quarantine folder" do
      judge_files()
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}} end)

      track =
        insert(:track,
          rel_path: "Forró/ruim.mp3",
          integrity_status: :corrupt,
          gain_applied_db: 6.0,
          gain_applied_at: ~U[2026-01-01 00:00:00Z]
        )

      path = write_file(track.rel_path, "damaged-current")
      gain_backup!(track, "original-audio")

      assert %{restored: 1, failed: 0} = Rescue.restore_from_backups([track.id])
      assert File.read!(path) == "original-audio"
      assert File.read!(Path.join(root(), "_Quarantine/ruim.mp3")) == "damaged-current"
    end

    test "a backup that is damaged too neither replaces the file nor counts as restored" do
      judge_files()
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}} end)

      track =
        insert(:track,
          rel_path: "Forró/ruim.mp3",
          integrity_status: :corrupt,
          gain_applied_db: 6.0,
          gain_applied_at: ~U[2026-01-01 00:00:00Z]
        )

      path = write_file(track.rel_path, "damaged-current")
      gain_backup!(track, "damaged-backup")

      assert %{restored: 0, failed: 1} = Rescue.restore_from_backups([track.id])
      assert File.read!(path) == "damaged-current"
      assert Library.Tracks.get(track.id).gain_applied_db == 6.0
    end

    test "undoing the gain of a damaged track drops the verdict of the replaced file" do
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}} end)

      track =
        insert(:track,
          rel_path: "Forró/ruim.mp3",
          integrity_status: :corrupt,
          integrity_error: "Header missing"
        )

      write_file(track.rel_path, "damaged-current")
      gain_backup!(track, "original-audio")

      gain = Operations.latest_gain_operation(track.id)
      assert :undone = Operations.undo_operation(gain)
      assert %{integrity_status: :unchecked, integrity_error: nil} = Library.Tracks.get(track.id)
      assert File.read!(Path.join(root(), "_Quarantine/ruim.mp3")) == "damaged-current"
    end

    test "with no file left a damaged backup comes back, but not as a success" do
      judge_files()
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}} end)
      track = insert(:track, rel_path: "Forró/sumida.mp3", integrity_status: :missing_file)
      gain_backup!(track, "damaged-backup")

      assert %{restored: 0, failed: 1} = Rescue.restore_from_backups([track.id])
      assert File.read!(Path.join(root(), track.rel_path)) == "damaged-backup"
      assert Library.Tracks.get(track.id).integrity_status == :corrupt
    end
  end

  test "restore-all queues the restorable tracks; the worker restores them and broadcasts" do
    restorable =
      insert(:track,
        status: :present,
        rel_path: "Forró/volta.mp3",
        integrity_status: :missing_file
      )

    gain_backup!(restorable)

    _stuck = insert(:track, status: :present, rel_path: "fica.mp3", integrity_status: :corrupt)

    expect(LoudnessMock, :measure, fn _path ->
      {:ok, %{lufs: -15.0, true_peak: -1.5, lra: 4.0}}
    end)

    judge_files()

    :ok = Rescue.subscribe()
    assert {:ok, 1} = Rescue.enqueue_restore_all()
    assert [%{args: %{"track_ids" => ids}} = job] = all_enqueued(worker: RestoreBackupsWorker)
    assert ids == [restorable.id]

    # still queued: a second click starts nothing
    assert {:error, :already_running} = Rescue.enqueue_restore_all()

    assert :ok = perform_job(RestoreBackupsWorker, job.args)
    assert_receive {:backups_restored, %{restored: 1, failed: 0}}
    assert [%{track: %{integrity_status: :corrupt}}] = Rescue.damaged()
  end

  test "a long-running restore excludes another restore until it finishes" do
    track = insert(:track, integrity_status: :corrupt)
    gain_backup!(track)

    assert {:ok, 1} = Rescue.enqueue_restore_all()
    assert [job] = all_enqueued(worker: RestoreBackupsWorker)

    running =
      job
      |> Ecto.Changeset.change(
        state: "executing",
        inserted_at: DateTime.add(DateTime.utc_now(), -120)
      )
      |> Repo.update!()

    assert {:error, :already_running} = Rescue.enqueue_restore_all()

    running |> Ecto.Changeset.change(state: "completed") |> Repo.update!()
    assert {:ok, 1} = Rescue.enqueue_restore_all()
  end

  test "restore-all with nothing restorable queues nothing" do
    insert(:track, status: :present, rel_path: "fica.mp3", integrity_status: :corrupt)

    assert {:ok, 0} = Rescue.enqueue_restore_all()
    refute_enqueued(worker: RestoreBackupsWorker)
  end

  test "a queued restore leaves quarantined and missing library entries alone" do
    quarantined = insert(:track, rel_path: "Forró/guardada.mp3", integrity_status: :corrupt)
    missing = insert(:track, rel_path: "Forró/sumida.mp3", integrity_status: :missing_file)
    write_file(quarantined.rel_path, "quarantine-bytes")
    gain_backup!(quarantined)
    gain_backup!(missing)

    assert {:ok, 2} = Rescue.enqueue_restore_all()
    assert [job] = all_enqueued(worker: RestoreBackupsWorker)
    assert {:ok, moved} = Library.quarantine(quarantined)
    assert {:ok, _missing} = Library.Tracks.update(missing, %{status: :missing})

    :ok = Rescue.subscribe()
    assert :ok = perform_job(RestoreBackupsWorker, job.args)
    assert File.read!(Path.join(root(), moved.rel_path)) == "quarantine-bytes"
    refute File.exists?(Path.join(root(), missing.rel_path))
    assert_receive {:backups_restored, %{restored: 0, failed: 0}}
  end

  test "a track that healed before its turn keeps its audio" do
    healed = insert(:track, status: :present, rel_path: "boa.mp3", integrity_status: :ok)
    write_file(healed.rel_path, "audio-bom")
    gain_backup!(healed, "backup-antigo")

    assert %{restored: 0, failed: 0} =
             Rescue.restore_from_backups([healed.id, Ecto.UUID.generate()])

    assert File.read!(Path.join(root(), healed.rel_path)) == "audio-bom"
  end

  describe "quarantine" do
    test "a row whose file left _Quarantine is flagged as a ghost" do
      insert(:track, status: :quarantined, rel_path: "_Quarantine/sumida.mp3")

      assert [%{file?: false}] = Rescue.quarantined()
    end

    test "quarantined/0 exposes the original path; restore returns the file and the row" do
      track = insert(:track, status: :quarantined, rel_path: "_Quarantine/dupla.mp3")
      write_file(track.rel_path, "quarantined-audio")
      File.mkdir_p!(Path.join(root(), "Forró"))

      {:ok, op} =
        Operations.record(%{
          track_id: track.id,
          kind: :quarantine,
          status: :applied,
          from: "Forró/dupla.mp3",
          to: track.rel_path,
          batch_id: Uniq.UUID.uuid7()
        })

      assert [%{restore_rel: "Forró/dupla.mp3"}] = Rescue.quarantined()
      assert File.exists?(Path.join(root(), track.rel_path))

      assert {:ok, restored} = Rescue.restore_from_quarantine(track)
      assert restored.status == :present
      # do_move never overwrites: the name may get a uniquifying suffix, but it
      # must land back in the original folder, out of _Quarantine.
      assert Path.dirname(restored.rel_path) == "Forró"
      assert File.exists?(Path.join(root(), restored.rel_path))
      refute File.exists?(Path.join(root(), "_Quarantine/dupla.mp3"))
      assert Repo.reload!(op).status == :undone
    end

    test "a repeated historical quarantine leaves the real move available for restoration" do
      track = insert(:track, status: :quarantined, rel_path: "_Quarantine/dupla.mp3")
      write_file(track.rel_path, "audio")

      move = %{
        track_id: track.id,
        kind: :quarantine,
        from: "Forró/dupla.mp3",
        to: track.rel_path,
        batch_id: Uniq.UUID.uuid7()
      }

      {:ok, original} = Operations.record(move)
      original |> Ecto.Changeset.change(inserted_at: ~U[2026-01-01 00:00:00Z]) |> Repo.update!()

      {:ok, _repeated} =
        Operations.record(%{move | from: track.rel_path, batch_id: Uniq.UUID.uuid7()})

      assert [%{restore_rel: "Forró/dupla.mp3"}] = Rescue.quarantined()
      assert {:ok, restored} = Rescue.restore_from_quarantine(track)
      assert restored.rel_path == "Forró/dupla.mp3"
      assert File.read!(Path.join(root(), restored.rel_path)) == "audio"
    end

    test "a quarantined row without an operation refuses the restore" do
      track = insert(:track, status: :quarantined, rel_path: "_Quarantine/orfa.mp3")
      assert {:error, :no_quarantine_origin} = Rescue.restore_from_quarantine(track)
    end
  end

  describe "adopting a present library copy" do
    setup do
      recording = [
        tag_artist: "Banda",
        tag_title: "Baile",
        norm_artist: "banda",
        norm_title: "baile",
        duration_ms: 180_000,
        beat_times_ms: Enum.map(1..300, &(&1 * 500))
      ]

      ghost =
        insert(
          :track,
          recording ++
            [
              rel_path: "Raiz/Baile.mp3",
              integrity_status: :missing_file,
              personal_note: "abre o baile",
              cue_points: [%{"ms" => 12_000, "type" => "intro"}],
              gold_status: :confirmed,
              rating: 9,
              bpm_manual: 120.0
            ]
        )

      {:ok, set} = Beatgrid.Sets.create("Sábado")
      {:ok, _} = Beatgrid.Sets.append(set, ghost)
      rel = "_Inbox/Baile.mp3"
      path = write_file(rel, "fresh copy")

      copy =
        insert(
          :track,
          recording ++
            [rel_path: rel, integrity_status: :ok, content_sha256: Library.FileInfo.sha256(path)]
        )

      judge_files()
      stub(AudioMock, :read_metadata, fn _ -> {:ok, %Metadata{duration_ms: 180_000}} end)
      %{ghost: ghost, copy: copy, path: path, dest: Path.join(root(), ghost.rel_path), set: set}
    end

    test "keeps the old ID, set position and DJ marks, undo returns the library row", ctx do
      assert [%{candidates: [%{source: :library, take: {:same, 100}, blocked: nil}]}] =
               Rescue.damaged()

      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert adopted.id == ctx.ghost.id
      assert adopted.rating == 9
      assert adopted.personal_note == "abre o baile"
      assert adopted.bpm_manual == 120.0
      assert adopted.gold_status == :confirmed
      assert adopted.cue_points == ctx.ghost.cue_points
      assert [%{position: 1}] = RecSetQuery.rows_for_track(adopted.id)
      assert Library.Tracks.get(ctx.copy.id).status == :missing
      assert File.read!(ctx.dest) == "fresh copy"
      refute File.exists?(ctx.path)

      assert {:ok, ghost} = Rescue.undo_adoption(adopted)
      assert ghost.integrity_status == :missing_file
      assert ghost.cue_points == ctx.ghost.cue_points
      assert Library.Tracks.get(ctx.copy.id).status == :present
      assert File.read!(ctx.path) == "fresh copy"
      refute File.exists?(ctx.dest)
    end

    test "shows alternatives but refuses another take, format or unverified source", ctx do
      for {attrs, blocked} <- [
            {%{duration_ms: 194_000}, :different_take},
            {%{duration_ms: 180_000, format: :m4a}, :format_mismatch},
            {%{format: :mp3, content_sha256: nil}, :unverified_copy}
          ] do
        {:ok, _} = Library.Tracks.update(Library.Tracks.get(ctx.copy.id), attrs)
        assert [%{blocked: ^blocked}] = Rescue.candidates(ctx.ghost)
        assert {:error, ^blocked} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      end

      refute File.exists?(ctx.dest)
      assert File.read!(ctx.path) == "fresh copy"
    end

    test "an analysis or a check that ends after Desfazer leaves the lost song's readings", ctx do
      judge_files()
      write_file("Raiz/Baile (2).mp3", "wrong take")
      {:ok, adopted} = Rescue.adopt(ctx.ghost, :folder, "Raiz/Baile (2).mp3")

      expect(Beatgrid.Audio.AnalyzerMock, :analyze, fn _path ->
        {:ok, _} = Rescue.undo_adoption(adopted)
        {:ok, %{bpm: 90.0, key: 0, mode: 1, beats: [300, 967]}}
      end)

      assert {:snooze, 1} = perform_job(AnalyzeWorker, %{track_id: adopted.id, prepare: true})

      ghost = Library.Tracks.get(adopted.id)
      assert ghost.beat_times_ms == ctx.ghost.beat_times_ms
      assert ghost.bpm_detected == ctx.ghost.bpm_detected

      {:ok, adopted} = Rescue.adopt(ghost, :folder, "Raiz/Baile (2).mp3")

      stub(IntegrityCheckerMock, :check, fn _path ->
        {:ok, _} = Rescue.undo_adoption(adopted)
        {:ok, 95_000}
      end)

      assert {:error, :recording_changed} = Rescue.check(Library.Tracks.get(adopted.id))

      assert %{integrity_status: :missing_file, duration_ms: 180_000} =
               Library.Tracks.get(adopted.id)
    end

    test "after Desfazer, importing the original again still repairs the song", ctx do
      judge_files()
      source = write_file("_Backups/original.mp3", "original")
      sha = Library.FileInfo.sha256(source)
      {:ok, ghost} = Library.Tracks.update(ctx.ghost, %{content_sha256: sha})
      write_file("Raiz/Baile (2).mp3", "wrong take")
      {:ok, adopted} = Rescue.adopt(ghost, :folder, "Raiz/Baile (2).mp3")
      {:ok, _} = Rescue.undo_adoption(adopted)

      assert %{imported: 1} =
               Library.import_files([%{"source_path" => source}], Uniq.UUID.uuid7())

      assert File.read!(ctx.dest) == "original"
    end

    test "won't retire a copy another set needs", ctx do
      {:ok, set} = Beatgrid.Sets.create("Domingo")
      {:ok, _} = Beatgrid.Sets.append(set, ctx.copy)
      assert [%{blocked: :in_set}] = Rescue.candidates(ctx.ghost)
      assert {:error, :in_set} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert [%{position: 1}] = RecSetQuery.rows_for_track(ctx.copy.id)
      assert File.read!(ctx.path) == "fresh copy"
    end

    test "a saved group queue still owns its copy, even without a set seat", ctx do
      {:ok, group} = SetGroups.create("Festa", :planner)
      {:ok, _} = SetGroups.link(group.id, ctx.set.id, nil, :planner)
      {:ok, session} = GroupSessions.start(group.id, :planner)
      [opener] = GroupSessions.entries(session)
      {:ok, _} = GroupSessions.replace(session, opener.track, ctx.copy, 1, :booth)

      assert {:error, :in_set} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert Enum.map(GroupSessions.entries(session), & &1.track.id) == [ctx.copy.id]
    end

    test "doesn't trust a preview after a same-size external replacement", ctx do
      assert [%{blocked: nil}] = Rescue.candidates(ctx.ghost)
      File.write!(ctx.path, "other copy")
      assert {:error, :copy_changed} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert File.read!(ctx.path) == "other copy"
      refute File.exists?(ctx.dest)
    end

    test "an underreported header cannot shorten a verified recording on adoption", ctx do
      stub(AudioMock, :read_metadata, fn _ -> {:ok, %Metadata{duration_ms: 170_000}} end)
      stub(IntegrityCheckerMock, :check, fn _ -> {:ok, 180_000} end)

      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert adopted.duration_ms == 180_000
      assert Library.Tracks.get(adopted.id).duration_ms == 180_000
      assert File.read!(ctx.dest) == "fresh copy"
      assert {:ok, _} = Rescue.undo_adoption(adopted)
      assert File.read!(ctx.path) == "fresh copy"
    end

    test "a header a little short of the decoded length is still the compared copy", ctx do
      {:ok, _} =
        Library.Tracks.update(Library.Tracks.get(ctx.copy.id), %{duration_ms: 178_500})

      stub(AudioMock, :read_metadata, fn _ -> {:ok, %Metadata{duration_ms: 178_500}} end)
      stub(IntegrityCheckerMock, :check, fn _ -> {:ok, 180_000} end)

      assert [%{blocked: nil}] = Rescue.candidates(ctx.ghost)
      assert {:ok, %{duration_ms: 180_000}} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert File.read!(ctx.dest) == "fresh copy"
    end

    test "the decoded length, not the header, decides whether it is the same take", ctx do
      {:ok, _} =
        Library.Tracks.update(Library.Tracks.get(ctx.copy.id), %{duration_ms: 181_500})

      stub(AudioMock, :read_metadata, fn _ -> {:ok, %Metadata{duration_ms: 181_500}} end)
      stub(IntegrityCheckerMock, :check, fn _ -> {:ok, 183_400} end)

      assert [%{blocked: nil}] = Rescue.candidates(ctx.ghost)
      assert {:error, :different_take} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      refute File.exists?(ctx.dest)
    end

    test "an unexpected decoded length invalidates the timing comparison", ctx do
      stub(IntegrityCheckerMock, :check, fn _ -> {:ok, 205_000} end)

      assert {:error, :copy_changed} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert File.read!(ctx.path) == "fresh copy"
      refute File.exists?(ctx.dest)
      assert Operations.list_by(track_id: ctx.ghost.id, kind: :adopt) == []
    end

    test "the decoder and scan must see the same file even if the digest matches", ctx do
      stub(IntegrityCheckerMock, :check, fn path ->
        File.rename!(path, path <> ".old")
        File.write!(path, "fresh copy")
        :ok
      end)

      assert {:error, :copy_changed} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert File.read!(ctx.path <> ".old") == "fresh copy"
      assert File.read!(ctx.path) == "fresh copy"
      refute File.exists?(ctx.dest)
      assert Operations.list_by(track_id: ctx.ghost.id, kind: :adopt) == []
    end

    test "the decoder cannot replace the compared bytes in place during verification", ctx do
      stub(IntegrityCheckerMock, :check, fn path ->
        File.write!(path, "other copy")
        :ok
      end)

      assert {:error, :copy_changed} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert File.read!(ctx.path) == "other copy"
      refute File.exists?(ctx.dest)
      assert Operations.list_by(track_id: ctx.ghost.id, kind: :adopt) == []
    end

    test "checks decoding again even after a healthy census", ctx do
      stub(IntegrityCheckerMock, :check, fn _ -> {:error, {:corrupt, "bad frame"}} end)
      assert {:error, :copy_corrupt} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      refute File.exists?(ctx.dest)
    end

    test "rolls back the operation and both rows if the copy vanishes during probing", ctx do
      stub(AudioMock, :read_metadata, fn path ->
        File.rename!(path, path <> ".moved")
        {:ok, %Metadata{duration_ms: 180_000}}
      end)

      assert {:error, _} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert File.read!(ctx.path <> ".moved") == "fresh copy"
      refute File.exists?(ctx.dest)
      assert Library.Tracks.get(ctx.ghost.id).integrity_status == :missing_file
      assert Library.Tracks.get(ctx.copy.id).status == :present
      assert Operations.list_by(track_id: ctx.ghost.id, kind: :adopt) == []
    end

    test "rechecks the destination after the slow check", ctx do
      stub(IntegrityCheckerMock, :check, fn _ ->
        write_file(ctx.ghost.rel_path, "it came back")
        :ok
      end)

      assert {:error, :path_occupied} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert File.read!(ctx.dest) == "it came back"
      assert File.read!(ctx.path) == "fresh copy"
      assert Library.Tracks.get(ctx.copy.id).status == :present
      assert Operations.list_by(track_id: ctx.ghost.id, kind: :adopt) == []
    end

    test "the transfer itself refuses an occupied destination after the vacancy check", ctx do
      {:ok, stat} = File.lstat(ctx.path, time: :posix)
      write_file(ctx.ghost.rel_path, "new arrival")

      assert {:error, :path_occupied} =
               Rescue.Transfer.move(ctx.copy.rel_path, ctx.ghost.rel_path, stat)

      assert File.read!(ctx.dest) == "new arrival"
      assert File.read!(ctx.path) == "fresh copy"
    end

    test "a copy the app levelled can take the missing file's place and go back", ctx do
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)

      stub(Beatgrid.Audio.GainApplierMock, :apply, fn path, _ ->
        File.write(path, "levelled copy")
      end)

      assert {:ok, _} = Beatgrid.Loudness.apply_gain(ctx.copy)
      assert [%{source: :library, blocked: nil}] = Rescue.candidates(ctx.ghost)
      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert File.read!(ctx.dest) == "levelled copy"

      assert {:ok, _ghost} = Rescue.undo_adoption(adopted)
      assert File.read!(ctx.path) == "levelled copy"
      # The import still recognizes the original it came from.
      assert %{status: :present, content_sha256: sha} = Library.Tracks.get(ctx.copy.id)
      assert sha == ctx.copy.content_sha256
    end

    test "a levelled copy replaced outside the app is still refused", ctx do
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)

      stub(Beatgrid.Audio.GainApplierMock, :apply, fn path, _ ->
        File.write(path, "levelled copy")
      end)

      assert {:ok, _} = Beatgrid.Loudness.apply_gain(ctx.copy)
      File.write!(ctx.path, "another song.")
      assert {:error, :copy_changed} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert File.read!(ctx.path) == "another song."
    end

    test "a swap undone by mistake can be done again", ctx do
      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert {:ok, ghost} = Rescue.undo_adoption(adopted)
      assert [%{source: :library, take: {:same, _}, blocked: nil}] = Rescue.candidates(ghost)
      assert {:ok, _} = Rescue.adopt(ghost, :library, ctx.copy.id)
      assert File.read!(ctx.dest) == "fresh copy"
    end

    test "a filed copy replaced outside the app is still refused", ctx do
      stub(Beatgrid.Tagging.Mock, :write_genre, fn path, genre ->
        File.write(path, "fresh copy|" <> genre)
      end)

      insert(:genre_folder, key: "forro", display_name: "Forró", dir_name: "Forró")
      {:ok, copy} = Library.Tracks.update(ctx.copy, %{filename: "Baile.mp3"})
      assert {:ok, filed, _} = Library.move_to_folder(copy, "forro")

      File.write!(Path.join(root(), filed.rel_path), "other copy")
      assert {:error, :copy_changed} = Rescue.adopt(ctx.ghost, :library, filed.id)
      refute File.exists?(ctx.dest)
    end

    test "trying a loose file and undoing it does not block the good library copy", ctx do
      rel = "Raiz/Baile (2).mp3"
      write_file(rel, "wrong take")
      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :folder, rel)
      assert {:ok, ghost} = Rescue.undo_adoption(adopted)

      assert %{take: {:same, _}, blocked: nil} =
               Enum.find(Rescue.candidates(ghost), &(&1.source == :library))

      assert {:ok, _} = Rescue.adopt(ghost, :library, ctx.copy.id)
    end

    test "undoing a swap gives the lost song its own measurements back", ctx do
      own = %{
        duration_ms: 180_900,
        bpm_detected: 119.5,
        camelot_detected: "8A",
        analyzed_at: ~U[2026-01-01 00:00:00Z]
      }

      {:ok, ghost} = Library.Tracks.update(ctx.ghost, own)
      assert {:ok, adopted} = Rescue.adopt(ghost, :library, ctx.copy.id)
      assert adopted.duration_ms == 180_000
      assert {:ok, back} = Rescue.undo_adoption(adopted)
      assert Map.take(back, Map.keys(own)) == own
      assert back.beat_times_ms == ctx.ghost.beat_times_ms
    end

    test "a disk without hard links still moves the copy, never over another file", ctx do
      {:ok, stat} = File.lstat(ctx.path, time: :posix)
      no_links = fn _from, _to -> {:error, :enotsup} end
      move = &Rescue.Transfer.move(ctx.copy.rel_path, ctx.ghost.rel_path, stat, &1)

      write_file(ctx.ghost.rel_path, "new arrival")
      assert {:error, :path_occupied} = move.(no_links)
      assert File.read!(ctx.dest) == "new arrival"

      File.rm!(ctx.dest)
      assert {:error, :eacces} = move.(fn _from, _to -> {:error, :eacces} end)
      assert :ok = move.(no_links)
      assert File.read!(ctx.dest) == "fresh copy"
      refute File.exists?(ctx.path)
    end

    test "a destination folder redirected outside the library cannot receive a copy", ctx do
      # Both roots stay inside ExUnit's temporary directory.
      outside = Path.join(ctx.tmp_dir, "outside")
      File.mkdir_p!(outside)
      Application.put_env(:beatgrid, :library_root, Path.join(ctx.tmp_dir, "records"))
      source = write_file(ctx.copy.rel_path, "fresh copy")
      File.ln_s!(outside, Path.join(root(), "Raiz"))

      assert {:error, :unsafe_folder} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert File.ls!(outside) == []
      assert File.read!(source) == "fresh copy"
      assert Library.Tracks.get(ctx.copy.id).status == :present
      assert Library.Tracks.get(ctx.ghost.id).integrity_status == :missing_file
      assert Operations.list_by(track_id: ctx.ghost.id, kind: :adopt) == []
    end

    test "a matching grid cannot carry a manual cue past the end of a shorter copy", ctx do
      cues = [%{"ms" => 179_000, "type" => "cue", "label" => "Saída"}]
      {:ok, ghost} = Library.Tracks.update(ctx.ghost, %{cue_points: cues})
      {:ok, _} = Library.Tracks.update(ctx.copy, %{duration_ms: 178_000})
      stub(AudioMock, :read_metadata, fn _ -> {:ok, %Metadata{duration_ms: 178_000}} end)

      assert {:error, :late_mark} = Rescue.adopt(ghost, :library, ctx.copy.id)
      assert [%{blocked: :late_mark}] = Rescue.candidates(ghost)
      assert Library.Tracks.get(ghost.id).cue_points == cues
      assert File.read!(ctx.path) == "fresh copy"
      refute File.exists?(ctx.dest)
    end

    test "a stale ghost cannot authorize a swap with an old beat grid", ctx do
      {:ok, _} = Library.Tracks.update(ctx.ghost, %{beat_times_ms: [200, 700, 1200]})
      assert {:error, :different_take} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      assert File.read!(ctx.path) == "fresh copy"
      refute File.exists?(ctx.dest)
    end

    test "a forced request cannot move the file during playback", ctx do
      :ok = QuietMode.activate()

      try do
        assert {:error, :sounding} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
        refute File.exists?(ctx.dest)
      after
        QuietMode.deactivate()
      end
    end

    test "undo refuses an external replacement of the adopted file", ctx do
      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      File.write!(ctx.dest, "other copy")
      assert {:error, :undo_failed} = Rescue.undo_adoption(adopted)
      assert File.read!(ctx.dest) == "other copy"
      refute File.exists?(ctx.path)
      assert Library.Tracks.get(ctx.copy.id).status == :missing
    end

    test "undo never overwrites the copy's old path", ctx do
      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :library, ctx.copy.id)
      File.write!(ctx.path, "new file")
      assert {:error, :undo_failed} = Rescue.undo_adoption(adopted)
      assert File.read!(ctx.path) == "new file"
      assert File.read!(ctx.dest) == "fresh copy"
      assert Library.Tracks.get(ctx.copy.id).status == :missing
    end
  end

  test "a song filed before its gain can be deleted after its backup is restored" do
    judge_files()
    stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)
    stub(Beatgrid.Audio.GainApplierMock, :apply, fn path, _ -> File.write(path, "levelled") end)
    path = write_file("Forró/x.mp3", "take|Forró")
    imported = :crypto.hash(:sha256, "take") |> Base.encode16(case: :lower)
    track = insert(:track, rel_path: "Forró/x.mp3", filename: "x.mp3", content_sha256: imported)

    Repo.insert!(%Operations.Operation{
      track_id: track.id,
      kind: :tag,
      to: "Forró",
      batch_id: Uniq.UUID.uuid7(),
      inserted_at: ~U[2026-01-01 00:00:00Z],
      updated_at: ~U[2026-01-01 00:00:00Z]
    })

    assert {:ok, _} = Beatgrid.Loudness.apply_gain(track)
    File.write!(path, "damaged")
    assert {:ok, restored} = Rescue.restore_from_backup(Library.Tracks.get(track.id))
    assert File.read!(path) == "take|Forró"
    assert {:ok, _} = Library.prepare_deletion(restored, Library.deletion_version(restored))
  end

  describe "ghost adoption" do
    setup do
      ghost =
        insert(:track,
          status: :present,
          tag_artist: "Edmilson Sanfoneiro",
          tag_title: "Agora Vou Dançar",
          norm_artist: "edmilson sanfoneiro",
          norm_title: "agora vou dancar",
          rel_path: "Forró Roots/Edmilson Sanfoneiro - Agora Vou Dançar.mp3",
          integrity_status: :missing_file,
          personal_note: "abre o baile",
          cue_points: [%{"ms" => 12_000, "type" => "intro"}]
        )

      {:ok, set} = Beatgrid.Sets.create("Baile")
      {:ok, _} = Beatgrid.Sets.append(set, ghost)

      twin =
        insert(:track,
          status: :quarantined,
          tag_artist: "Edmilson Sanfoneiro",
          tag_title: "Agora Vou Dançar",
          norm_artist: "edmilson sanfoneiro",
          norm_title: "agora vou dancar",
          rel_path: "_Quarantine/Edmilson Sanfoneiro - Agora Vou Dançar.mp3"
        )

      write_file(twin.rel_path, "the-real-audio")

      {:ok, _op} =
        Operations.record(%{
          track_id: twin.id,
          kind: :quarantine,
          from: ghost.rel_path,
          to: twin.rel_path,
          batch_id: Uniq.UUID.uuid7()
        })

      conflict =
        write_file(
          "Forró Roots/Edmilson Sanfoneiro - Agora Vou Dançar.sync-conflict-20260702-073009-OVVAN4O.mp3",
          "conflict-audio"
        )

      stub(AudioMock, :read_metadata, fn _path -> {:ok, %Metadata{duration_ms: 200_000}} end)
      %{ghost: ghost, twin: twin, set: set, conflict: conflict}
    end

    test "a ghost lists the quarantined twin and the files found beside it", ctx do
      write_file("Forró Roots/Edmilson Sanfoneiro - Agora Vou Dançar Comigo.mp3", "other song")
      catalogued = "Forró Roots/Edmilson Sanfoneiro - Agora Vou Dançar (2).mp3"
      write_file(catalogued, "another track's file")
      insert(:track, status: :present, rel_path: catalogued)

      assert [%{candidates: candidates}] = Rescue.damaged()

      assert [
               %{source: :quarantine, rel: "_Quarantine/" <> _, track: %{id: twin_id}},
               %{source: :folder, rel: "Forró Roots/" <> conflict, track: nil, size: 14}
             ] = candidates

      assert twin_id == ctx.twin.id
      assert conflict =~ "sync-conflict"
    end

    test "using the quarantined copy reconnects the ghost instead of creating a second track",
         ctx do
      expect(IntegrityCheckerMock, :check, fn _path -> :ok end)

      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :quarantine, ctx.twin.id)

      assert adopted.id == ctx.ghost.id
      assert adopted.rel_path == ctx.ghost.rel_path
      assert adopted.integrity_status == :ok
      assert adopted.personal_note == "abre o baile"
      assert adopted.cue_points == ctx.ghost.cue_points
      assert adopted.file_size_bytes == byte_size("the-real-audio")
      assert File.read!(Path.join(root(), ctx.ghost.rel_path)) == "the-real-audio"
      refute File.exists?(Path.join(root(), ctx.twin.rel_path))

      assert [only] = Library.Tracks.list_by(status: :present)
      assert only.id == ctx.ghost.id
      assert Rescue.quarantined() == []
      assert [%{track_id: seat}] = RecSetQuery.rows_for_track(ctx.ghost.id)
      assert seat == ctx.ghost.id
      # the sync-conflict copy that was not chosen stays exactly where it was
      assert File.read!(ctx.conflict) == "conflict-audio"
    end

    test "a quarantined song the app had levelled still repairs the missing one", ctx do
      judge_files()
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)
      stub(Beatgrid.Audio.GainApplierMock, :apply, fn path, _ -> File.write(path, "levelled") end)
      rel = "MPB/ao vivo.mp3"
      path = write_file(rel, "original take")

      song =
        insert(:track,
          status: :present,
          tag_artist: "Edmilson Sanfoneiro",
          tag_title: "Agora Vou Dançar",
          norm_artist: "edmilson sanfoneiro",
          norm_title: "agora vou dancar",
          rel_path: rel,
          filename: "ao vivo.mp3",
          content_sha256: Library.FileInfo.sha256(path)
        )

      assert {:ok, _} = Beatgrid.Loudness.apply_gain(song)

      assert {:ok, aside} =
               Library.quarantine_by_hand(Library.Tracks.get(song.id), Uniq.UUID.uuid7())

      assert {:ok, _} = Rescue.adopt(ctx.ghost, :quarantine, aside.id)
      assert File.read!(Path.join(root(), ctx.ghost.rel_path)) == "levelled"
    end

    test "a library folder that is a link to another disk can bring a copy back", ctx do
      disk = Path.join(ctx.tmp_dir, "disk")
      link = Path.join(ctx.tmp_dir, "DJ")
      File.mkdir_p!(disk)
      File.ln_s!(disk, link)
      Application.put_env(:beatgrid, :library_root, link)
      write_file(ctx.twin.rel_path, "the-real-audio")
      judge_files()

      assert {:ok, _} = Rescue.adopt(ctx.ghost, :quarantine, ctx.twin.id)
      assert File.read!(Path.join(root(), ctx.ghost.rel_path)) == "the-real-audio"
    end

    test "the reviewed quarantine recording cannot be swapped for other bytes of equal size",
         ctx do
      judge_files()
      file = Path.join(root(), ctx.twin.rel_path)
      inspected = Library.FileInfo.sha256(file)
      {:ok, _} = Library.Tracks.update(ctx.twin, %{content_sha256: inspected})
      assert [%{fixes: %{id: id}}] = Rescue.quarantined()
      assert id == ctx.ghost.id

      File.write!(file, "the-fake-audio")
      assert {:error, :copy_changed} = Rescue.adopt(ctx.ghost, :quarantine, ctx.twin.id)
      assert File.read!(file) == "the-fake-audio"
      refute File.exists?(Path.join(root(), ctx.ghost.rel_path))

      # Choosing it again, after being told it changed, is for the bytes there now.
      assert {:ok, _} = Rescue.adopt(ctx.ghost, :quarantine, ctx.twin.id)
      assert File.read!(Path.join(root(), ctx.ghost.rel_path)) == "the-fake-audio"
    end

    test "a prepared group queue keeps the song when its copy is adopted", ctx do
      expect(IntegrityCheckerMock, :check, fn _path -> :ok end)
      {:ok, group} = SetGroups.create("Sexta", :planner)
      {:ok, _} = SetGroups.link(group.id, ctx.set.id, nil, :planner)
      {:ok, session} = GroupSessions.start(group.id, :planner)
      [opener] = GroupSessions.entries(session)
      {:ok, _} = GroupSessions.replace(session, opener.track, ctx.twin, 1, :booth)

      assert {:ok, _} = Rescue.adopt(ctx.ghost, :quarantine, ctx.twin.id)

      assert Enum.map(GroupSessions.entries(session), & &1.track.id) == [ctx.ghost.id]
    end

    test "restoring the quarantined twin to its origin repairs the ghost too", ctx do
      expect(IntegrityCheckerMock, :check, fn _path -> :ok end)

      assert [%{verdict: :fixes, fixes: %{id: ghost_id}}] = Rescue.quarantined()
      assert ghost_id == ctx.ghost.id
      assert {:ok, restored} = Rescue.restore_from_quarantine(ctx.twin)
      assert restored.id == ctx.ghost.id
      assert [_only] = Library.Tracks.list_by(status: :present)
      assert Path.wildcard(Path.join(root(), "Forró Roots/*(2)*")) == []
    end

    test "a sync-conflict copy is moved into place and the adoption can be undone", ctx do
      rel = Path.relative_to(ctx.conflict, root())
      expect(IntegrityCheckerMock, :check, fn _path -> :ok end)

      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :folder, rel)
      assert File.read!(Path.join(root(), adopted.rel_path)) == "conflict-audio"
      refute File.exists?(ctx.conflict)
      # the quarantined twin was not chosen: untouched
      assert File.exists?(Path.join(root(), ctx.twin.rel_path))

      [op] = Operations.list_by(track_id: adopted.id, kind: :adopt)
      assert :undone = Operations.undo_operation(op)
      assert File.read!(ctx.conflict) == "conflict-audio"
      refute File.exists?(Path.join(root(), adopted.rel_path))
      assert %{integrity_status: :missing_file} = Library.Tracks.get(adopted.id)
    end

    test "a fresh scan cannot give an unrelated recording the adopted copy's return path", ctx do
      judge_files()
      rel = Path.relative_to(ctx.conflict, root())
      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :folder, rel)
      path = Path.join(root(), adopted.rel_path)
      File.write!(path, "another-source")
      assert {:ok, %{failed: []}} = Library.Scanner.scan(root(), mark_missing: true)
      current = Library.Tracks.get(adopted.id)
      assert current.content_sha256 == Library.FileInfo.sha256(path)
      refute current.content_sha256 == adopted.content_sha256

      assert {:error, :undo_failed} = Rescue.undo_adoption(current)
      assert File.read!(path) == "another-source"
      refute File.exists?(ctx.conflict)
    end

    test "a legacy folder adoption without evidence cannot borrow the latest scan", ctx do
      judge_files()
      rel = Path.relative_to(ctx.conflict, root())
      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :folder, rel)
      [op] = Operations.list_by(track_id: adopted.id, kind: :adopt)

      op |> Ecto.Changeset.change(recording_sha256: nil, recorded_order: nil) |> Repo.update!()

      assert :failed = Operations.undo_operation(op)
      assert File.read!(Path.join(root(), adopted.rel_path)) == "conflict-audio"
      refute File.exists?(ctx.conflict)
    end

    test "undo cannot send a different file back to the conflict folder", ctx do
      rel = Path.relative_to(ctx.conflict, root())
      judge_files()
      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :folder, rel)
      path = Path.join(root(), adopted.rel_path)
      File.write!(path, "another source")
      assert {:error, :undo_failed} = Rescue.undo_adoption(adopted)
      assert File.read!(path) == "another source"
      refute File.exists?(ctx.conflict)
    end

    test "remeasuring a restored backup cannot let undo return it as the folder copy", ctx do
      gain_backup!(ctx.ghost, "lost-original")
      judge_files()
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}} end)

      rel = Path.relative_to(ctx.conflict, root())
      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :folder, rel)
      assert :undone = Operations.undo_operation(Operations.latest_gain_operation(adopted.id))
      restored = Library.Tracks.get(adopted.id)
      assert {:ok, measured} = Beatgrid.Loudness.measure_track(restored)
      assert measured.loudness_measurement_origin == :library_file
      assert {:error, :undo_failed} = Rescue.undo_adoption(measured)
      assert File.read!(Path.join(root(), measured.rel_path)) == "lost-original"
      refute File.exists?(ctx.conflict)
    end

    test "a cached undo cannot return a backup after repairing a broken adoption", ctx do
      gain_backup!(ctx.ghost, "lost-original")
      judge_files()
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}} end)

      rel = Path.relative_to(ctx.conflict, root())
      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :folder, rel)
      [old] = Operations.list_by(track_id: adopted.id, kind: :adopt)
      path = Path.join(root(), adopted.rel_path)
      File.write!(path, "damaged")
      assert {:ok, restored} = Rescue.restore_from_backup(adopted)
      assert {:ok, _} = Beatgrid.Loudness.measure_track(restored)
      assert :failed = Operations.undo_operation(old)
      assert File.read!(path) == "lost-original"
      refute File.exists?(ctx.conflict)
    end

    test "undoing a later gain restores this adoption's own original and return path", ctx do
      judge_files()
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)
      stub(Beatgrid.Audio.GainApplierMock, :apply, fn path, _ -> File.write(path, "levelled") end)

      rel = Path.relative_to(ctx.conflict, root())
      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :folder, rel)
      assert {:ok, _} = Beatgrid.Loudness.apply_gain(adopted)
      assert :undone = Operations.undo_operation(Operations.latest_gain_operation(adopted.id))
      assert {:ok, ghost} = Rescue.undo_adoption(adopted)
      assert ghost.content_sha256 == nil
      assert File.read!(ctx.conflict) == "conflict-audio"
      refute File.exists?(Path.join(root(), adopted.rel_path))
    end

    # Every permutation runs, in the order picked by the ExUnit seed. The JS
    # client may keep the original rows for either Undo across every step.
    steps = [:rescan, :external, :undo_adoption, :undo_gain]

    for first <- steps, second <- steps -- [first], third <- steps -- [first, second] do
      order = [first, second, third] ++ (steps -- [first, second, third])

      @tag order: order
      test "recordings survive #{inspect(order)}", ctx do
        judge_files()
        stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0}} end)

        stub(Beatgrid.Audio.GainApplierMock, :apply, fn path, _ ->
          File.write(path, "levelled")
        end)

        rel = Path.relative_to(ctx.conflict, root())
        assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :folder, rel)
        [adoption] = Operations.list_by(track_id: adopted.id, kind: :adopt)
        assert {:ok, _} = Beatgrid.Loudness.apply_gain(adopted)
        [gain] = Operations.list_by(track_id: adopted.id, kind: :gain)
        path = Path.join(root(), adopted.rel_path)

        Enum.reduce(ctx.order, ["conflict-audio", "the-real-audio"], fn step, expected ->
          case step do
            :rescan -> assert {:ok, %{failed: []}} = Library.Scanner.scan(root())
            :undo_adoption -> Operations.undo_operation(adoption)
            :undo_gain -> Operations.undo_operation(gain)
            :external -> File.write!(path, "external-audio")
          end

          retained = if step == :external, do: ["external-audio" | expected], else: expected
          audio = root() |> Path.join("**/*.mp3") |> Path.wildcard() |> Enum.map(&File.read!/1)
          assert retained -- audio == [], "lost a recording at #{step} in #{inspect(ctx.order)}"
          if File.exists?(ctx.conflict), do: assert(File.read!(ctx.conflict) == "conflict-audio")
          retained
        end)
      end
    end

    test "the adopted copy gets its own volume, not the lost file's", ctx do
      gain_backup!(ctx.ghost, "lost-original")

      {:ok, ghost} =
        Library.Tracks.update(ctx.ghost, %{
          loudness_lufs: -14.0,
          true_peak_dbtp: -2.0,
          loudness_attempted_at: ~U[2026-01-01 00:00:00Z],
          original_loudness_lufs: -20.0,
          gain_applied_db: 6.0,
          gain_applied_at: ~U[2026-01-01 00:00:00Z]
        })

      judge_files()
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}} end)

      stub(AudioMock, :read_metadata, fn path ->
        lost? = File.read!(path) == "lost-original"
        {:ok, %Metadata{duration_ms: if(lost?, do: 180_000, else: 230_000)}}
      end)

      assert {:ok, adopted} = Rescue.adopt(ghost, :quarantine, ctx.twin.id)
      assert %{integrity_status: :ok, loudness_lufs: nil, gain_applied_at: nil} = adopted
      assert %{original_loudness_lufs: nil, gain_applied_db: nil} = adopted
      assert [job] = all_enqueued(worker: LoudnessWorker)
      assert :ok = perform_job(LoudnessWorker, job.args)
      assert [%{id: pending}] = Beatgrid.Loudness.gain_pending()
      assert pending == ghost.id

      # the lost file's gain can still be undone, and the adopted copy survives it
      {:ok, _} = Library.Tracks.update(Library.Tracks.get(ghost.id), %{beat_times_ms: [0, 612]})
      gain = Operations.latest_gain_operation(ghost.id)
      assert :undone = Operations.undo_operation(gain)
      assert File.read!(Path.join(root(), ghost.rel_path)) == "lost-original"

      # and the copy's length and beats leave with it
      assert %{duration_ms: 180_000, beat_times_ms: nil, loudness_lufs: -20.0} =
               Library.Tracks.get(ghost.id)

      # its old name in quarantine still belongs to the entry it came from
      aside = "_Quarantine/Edmilson Sanfoneiro - Agora Vou Dançar (2).mp3"
      assert File.read!(Path.join(root(), aside)) == "the-real-audio"
      assert {:error, :undo_failed} = Rescue.undo_adoption(Library.Tracks.get(ghost.id))
      assert File.read!(Path.join(root(), ghost.rel_path)) == "lost-original"
      assert File.read!(Path.join(root(), aside)) == "the-real-audio"
      refute File.exists?(Path.join(root(), ctx.twin.rel_path))
    end

    test "a playability check after undo cannot identify a new recording for deletion", ctx do
      judge_files()
      rel = Path.relative_to(ctx.conflict, root())
      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :folder, rel)
      assert {:ok, ghost} = Rescue.undo_adoption(adopted)
      path = Path.join(root(), ghost.rel_path)
      File.write!(path, "different recording")

      assert {:ok, checked} = Rescue.check(ghost)
      assert %{integrity_status: :ok, content_sha256: nil} = checked

      assert {:error, :different_take} =
               Library.prepare_deletion(checked, Library.deletion_version(checked))

      assert {:error, :different_take} = Library.hard_delete(checked)
      assert File.read!(path) == "different recording"
      assert File.read!(ctx.conflict) == "conflict-audio"
    end

    test "undoing an adoption takes the copy's size and volume with it", ctx do
      judge_files()
      stub(LoudnessMock, :measure, fn _ -> {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}} end)

      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :quarantine, ctx.twin.id)
      assert {:ok, _measured} = Beatgrid.Loudness.measure_track(adopted)
      assert {:ok, ghost} = Rescue.undo_adoption(adopted)

      assert %{integrity_status: :missing_file, loudness_lufs: nil} = ghost
      assert %{content_sha256: nil, file_size_bytes: nil} = ghost
    end

    test "undoing gives the quarantined copy its own entry back", ctx do
      judge_files()

      # Another name and no recorded origin: only its entry leads to this file.
      copy =
        insert(:track,
          status: :quarantined,
          tag_artist: "Edmilson Sanfoneiro",
          tag_title: "Agora Vou Dançar",
          norm_artist: "edmilson sanfoneiro",
          norm_title: "agora vou dancar",
          rel_path: "_Quarantine/9bZkp7q19f0.mp3",
          rating: 9,
          personal_note: "ao vivo"
        )

      write_file(copy.rel_path, "live audio")

      assert {:ok, adopted} = Rescue.adopt(ctx.ghost, :quarantine, copy.id)
      refute Enum.any?(Rescue.quarantined(), &(&1.track.id == copy.id))
      refute Enum.any?(Library.Tracks.list_by(status: :present), &(&1.id == copy.id))

      assert {:ok, _ghost} = Rescue.undo_adoption(adopted)

      assert %{track: back, file?: true} =
               Enum.find(Rescue.quarantined(), &(&1.track.id == copy.id))

      assert {back.rel_path, back.rating, back.personal_note} == {copy.rel_path, 9, "ao vivo"}

      # and it can be chosen again
      assert {:ok, _} = Rescue.adopt(Library.Tracks.get(ctx.ghost.id), :quarantine, copy.id)
    end

    test "the adopted copy is measured again and keeps only what the DJ wrote", ctx do
      judge_files()

      stub(AudioMock, :read_metadata, fn _path ->
        {:ok, %Metadata{duration_ms: 230_000, bitrate_kbps: 192, sample_rate_hz: 48_000}}
      end)

      by_hand = %{"ms" => 12_000, "type" => "intro", "source" => "manual"}
      sung = %{"ms" => 30_000, "type" => "outro", "source" => "auto"}
      sung = Library.Marker.with_vocal(sung, "Vem dançar")
      exit_point = %{"ms" => 195_000, "type" => "outro", "source" => "auto", "drop_db" => 9.0}

      {:ok, ghost} =
        Library.Tracks.update(ctx.ghost, %{
          duration_ms: 200_000,
          bitrate_kbps: 320,
          beat_times_ms: [0, 500],
          bpm_detected: 120.0,
          camelot_detected: "8A",
          analyzed_at: ~U[2026-01-01 00:00:00Z],
          bpm_manual: 98.0,
          camelot_manual: "5A",
          cue_points: [by_hand, sung, exit_point]
        })

      assert {:ok, adopted} = Rescue.adopt(ghost, :quarantine, ctx.twin.id)

      assert %{duration_ms: 230_000, bitrate_kbps: 192, sample_rate_hz: 48_000} = adopted
      assert %{beat_times_ms: nil, bpm_detected: nil, camelot_detected: nil} = adopted
      assert %{analyzed_at: nil, bpm_manual: 98.0, camelot_manual: "5A"} = adopted
      assert [^by_hand, phrase] = adopted.cue_points
      assert Library.Marker.vocal_label(phrase) == "Vem dançar"
      assert Library.Marker.outro(adopted) == nil

      # beats, lyrics and markers follow; the volume waits for the DJ as before
      assert [%{args: %{"prepare" => true}}] = all_enqueued(worker: AnalyzeWorker)
      assert [%{args: loudness}] = all_enqueued(worker: LoudnessWorker)
      refute loudness["prepare"]

      # the copy leaves with its measurements, and the lost recording gets its own back
      {:ok, _} = Library.Tracks.update(adopted, %{beat_times_ms: [0, 612], bpm_detected: 98.0})
      assert {:ok, ghost} = Rescue.undo_adoption(adopted)
      assert %{beat_times_ms: [0, 500], bpm_detected: 120.0, duration_ms: 200_000} = ghost
      assert %{content_sha256: nil, bitrate_kbps: nil, integrity_status: :missing_file} = ghost
      assert by_hand in ghost.cue_points
    end

    test "refuses a file that is not one of the ghost's candidates", ctx do
      write_file("Forró/outra.mp3", "x")
      assert {:error, :no_candidate} = Rescue.adopt(ctx.ghost, :folder, "Forró/outra.mp3")
      assert {:error, :no_candidate} = Rescue.adopt(ctx.ghost, :folder, "../fora.mp3")
      assert File.exists?(Path.join(root(), "Forró/outra.mp3"))
    end
  end

  describe "quarantine triage" do
    test "each copy gets the verdict that says whether it should come back" do
      playing =
        insert(:track,
          status: :present,
          tag_artist: "Djavan",
          tag_title: "Flor de Lis",
          norm_artist: "djavan",
          norm_title: "flor de lis",
          rel_path: "MPB/Djavan - Flor de Lis.mp3"
        )

      write_file(playing.rel_path, "x")

      dup =
        insert(:track,
          status: :quarantined,
          tag_artist: "Djavan",
          tag_title: "Flor de Lis",
          norm_artist: "djavan",
          norm_title: "flor de lis",
          rel_path: "_Quarantine/Djavan - Flor de Lis (2).mp3"
        )

      only = insert(:track, status: :quarantined, rel_path: "_Quarantine/Ponteio.mp3")
      orphan = insert(:track, status: :quarantined, rel_path: "_Quarantine/FESTA.mp3")

      for {track, from} <- [{dup, "MPB/Djavan - Flor de Lis.mp3"}, {only, "Forró/Ponteio.mp3"}] do
        write_file(track.rel_path, "audio")

        {:ok, _} =
          Operations.record(%{
            track_id: track.id,
            kind: :quarantine,
            from: from,
            to: track.rel_path,
            batch_id: Uniq.UUID.uuid7()
          })
      end

      verdicts =
        Map.new(Rescue.quarantined(), &{&1.track.id, {&1.verdict, &1.twin && &1.twin.id}})

      assert verdicts[dup.id] == {:duplicate, playing.id}
      assert verdicts[only.id] == {:only, nil}
      assert verdicts[orphan.id] == {:unknown, nil}

      assert {:ok, %{to: "MPB/Djavan - Flor de Lis.mp3", final: final, occupied_by: occupant}} =
               Rescue.preview_restore(dup)

      assert final == "MPB/Djavan - Flor de Lis (2).mp3"
      assert occupant.id == playing.id
      assert {:error, :no_quarantine_origin} = Rescue.preview_restore(orphan)
    end

    test "a copy without origin goes to the chosen folder and can be sent back" do
      insert(:genre_folder, key: "forro", dir_name: "Forró")
      orphan = insert(:track, status: :quarantined, rel_path: "_Quarantine/FESTA.mp3")
      write_file(orphan.rel_path, "audio")

      assert "Forró" in Rescue.destinations()
      assert {:error, :unknown_folder} = Rescue.restore_from_quarantine(orphan, "../fora")
      assert {:ok, restored} = Rescue.restore_from_quarantine(orphan, "Forró")
      assert restored.rel_path == "Forró/FESTA.mp3"
      assert restored.status == :present

      assert {:ok, back} = Rescue.requarantine(restored)
      assert back.status == :quarantined
      assert [%{restore_rel: "Forró/FESTA.mp3"}] = Rescue.quarantined()
    end

    test "restore_many restores what it can and names what it could not" do
      ok = insert(:track, status: :quarantined, rel_path: "_Quarantine/a.mp3")
      write_file(ok.rel_path, "audio")
      orphan = insert(:track, status: :quarantined, rel_path: "_Quarantine/b.mp3")
      write_file(orphan.rel_path, "audio")

      {:ok, _} =
        Operations.record(%{
          track_id: ok.id,
          kind: :quarantine,
          from: "Forró/a.mp3",
          to: ok.rel_path,
          batch_id: Uniq.UUID.uuid7()
        })

      assert %{restored: [%{rel_path: "Forró/a.mp3"}], failed: [{failed_id, _reason}]} =
               Rescue.restore_many([ok.id, orphan.id])

      assert failed_id == orphan.id
    end
  end
end
