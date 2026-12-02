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
  alias Beatgrid.Library
  alias Beatgrid.Operations
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Rescue
  alias Beatgrid.Workers.{IntegrityCheckWorker, RestoreBackupsWorker}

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

      expect(IntegrityCheckerMock, :check, fn _path -> :ok end)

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
      expect(IntegrityCheckerMock, :check, fn _ -> :ok end)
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

      expect(IntegrityCheckerMock, :check, fn _path -> {:error, {:unchecked, :timeout}} end)

      assert {:ok, restored} = Rescue.restore_from_backup(track)
      assert File.read!(Path.join(root(), track.rel_path)) == "original-audio"
      assert restored.gain_applied_db == nil
      assert_enqueued(worker: IntegrityCheckWorker, args: %{track_id: track.id})
    end

    test "without a backup on disk it refuses instead of guessing" do
      track = insert(:track, status: :present, rel_path: "s.mp3", integrity_status: :corrupt)
      assert {:error, :no_backup} = Rescue.restore_from_backup(track)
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

    expect(IntegrityCheckerMock, :check, fn _path -> :ok end)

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
end
