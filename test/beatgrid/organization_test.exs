defmodule Beatgrid.OrganizationTest do
  # async: false — these tests override the global :library_root app env.
  use Beatgrid.DataCase, async: false

  alias Beatgrid.{Library, Organization}
  alias Beatgrid.Library.Tracks

  setup :isolate_library_root

  setup tags do
    if root = tags[:tmp_dir] do
      File.mkdir_p!(Path.join(root, "_Inbox"))
      File.mkdir_p!(Path.join(root, "_Quarantine"))
    end

    :ok
  end

  describe "pending suggestions by folder" do
    test "pending_flow/1 counts what enters and leaves each folder" do
      inbox = insert(:track, genre_folder: nil)
      filed = insert(:track, genre_folder: "forro_roots")
      done = insert(:track, genre_folder: nil)

      for {track, to, status} <- [
            {inbox, "forro", :pending},
            {filed, "forro", :pending},
            {done, "mpb", :applied}
          ] do
        {:ok, _} =
          Organization.create_suggestion(%{
            track_id: track.id,
            from_rel_path: track.rel_path,
            to_genre_folder: to,
            source: :claude,
            status: status
          })
      end

      assert Organization.pending_flow(:claude) == %{
               entering: %{"forro" => 2},
               leaving: %{nil => 1, "forro_roots" => 1}
             }

      assert [%{track_id: id}] =
               Organization.list_by(status: :pending, from_genre_folder: "forro_roots")

      assert id == filed.id
      assert [%{track_id: id}] = Organization.list_by(status: :pending, from_genre_folder: nil)
      assert id == inbox.id
    end
  end

  describe "apply_batch/1 and undo/1" do
    @tag :tmp_dir
    test "an old reserved destination leaves the approved track in place", %{tmp_dir: root} do
      legacy = insert(:genre_folder, dir_name: "_Antigo")
      rel = "_Inbox/canção.mp3"
      File.write!(Path.join(root, rel), "audio")
      track = insert(:track, rel_path: rel, filename: "canção.mp3")

      {:ok, suggestion} =
        Organization.create_suggestion(%{
          track_id: track.id,
          from_rel_path: rel,
          to_genre_folder: legacy.key,
          source: :rule
        })

      assert {:ok, %{applied: 0, failed: 1}} = Organization.apply_batch([suggestion])
      assert Organization.get(suggestion.id).error =~ "unsafe_folder"
      assert Tracks.get(track.id).rel_path == rel
      assert File.read!(Path.join(root, rel)) == "audio"
      refute File.exists?(Path.join(root, legacy.dir_name))
    end

    @tag :tmp_dir
    test "moves the file into the genre folder, updates the track, then undoes it", %{
      tmp_dir: root
    } do
      insert(:genre_folder, key: "mpb", dir_name: "MPB")
      File.write!(Path.join(root, "_Inbox/song.mp3"), "audio")
      track = insert(:track, rel_path: "_Inbox/song.mp3", filename: "song.mp3", genre_folder: nil)

      {:ok, suggestion} =
        Organization.create_suggestion(%{
          track_id: track.id,
          from_rel_path: "_Inbox/song.mp3",
          to_genre_folder: "mpb",
          source: :rule
        })

      assert {:ok, %{applied: 1, failed: 0}} = Organization.apply_batch([suggestion])

      assert File.exists?(Path.join(root, "MPB/song.mp3"))
      refute File.exists?(Path.join(root, "_Inbox/song.mp3"))

      moved = Tracks.get(track.id)
      assert moved.rel_path == "MPB/song.mp3"
      assert moved.genre_folder == "mpb"
      assert Organization.get(suggestion.id).status == :applied

      assert {:ok, _} = Organization.undo(Organization.get(suggestion.id))
      assert File.exists?(Path.join(root, "_Inbox/song.mp3"))
      refute File.exists?(Path.join(root, "MPB/song.mp3"))
      assert Tracks.get(track.id).rel_path == "_Inbox/song.mp3"
      assert Organization.get(suggestion.id).status == :undone
    end

    @tag :tmp_dir
    test "never clobbers an existing destination — picks a unique name", %{tmp_dir: root} do
      insert(:genre_folder, key: "mpb", dir_name: "MPB")
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/dup.mp3"), "existing")
      File.write!(Path.join(root, "_Inbox/dup.mp3"), "incoming")
      track = insert(:track, rel_path: "_Inbox/dup.mp3", filename: "dup.mp3")

      {:ok, suggestion} =
        Organization.create_suggestion(%{
          track_id: track.id,
          from_rel_path: "_Inbox/dup.mp3",
          to_genre_folder: "mpb",
          source: :rule
        })

      assert {:ok, %{applied: 1}} = Organization.apply_batch([suggestion])

      assert File.read!(Path.join(root, "MPB/dup.mp3")) == "existing"
      assert Tracks.get(track.id).rel_path == "MPB/dup (2).mp3"
      assert File.read!(Path.join(root, "MPB/dup (2).mp3")) == "incoming"
    end
  end

  describe "quarantine/1" do
    @tag :tmp_dir
    test "a stale move cannot take a new recording from the old source path", %{tmp_dir: root} do
      original = insert(:track, rel_path: "_Inbox/song.mp3", filename: "song.mp3")
      source = Path.join(root, original.rel_path)
      File.write!(source, "original")
      assert {:ok, moved} = Library.rename(original, "renamed.mp3")

      replacement = insert(:track, rel_path: original.rel_path, filename: "song.mp3")
      File.write!(source, "replacement")
      assert {:error, _} = Library.quarantine(original)
      assert Tracks.get(original.id).rel_path == moved.rel_path
      assert File.read!(Path.join(root, Tracks.get(replacement.id).rel_path)) == "replacement"
    end

    @tag :tmp_dir
    test "a blocked destination rolls back the track path", %{tmp_dir: root} do
      track = insert(:track, rel_path: "_Inbox/song.mp3", filename: "song.mp3")
      File.write!(Path.join(root, track.rel_path), "song")
      File.write!(Path.join(root, "occupied"), "regular file")

      assert {:error, _} = Library.relocate(track, "occupied/song.mp3", nil)
      assert Tracks.get(track.id).rel_path == track.rel_path
      assert File.read!(Path.join(root, track.rel_path)) == "song"
    end

    @tag :tmp_dir
    test "a missing file's reserved path cannot strand another track during a move", %{
      tmp_dir: root
    } do
      old =
        insert(:track, rel_path: "_Quarantine/song.mp3", filename: "song.mp3", status: :missing)

      track = insert(:track, rel_path: "_Inbox/song.mp3", filename: "song.mp3")
      File.write!(Path.join(root, track.rel_path), "incoming")

      assert {:ok, moved} = Library.quarantine(track)
      assert moved.rel_path == "_Quarantine/song (2).mp3"
      assert File.read!(Path.join(root, moved.rel_path)) == "incoming"
      assert Tracks.get(track.id).rel_path == moved.rel_path
      assert Tracks.get(old.id).status == :missing
      refute File.exists?(Path.join(root, old.rel_path))
    end

    @tag :tmp_dir
    test "moves a track into _Quarantine and flags its status", %{tmp_dir: root} do
      File.write!(Path.join(root, "_Inbox/bad.mp3"), "x")
      track = insert(:track, rel_path: "_Inbox/bad.mp3", filename: "bad.mp3")

      assert {:ok, q} = Library.quarantine(track)
      assert q.status == :quarantined
      assert q.rel_path == "_Quarantine/bad.mp3"
      assert File.exists?(Path.join(root, "_Quarantine/bad.mp3"))
      refute File.exists?(Path.join(root, "_Inbox/bad.mp3"))
    end
  end
end
