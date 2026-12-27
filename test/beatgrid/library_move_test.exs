defmodule Beatgrid.LibraryMoveTest do
  # async: false — moves touch disk and override :library_root; set_mox_global
  # so the move's Tagging write reaches the stub from the LiveView-less call.
  use Beatgrid.DataCase, async: false

  alias Beatgrid.Library
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Operations

  setup :set_mox_global
  setup :isolate_library_root

  setup tags do
    if root = tags[:tmp_dir] do
      File.mkdir_p!(Path.join(root, "_Inbox"))
    end

    # The genre tag write goes through the Tagging.Writer port (mocked).
    stub(Beatgrid.Tagging.Mock, :write_genre, fn _path, _genre -> :ok end)
    :ok
  end

  describe "move_to_folder/2" do
    @tag :tmp_dir
    test "moves the file, updates the track, records an undoable op, writes the tag", %{
      tmp_dir: root
    } do
      insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
      insert(:genre_folder, key: "forro", display_name: "Forró", dir_name: "Forró")
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/x.mp3"), "bytes")

      track =
        insert(:track,
          status: :present,
          rel_path: "MPB/x.mp3",
          filename: "x.mp3",
          genre_folder: "mpb",
          tag_genre: "MPB"
        )

      test_pid = self()

      stub(Beatgrid.Tagging.Mock, :write_genre, fn path, genre ->
        send(test_pid, {:genre_written, Path.basename(Path.dirname(path)), genre})
        :ok
      end)

      assert {:ok, moved, batch_id} = Library.move_to_folder(track, "forro")
      assert moved.genre_folder == "forro"
      assert moved.rel_path == "Forró/x.mp3"
      assert File.exists?(Path.join(root, "Forró/x.mp3"))
      refute File.exists?(Path.join(root, "MPB/x.mp3"))

      assert_received {:genre_written, "Forró", "Forró"}
      assert [move, tag] = Operations.list_by(batch_id: batch_id) |> Enum.sort_by(& &1.kind)
      assert move.kind == :move
      assert move.suggestion_id == nil
      assert move.from == "MPB/x.mp3"
      assert move.to == "forro"
      assert {tag.kind, tag.from, tag.to} == {:tag, "MPB", "Forró"}

      # the move and its genre tag are undoable through the operations log
      assert {:ok, %{undone: 2, failed: 0}} = Operations.undo_batch(batch_id)
      assert_received {:genre_written, _folder, "MPB"}
      assert Tracks.get(track.id).tag_genre == "MPB"
      assert Tracks.get(track.id).genre_folder == "mpb"
      assert File.exists?(Path.join(root, "MPB/x.mp3"))
      refute File.exists?(Path.join(root, "Forró/x.mp3"))
    end

    @tag :tmp_dir
    test "out-of-order undo leaves both moves and tags intact until their turn", %{tmp_dir: root} do
      track = movable_track!(root)
      assert {:ok, _, first} = Library.move_to_folder(track, "mpb")
      assert {:ok, _, second} = Library.move_to_folder(Tracks.get(track.id), "forro")

      assert [old_tag] = Operations.list_by(batch_id: first, kind: :tag)
      assert :failed = Operations.undo_operation(old_tag)
      assert {:ok, %{undone: 0, failed: 2}} = Operations.undo_batch(first)
      assert File.read!(Path.join(root, "Forró/x.mp3")) == "audio|Forró"
      assert %{rel_path: "Forró/x.mp3", tag_genre: "Forró"} = Tracks.get(track.id)

      for batch <- [first, second],
          do: assert([_, _] = Operations.list_by(batch_id: batch, status: :applied))

      assert {:ok, %{undone: 2, failed: 0}} = Operations.undo_batch(second)
      assert File.read!(Path.join(root, "MPB/x.mp3")) == "audio|MPB"
      assert %{rel_path: "MPB/x.mp3", tag_genre: "MPB"} = Tracks.get(track.id)

      other = insert(:track, rel_path: track.rel_path, filename: track.filename)
      File.write!(Path.join(root, other.rel_path), "other audio")
      assert {:ok, %{undone: 2, failed: 0}} = Operations.undo_batch(first)
      assert %{rel_path: "_Inbox/x (2).mp3", tag_genre: "custom"} = Tracks.get(track.id)
      assert File.read!(Path.join(root, "_Inbox/x (2).mp3")) == "audio|custom"
      assert File.read!(Path.join(root, Tracks.get(other.id).rel_path)) == "other audio"

      for batch <- [first, second],
          do: assert([_, _] = Operations.list_by(batch_id: batch, status: :undone))
    end

    @tag :tmp_dir
    test "returning to the same destination does not revive an earlier move", %{tmp_dir: root} do
      track = movable_track!(root)
      assert {:ok, _, first} = Library.move_to_folder(track, "mpb")
      assert {:ok, _, _middle} = Library.move_to_folder(Tracks.get(track.id), "forro")
      assert {:ok, _, latest} = Library.move_to_folder(Tracks.get(track.id), "mpb")

      assert {:ok, %{undone: 0, failed: 2}} = Operations.undo_batch(first)
      assert File.read!(Path.join(root, "MPB/x.mp3")) == "audio|MPB"
      assert [_, _] = Operations.list_by(batch_id: latest, status: :applied)
    end

    @tag :tmp_dir
    test "undoing the current move preserves a genre the DJ edited afterwards", %{tmp_dir: root} do
      track = movable_track!(root)
      assert {:ok, _, batch} = Library.move_to_folder(track, "mpb")
      assert {:ok, _} = Beatgrid.Tagging.restore_genre(Tracks.get(track.id), "DJ's edit")

      assert {:ok, %{undone: 1, failed: 1}} = Operations.undo_batch(batch)
      assert %{rel_path: "_Inbox/x.mp3", tag_genre: "DJ's edit"} = Tracks.get(track.id)
      assert File.read!(Path.join(root, track.rel_path)) == "audio|DJ's edit"
    end

    @tag :tmp_dir
    test "a missing source keeps the move and its tag available for retry", %{tmp_dir: root} do
      track = movable_track!(root)
      assert {:ok, moved, batch} = Library.move_to_folder(track, "mpb")
      path = Path.join(root, moved.rel_path)
      File.rename!(path, path <> ".offline")

      assert {:ok, %{undone: 0, failed: 2}} = Operations.undo_batch(batch)
      assert [_, _] = Operations.list_by(batch_id: batch, status: :applied)
      File.rename!(path <> ".offline", path)
      assert {:ok, %{undone: 2, failed: 0}} = Operations.undo_batch(batch)
      assert File.read!(Path.join(root, track.rel_path)) == "audio|custom"
    end

    @tag :tmp_dir
    test "a pending tag can finish after the move itself has already been undone", %{
      tmp_dir: root
    } do
      track = movable_track!(root)
      assert {:ok, _, batch} = Library.move_to_folder(track, "mpb")
      assert [move] = Operations.list_by(batch_id: batch, kind: :move)
      assert :undone = Operations.undo_operation(move)
      assert File.read!(Path.join(root, track.rel_path)) == "audio|MPB"
      assert {:ok, %{undone: 1, failed: 0}} = Operations.undo_batch(batch)
      assert File.read!(Path.join(root, track.rel_path)) == "audio|custom"
    end

    @tag :tmp_dir
    test "rejects an unknown folder and a no-op move into the current folder", %{tmp_dir: root} do
      insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/x.mp3"), "bytes")

      track =
        insert(:track,
          status: :present,
          rel_path: "MPB/x.mp3",
          filename: "x.mp3",
          genre_folder: "mpb"
        )

      assert {:error, :unknown_folder} = Library.move_to_folder(track, "nope")
      assert {:error, :already_there} = Library.move_to_folder(track, "mpb")
    end
  end

  @tag :tmp_dir
  test "a manual move refuses an old reserved destination", %{tmp_dir: root} do
    legacy = insert(:genre_folder, dir_name: "_Antigo")
    rel = "canção.mp3"
    File.write!(Path.join(root, rel), "audio")
    track = insert(:track, rel_path: rel, filename: rel)
    assert {:error, :unsafe_folder} = Library.move_to_folder(track, legacy.key)
    assert File.read!(Path.join(root, rel)) == "audio"
    refute File.exists?(Path.join(root, legacy.dir_name))
  end

  @tag :tmp_dir
  test "a rename that only changes the case or the accents keeps the name asked for", ctx do
    File.write!(Path.join(ctx.tmp_dir, "forro\u0301.mp3"), "audio")
    track = insert(:track, rel_path: "forro\u0301.mp3", filename: "forro\u0301.mp3")

    assert {:ok, %{rel_path: "Forró.mp3"} = track} = Library.rename(track, "Forró.mp3")
    assert {:ok, %{rel_path: "FORRÓ.mp3"} = track} = Library.rename_reviewed(track, "FORRÓ.mp3")

    assert {:ok, %{rel_path: "Trio - Forró.mp3"} = track} =
             Library.rename_reviewed(track, {"Trio", "Forró", 1})

    assert {:ok, %{rel_path: "TRIO - Forró.mp3"}} =
             Library.rename_reviewed(track, {"TRIO", "Forró", 1})

    assert "TRIO - Forró.mp3" in File.ls!(ctx.tmp_dir)
  end

  describe "a path another entry holds in other letters" do
    setup %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "Forró"))
      :ok
    end

    @tag :tmp_dir
    test "is taken, even with that entry's file gone", %{tmp_dir: root} do
      insert(:track, rel_path: "Forró/trio - xote.mp3", filename: "trio - xote.mp3")
      # Same letters, with the accent written as a separate character.
      insert(:track, rel_path: "Forro\u0301/Baião.mp3", filename: "Baião.mp3")

      for {name, free} <- [
            {"TRIO - XOTE.mp3", "TRIO - XOTE (2).mp3"},
            {"BAIÃO.mp3", "BAIÃO (2).mp3"}
          ] do
        File.write!(Path.join(root, "_Inbox/#{name}"), "new audio")
        track = insert(:track, rel_path: "_Inbox/#{name}", filename: name)

        assert {:ok, moved} = Library.relocate(track, "Forró/#{name}", "forro")
        assert moved.rel_path == "Forró/#{free}"
        assert File.read!(Path.join(root, moved.rel_path)) == "new audio"
      end
    end

    # On a disk that tells the two names apart these entries are two files, and
    # the old one has none: the assertions hold there too.
    @tag :tmp_dir
    test "never loses the file to the old entry", %{tmp_dir: root} do
      path = Path.join(root, "Forró/Trio - Xote.mp3")
      File.write!(path, "the only copy")
      kept = insert(:track, rel_path: "Forró/Trio - Xote.mp3", filename: "Trio - Xote.mp3")

      old =
        insert(:track,
          rel_path: "Forró/trio - xote.mp3",
          filename: "trio - xote.mp3",
          content_sha256: Library.FileInfo.sha256(path)
        )

      assert {:error, _shared} = Library.quarantine(old)
      assert {:error, _shared} = Library.quarantine_by_hand(old, Ecto.UUID.generate())
      assert {:error, _shared} = Library.quarantine_duplicate(old, Ecto.UUID.generate(), kept)
      assert File.read!(path) == "the only copy"

      assert {:ok, _} = Library.hard_delete(old)
      assert Tracks.get(old.id) == nil
      assert File.read!(path) == "the only copy"

      # With the old entry gone the file has one owner again.
      assert {:ok, %{status: :quarantined}} = Library.quarantine(kept)
    end
  end

  describe "move_many/2" do
    @tag :tmp_dir
    test "moves several tracks under one batch and counts moved/failed", %{tmp_dir: root} do
      insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
      insert(:genre_folder, key: "forro", display_name: "Forró", dir_name: "Forró")
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/a.mp3"), "a")
      File.write!(Path.join(root, "MPB/b.mp3"), "b")

      a =
        insert(:track,
          status: :present,
          rel_path: "MPB/a.mp3",
          filename: "a.mp3",
          genre_folder: "mpb"
        )

      b =
        insert(:track,
          status: :present,
          rel_path: "MPB/b.mp3",
          filename: "b.mp3",
          genre_folder: "mpb"
        )

      assert %{moved: 2, failed: 0, batch_id: batch_id} =
               Library.move_many([a.id, b.id], "forro")

      assert is_binary(batch_id)
      assert Tracks.get(a.id).genre_folder == "forro"
      assert Tracks.get(b.id).genre_folder == "forro"
      assert Operations.count(batch_id: batch_id) == 4

      # a missing id is counted as failed, not crashed
      assert %{moved: 0, failed: 1} = Library.move_many([Ecto.UUID.generate()], "forro")
    end

    @tag :tmp_dir
    test "a stale member does not block restoring the rest of a batch", %{tmp_dir: root} do
      a = movable_track!(root)
      b = insert(:track, rel_path: "_Inbox/b.mp3", filename: "b.mp3", tag_genre: "b genre")
      File.write!(Path.join(root, b.rel_path), "other audio|b genre")

      assert %{moved: 2, batch_id: batch} = Library.move_many([a.id, b.id], "mpb")
      assert {:ok, _, newer} = Library.move_to_folder(Tracks.get(a.id), "forro")
      assert {:ok, %{undone: 2, failed: 2}} = Operations.undo_batch(batch)
      assert %{rel_path: "Forró/x.mp3", tag_genre: "Forró"} = Tracks.get(a.id)
      assert %{rel_path: "_Inbox/b.mp3", tag_genre: "b genre"} = Tracks.get(b.id)
      assert File.read!(Path.join(root, "Forró/x.mp3")) == "audio|Forró"
      assert File.read!(Path.join(root, b.rel_path)) == "other audio|b genre"
      assert [_, _] = Operations.list_by(batch_id: batch, track_id: a.id, status: :applied)
      assert [_, _] = Operations.list_by(batch_id: batch, track_id: b.id, status: :undone)

      assert {:ok, %{undone: 2, failed: 0}} = Operations.undo_batch(newer)
      assert {:ok, %{undone: 2, failed: 0}} = Operations.undo_batch(batch)
      assert File.read!(Path.join(root, a.rel_path)) == "audio|custom"
    end
  end

  describe "a genre written after the gain" do
    setup do
      stub(Beatgrid.Audio.GainApplierMock, :apply, fn path, _gain ->
        File.write(path, "gained " <> File.read!(path))
      end)

      stub(Beatgrid.Audio.LoudnessMock, :measure, fn path ->
        case File.read!(path) do
          "gained" <> _rest -> {:ok, %{lufs: -14.0, true_peak: -2.0, lra: 4.0}}
          _original -> {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}}
        end
      end)

      :ok
    end

    @tag :tmp_dir
    test "stays in the file when the gain is undone", %{tmp_dir: root} do
      track = movable_track!(root)
      batch = Uniq.UUID.uuid7()

      assert {:ok, gained} = Beatgrid.Loudness.apply_gain(track, batch_id: batch)
      assert {:ok, moved, _move} = Library.move_to_folder(gained, "forro")
      assert File.read!(Path.join(root, moved.rel_path)) == "gained audio|Forró"

      assert {:ok, %{undone: 1, failed: 0}} = Operations.undo_batch(batch)
      assert Tracks.get(track.id).tag_genre == "Forró"
      assert File.read!(Path.join(root, moved.rel_path)) == "audio|Forró"
      assert File.ls!(Path.join(root, "Forró")) == ["x.mp3"]
    end

    @tag :tmp_dir
    test "a player keeps the levelled file when its gain is undone", %{tmp_dir: root} do
      batch = Uniq.UUID.uuid7()
      {:ok, track} = Beatgrid.Loudness.apply_gain(movable_track!(root), batch_id: batch)
      levelled = File.read!(Path.join(root, track.rel_path))
      size = "#{byte_size(levelled)}"

      Beatgrid.Playback.activate_quiet_mode()
      assert {:ok, %{undone: 1}} = Operations.undo_batch(batch)
      track = Tracks.get(track.id)
      original = File.read!(Path.join(root, track.rel_path))
      assert original != levelled
      assert track |> Beatgrid.Loudness.playing_path(size) |> File.read!() == levelled

      for other <- ["#{byte_size(original)}", "../x", nil],
          do: assert(track |> Beatgrid.Loudness.playing_path(other) |> File.read!() == original)

      # With nothing playing, the next undo clears what was kept.
      Beatgrid.Playback.deactivate_quiet_mode()
      again = Uniq.UUID.uuid7()
      {:ok, _} = Beatgrid.Loudness.apply_gain(track, batch_id: again)
      assert {:ok, %{undone: 1}} = Operations.undo_batch(again)
      assert File.ls!(Path.join(root, "_Backups")) == ["Gain"]
    end

    @tag :tmp_dir
    test "a player keeps the levelled file when a gain from before the upgrade is undone", %{
      tmp_dir: root
    } do
      batch = Uniq.UUID.uuid7()
      {:ok, track} = Beatgrid.Loudness.apply_gain(movable_track!(root), batch_id: batch)
      [gain] = Operations.list_by(batch_id: batch, kind: :gain)

      # Every gain applied before migration 20261225031000 looks like this.
      gain
      |> Ecto.Changeset.change(recording_sha256: nil, source_sha256: nil, recorded_order: nil)
      |> Beatgrid.Repo.update!()

      assert_keeps_playing_file(root, track, batch)
    end

    @tag :tmp_dir
    test "a player keeps the levelled file filed under a genre after its gain", %{tmp_dir: root} do
      batch = Uniq.UUID.uuid7()
      {:ok, gained} = Beatgrid.Loudness.apply_gain(movable_track!(root), batch_id: batch)
      {:ok, filed, _} = Library.move_to_folder(gained, "forro")
      assert_keeps_playing_file(root, filed, batch)
    end

    @tag :tmp_dir
    test "filing a song under a genre does not make every later file its own", %{tmp_dir: root} do
      track = movable_track!(root)
      sha = Library.FileInfo.sha256(Path.join(root, track.rel_path))
      {:ok, track} = Tracks.update(track, %{content_sha256: sha})
      assert {:ok, _, _} = Library.move_to_folder(track, "forro")
      filed = Tracks.get(track.id)
      assert {:ok, _} = Library.prepare_deletion(filed, Library.deletion_version(filed))

      File.write!(Path.join(root, filed.rel_path), "another recording")
      stub(Beatgrid.Audio.Mock, :read_metadata, fn _ -> {:error, :unreadable} end)

      assert {:error, :different_take} =
               Library.prepare_deletion(filed, Library.deletion_version(filed))
    end

    @tag :tmp_dir
    test "a levelled song whose file vanished comes back from its backup during a set", %{
      tmp_dir: root
    } do
      {:ok, track} = Beatgrid.Loudness.apply_gain(movable_track!(root))
      path = Path.join(root, track.rel_path)
      File.rm!(path)
      Beatgrid.Playback.activate_quiet_mode()

      try do
        assert :undone = Operations.undo_operation(Operations.latest_gain_operation(track.id))
        assert File.read!(path) == "audio|custom"
      after
        Beatgrid.Playback.deactivate_quiet_mode()
      end
    end

    @tag :tmp_dir
    test "does not come back when its filing was undone before the gain", %{tmp_dir: root} do
      track = movable_track!(root)
      assert {:ok, moved, filing} = Library.move_to_folder(track, "forro")
      batch = Uniq.UUID.uuid7()
      assert {:ok, _gained} = Beatgrid.Loudness.apply_gain(moved, batch_id: batch)
      assert {:ok, %{undone: 2, failed: 0}} = Operations.undo_batch(filing)

      assert {:ok, %{undone: 1, failed: 0}} = Operations.undo_batch(batch)
      assert Tracks.get(track.id).tag_genre == "custom"
      assert File.read!(Path.join(root, track.rel_path)) == "audio|custom"
    end

    @tag :tmp_dir
    test "a writer failure leaves the levelled file and its gain alone", %{tmp_dir: root} do
      track = movable_track!(root)
      batch = Uniq.UUID.uuid7()
      assert {:ok, gained} = Beatgrid.Loudness.apply_gain(track, batch_id: batch)
      assert {:ok, moved, _move} = Library.move_to_folder(gained, "forro")
      stub(Beatgrid.Tagging.Mock, :write_genre, fn _path, _genre -> {:error, :boom} end)

      assert {:ok, %{undone: 0, failed: 1}} = Operations.undo_batch(batch)
      assert File.read!(Path.join(root, moved.rel_path)) == "gained audio|Forró"
      assert Tracks.get(track.id).gain_applied_db == 6.0
      assert File.ls!(Path.join(root, "Forró")) == ["x.mp3"]
    end
  end

  defp movable_track!(root) do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
    insert(:genre_folder, key: "forro", display_name: "Forró", dir_name: "Forró")
    File.write!(Path.join(root, "_Inbox/x.mp3"), "audio|custom")

    stub(Beatgrid.Tagging.Mock, :write_genre, fn path, genre ->
      [audio | _tags] = path |> File.read!() |> String.split("|")
      File.write(path, audio <> "|" <> genre)
    end)

    insert(:track,
      status: :present,
      rel_path: "_Inbox/x.mp3",
      filename: "x.mp3",
      tag_genre: "custom"
    )
  end

  describe "quarantine" do
    setup %{tmp_dir: root} do
      insert(:genre_folder, key: "forro", display_name: "Forró", dir_name: "Forró")
      File.mkdir_p!(Path.join(root, "Forró"))
      File.write!(Path.join(root, "Forró/x.mp3"), "bytes")

      %{
        track:
          insert(:track,
            rel_path: "Forró/x.mp3",
            filename: "x.mp3",
            genre_folder: "forro",
            content_sha256: Library.FileInfo.sha256(Path.join(root, "Forró/x.mp3"))
          )
      }
    end

    @tag :tmp_dir
    test "by hand remembers the folder, so Resgate sends the track back", ctx do
      assert {:ok, moved} = Library.quarantine_by_hand(ctx.track, Ecto.UUID.generate())
      assert moved.rel_path == "_Quarantine/x.mp3"

      assert {:ok, back} = Beatgrid.Rescue.restore_from_quarantine(Tracks.get(ctx.track.id))
      assert {back.rel_path, back.status, back.genre_folder} == {"Forró/x.mp3", :present, "forro"}
      assert File.read!(Path.join(ctx.tmp_dir, "Forró/x.mp3")) == "bytes"
    end

    @tag :tmp_dir
    test "a booth learns when a record of its queue leaves the library", ctx do
      {:ok, set} = Beatgrid.Sets.create_filled("Baile", [ctx.track])
      Beatgrid.Sets.subscribe_set(set.id)

      assert {:ok, _} = Library.quarantine_by_hand(ctx.track, Ecto.UUID.generate())
      assert_receive {:set_changed, id} when id == set.id

      assert {:error, :already_quarantined} =
               Library.quarantine_by_hand(Tracks.get(ctx.track.id), Ecto.UUID.generate())

      refute_receive {:set_changed, _}, 20

      assert {:ok, back} =
               Library.restore_from_quarantine(Tracks.get(ctx.track.id), "Forró/x.mp3")

      assert {:ok, _} = Library.quarantine(back)
      assert_receive {:set_changed, id} when id == set.id

      assert {:ok, _} = Library.hard_delete(Tracks.get(ctx.track.id))
      assert_receive {:set_changed, id} when id == set.id
    end

    @tag :tmp_dir
    test "holds a track until Resgate: no move or rename takes it out half restored", ctx do
      {:ok, _} = Library.quarantine_by_hand(ctx.track, Ecto.UUID.generate())
      held = Tracks.get(ctx.track.id)

      assert {:error, :quarantined} = Library.move_to_folder(held, "forro")
      assert {:error, :quarantined} = Library.rename(held, "y.mp3")
      assert {:error, :quarantined} = Library.rename_reviewed(held, "y.mp3")
      assert {:error, :quarantined} = Library.relocate(held, "Forró/x.mp3", "forro")
      assert Tracks.get(held.id).rel_path == "_Quarantine/x.mp3"
    end
  end

  defp assert_keeps_playing_file(root, track, batch) do
    playing = File.read!(Path.join(root, track.rel_path))
    Beatgrid.Playback.activate_quiet_mode()

    try do
      assert {:ok, %{undone: 1}} = Operations.undo_batch(batch)
      path = track.id |> Tracks.get() |> Beatgrid.Loudness.playing_path("#{byte_size(playing)}")
      assert File.read!(path) == playing
    after
      Beatgrid.Playback.deactivate_quiet_mode()
    end
  end
end
