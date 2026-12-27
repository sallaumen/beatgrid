defmodule Beatgrid.LibraryTest do
  # async: false — the hard-delete tests override the global :library_root.
  use Beatgrid.DataCase, async: false

  alias Beatgrid.Audio.Metadata
  alias Beatgrid.Library
  alias Beatgrid.Library.Track
  alias Beatgrid.Library.Tracks

  setup :isolate_library_root

  # A file nobody can read the length of is never taken for the catalogued recording.
  setup do
    stub(Beatgrid.Audio.Mock, :read_metadata, fn _ -> {:error, :unreadable} end)
    :ok
  end

  describe "init_library/1" do
    @tag :tmp_dir
    test "creates the library root with genre dirs + _Inbox + _Quarantine", %{tmp_dir: root} do
      insert(:genre_folder, dir_name: "MPB")
      insert(:genre_folder, dir_name: "Forró")

      assert {:ok, paths} = Library.init_library(root)

      for dir <- ["MPB", "Forró", "_Inbox", "_Quarantine"] do
        assert File.dir?(Path.join(root, dir)), "expected #{dir}/ to exist"
      end

      assert is_list(paths)
    end

    @tag :tmp_dir
    test "skips a legacy reserved genre directory while preserving its catalog entry", %{
      tmp_dir: root
    } do
      legacy = insert(:genre_folder, dir_name: "_Antigo")
      insert(:genre_folder, dir_name: "Forró")
      assert {:ok, paths} = Library.init_library(root)
      assert File.dir?(Path.join(root, "Forró"))
      refute Path.join(root, "_Antigo") in paths
      refute File.exists?(Path.join(root, "_Antigo"))
      assert Repo.reload!(legacy).dir_name == "_Antigo"
      assert Library.genre_folder_for_rel("_Antigo/canção.mp3") == nil
    end

    @tag :tmp_dir
    test "is idempotent", %{tmp_dir: root} do
      insert(:genre_folder, dir_name: "MPB")

      assert {:ok, _} = Library.init_library(root)
      assert {:ok, _} = Library.init_library(root)
      assert File.dir?(Path.join(root, "MPB"))
    end
  end

  describe "rename/2 path safety" do
    @tag :tmp_dir
    test "saving an unchanged root-level filename leaves it in place", %{tmp_dir: root} do
      track = insert(:track, rel_path: "song.mp3", filename: "song.mp3")
      File.write!(Path.join(root, track.rel_path), "song")

      assert {:ok, same} = Library.rename(track, "song.mp3")
      assert same.rel_path == "song.mp3"
      assert File.ls!(root) == ["song.mp3"]

      assert {:ok, renamed} = Library.rename(same, "new.mp3")
      assert renamed.rel_path == "new.mp3"
      assert File.read!(Path.join(root, renamed.rel_path)) == "song"
    end

    # safe_filename/1 rejects before any disk access, so these need no library_root.
    test "rejects a filename containing path components or traversal" do
      track = %Track{rel_path: "MPB/song.mp3", filename: "song.mp3"}

      for bad <- [
            "../evil.mp3",
            "../../etc/passwd",
            "/abs/evil.mp3",
            "sub/nested.mp3",
            "..",
            ".",
            ""
          ] do
        assert {:error, :invalid_filename} = Library.rename(track, bad),
               "expected #{inspect(bad)} to be rejected"
      end
    end
  end

  describe "effective/1" do
    test "prefers Soundcharts, falls back to detected" do
      t =
        insert(:track,
          soundcharts_song:
            build(:soundcharts_song, tempo_bpm: 120.0, camelot: "8A", energy: 0.7),
          bpm_detected: 90.0,
          camelot_detected: "5A"
        )

      assert %{bpm: 120.0, camelot: "8A", energy: 0.7} = Library.effective(t)

      t_2 =
        insert(:track, bpm_detected: 90.0, camelot_detected: "5A")
        |> Repo.preload(:soundcharts_song)

      assert %{bpm: 90.0, camelot: "5A", energy: nil} = Library.effective(t_2)
    end

    test "a manual override wins over Soundcharts and detected" do
      t =
        insert(:track,
          soundcharts_song:
            build(:soundcharts_song, tempo_bpm: 120.0, camelot: "8A", energy: 0.7),
          bpm_detected: 90.0,
          camelot_detected: "5A",
          bpm_manual: 128.0,
          camelot_manual: "11A"
        )

      assert %{bpm: 128.0, camelot: "11A", energy: 0.7} = Library.effective(t)
    end

    test "is the only place in Elixir that spells out the precedence" do
      chain = ~r/(bpm|camelot)_manual \|\||\|\| [\w.@]*(bpm|camelot)_detected/

      offenders =
        for path <- Path.wildcard("lib/**/*.{ex,heex}"),
            path != "lib/beatgrid/library.ex",
            {line, number} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
            Regex.match?(chain, line),
            do: "#{path}:#{number}"

      assert offenders == []
    end
  end

  describe "gold + toggle_gold/1" do
    test "gold/1 delega ao efetivo; toggle alterna manual" do
      t = insert(:track, gold_status: :candidate)
      assert {true, :raro_candidato} = Library.gold(t)

      assert {:ok, t} = Library.toggle_gold(t)
      assert t.gold_manual == false
      assert {false, nil} = Library.gold(t)

      assert {:ok, t} = Library.toggle_gold(t)
      assert is_nil(t.gold_manual)
      assert is_nil(Tracks.get(t.id).gold_manual)
    end
  end

  describe "a prepared deletion" do
    @tag :tmp_dir
    test "a missing recording without a fingerprint cannot claim a newly arrived file", %{
      tmp_dir: root
    } do
      path = Path.join(root, "returned.mp3")

      track =
        insert(:track,
          rel_path: "returned.mp3",
          content_sha256: nil,
          integrity_status: :missing_file
        )

      version = Library.deletion_version(track)
      assert {:ok, %{file: :absent}} = Library.prepare_deletion(track, version)
      File.write!(path, "another recording")
      assert {:error, :different_take} = Library.prepare_deletion(track, version)
      assert File.read!(path) == "another recording"
      assert Tracks.get(track.id)
    end

    @tag :tmp_dir
    test "the first warning refuses bytes of another length than the catalogue", %{tmp_dir: root} do
      path = Path.join(root, "take.mp3")
      File.write!(path, "AAAA")
      digest = Library.FileInfo.sha256(path)

      track =
        insert(:track,
          rel_path: "take.mp3",
          content_sha256: digest,
          file_size_bytes: 4,
          duration_ms: 180_000
        )

      File.write!(path, "BBBB")

      for read <- [
            {:error, :unreadable},
            {:ok, %Metadata{}},
            {:ok, %Metadata{duration_ms: 182_001}}
          ] do
        stub(Beatgrid.Audio.Mock, :read_metadata, fn _ -> read end)

        assert {:error, :different_take} =
                 Library.prepare_deletion(track, Library.deletion_version(track))

        assert {:error, :different_take} = Library.hard_delete(track)
      end

      assert File.read!(path) == "BBBB"
      assert Tracks.get(track.id).content_sha256 == digest

      # A subsequent scan can reconcile a legitimate tag or gain write.
      assert {:ok, scanned} =
               Tracks.update(track, %{content_sha256: Library.FileInfo.sha256(path)})

      assert {:ok, _warning} =
               Library.prepare_deletion(scanned, Library.deletion_version(scanned))
    end

    @tag :tmp_dir
    test "a file another program tagged is offered with the doubt, and only those bytes go", %{
      tmp_dir: root
    } do
      stub(Beatgrid.Audio.Mock, :read_metadata, fn _ -> {:ok, %Metadata{duration_ms: 180_020}} end)

      path = Path.join(root, "take.mp3")
      File.write!(path, "original")

      track =
        insert(:track,
          rel_path: "take.mp3",
          duration_ms: 180_000,
          content_sha256: Library.FileInfo.sha256(path)
        )

      version = Library.deletion_version(track)
      assert {:ok, %{recognized?: true}} = Library.prepare_deletion(track, version)

      File.write!(path, "tagged elsewhere")
      assert {:ok, %{recognized?: false} = warning} = Library.prepare_deletion(track, version)
      assert {:error, :source_changed} = Library.hard_delete(track), "nobody was told"

      File.write!(path, "tagged elsewhere again")
      assert {:error, :source_changed} = Library.hard_delete(track, warning)
      assert File.exists?(path)

      assert {:ok, warning} = Library.prepare_deletion(track, version)
      assert {:ok, _} = Library.hard_delete(track, warning)
      refute File.exists?(path)
      refute Tracks.get(track.id)
    end

    @tag :tmp_dir
    test "the file of another track is never offered, whatever its length", %{tmp_dir: root} do
      stub(Beatgrid.Audio.Mock, :read_metadata, fn _ -> {:ok, %Metadata{duration_ms: 180_000}} end)

      path = Path.join(root, "take.mp3")
      File.write!(path, "the other song")
      sha = Library.FileInfo.sha256(path)
      track = insert(:track, rel_path: "take.mp3", duration_ms: 180_000, content_sha256: "first")

      for bytes <- [[content_sha256: sha], [content_sha256: "imported", written_sha256: sha]] do
        other = insert(:track, bytes)

        assert {:error, :different_take} =
                 Library.prepare_deletion(track, Library.deletion_version(track))

        {:ok, _} = Tracks.delete(other)
      end

      assert {:ok, %{recognized?: false}} =
               Library.prepare_deletion(track, Library.deletion_version(track))
    end

    @tag :tmp_dir
    test "a regular file under a linked ancestor outside the library cannot be selected", %{
      tmp_dir: tmp
    } do
      root = Path.join(tmp, "library")
      outside = Path.join(tmp, "library-other")
      File.mkdir_p!(Path.join(root, "sets"))
      File.mkdir_p!(Path.join(outside, "disc"))
      :ok = isolate_library_root(%{tmp_dir: root})
      path = Path.join(outside, "disc/take.mp3")
      File.write!(path, "AAAA")
      File.ln_s!("../../library-other", Path.join(root, "sets/live"))

      track =
        insert(:track,
          rel_path: "sets/live/disc/take.mp3",
          content_sha256: Library.FileInfo.sha256(path)
        )

      assert {:error, _} = Library.prepare_deletion(track, Library.deletion_version(track))
      assert {:error, _} = Library.hard_delete(track)
      assert File.read!(path) == "AAAA"
      assert Tracks.get(track.id)
    end

    @tag :tmp_dir
    test "confirmation rechecks the parent path even when the leaf inode is unchanged", %{
      tmp_dir: tmp
    } do
      root = Path.join(tmp, "library")
      folder = Path.join(root, "sets")
      outside = Path.join(tmp, "outside")
      File.mkdir_p!(folder)
      :ok = isolate_library_root(%{tmp_dir: root})
      path = Path.join(folder, "take.mp3")
      File.write!(path, "AAAA")

      track =
        insert(:track, rel_path: "sets/take.mp3", content_sha256: Library.FileInfo.sha256(path))

      assert {:ok, warning} = Library.prepare_deletion(track, Library.deletion_version(track))

      File.rename!(folder, outside)
      File.ln_s!("../outside", folder)
      result = Library.hard_delete(track, warning)
      assert File.read(Path.join(outside, "take.mp3")) == {:ok, "AAAA"}
      assert Tracks.get(track.id)
      assert {:error, _} = result
    end

    @tag :tmp_dir
    test "losing the file or finding it again invalidates the warning", %{tmp_dir: root} do
      track =
        insert(:track,
          rel_path: "take.mp3",
          content_sha256: :crypto.hash(:sha256, "take") |> Base.encode16(case: :lower)
        )

      path = Path.join(root, track.rel_path)
      version = Library.deletion_version(track)
      assert {:ok, missing} = Library.prepare_deletion(track, version)
      File.write!(path, "take")
      assert {:error, :source_changed} = Library.hard_delete(track, missing)
      assert File.read!(path) == "take"

      assert {:ok, present} = Library.prepare_deletion(track, version)
      File.rename!(path, path <> ".saved")
      assert {:error, :source_changed} = Library.hard_delete(track, present)
      assert Tracks.get(track.id)
    end

    @tag :tmp_dir
    test "a different file with the same bytes is still a replacement", %{tmp_dir: root} do
      track =
        insert(:track,
          rel_path: "take.mp3",
          content_sha256: :crypto.hash(:sha256, "take") |> Base.encode16(case: :lower)
        )

      path = Path.join(root, track.rel_path)
      File.write!(path, "take")
      assert {:ok, prompt} = Library.prepare_deletion(track, Library.deletion_version(track))
      File.write!(path <> ".new", "take")
      File.rename!(path <> ".new", path)
      assert {:error, :source_changed} = Library.hard_delete(track, prompt)
      assert File.read!(path) == "take"
      assert Tracks.get(track.id)
    end

    @tag :tmp_dir
    test "a catalogue version alone is not permission to delete", %{tmp_dir: root} do
      track =
        insert(:track,
          rel_path: "take.mp3",
          content_sha256: :crypto.hash(:sha256, "take") |> Base.encode16(case: :lower)
        )

      path = Path.join(root, track.rel_path)
      File.write!(path, "take")
      version = Library.deletion_version(track)
      assert {:error, :source_changed} = Library.hard_delete(track, version)
      assert {:ok, prompt} = Library.prepare_deletion(track, version)
      assert {:ok, _} = Tracks.update(track, %{tag_title: "New title"})
      assert {:error, :source_changed} = Library.hard_delete(track, prompt)
      assert File.read!(path) == "take"
      assert Tracks.get(track.id).tag_title == "New title"
    end
  end

  describe "hard_delete/1" do
    @tag :tmp_dir
    test "a gain publication invalidates the prompt even if the indexed hash is unchanged",
         %{tmp_dir: root} do
      track = insert(:track, rel_path: "level.mp3", content_sha256: "indexed")
      path = Path.join(root, track.rel_path)
      File.write!(path, "adjusted")

      {:ok, _} =
        Tracks.update(track, %{gain_applied_db: 2.5, gain_applied_at: ~U[2026-12-01 15:00:00Z]})

      assert {:error, :source_changed} = Library.hard_delete(track)
      assert File.read!(path) == "adjusted"
    end

    @tag :tmp_dir
    test "a song the app itself levelled can still be deleted, an outside replacement cannot", %{
      tmp_dir: root
    } do
      stub(Beatgrid.Audio.LoudnessMock, :measure, fn _ ->
        {:ok, %{lufs: -20.0, true_peak: -8.0}}
      end)

      stub(Beatgrid.Audio.GainApplierMock, :apply, fn path, _ -> File.write(path, "levelled") end)
      path = Path.join(root, "take.mp3")
      File.write!(path, "original")

      track =
        insert(:track,
          rel_path: "take.mp3",
          filename: "take.mp3",
          content_sha256: Library.FileInfo.sha256(path)
        )

      assert {:ok, _} = Beatgrid.Loudness.apply_gain(track)
      levelled = Tracks.get(track.id)
      version = Library.deletion_version(levelled)

      File.write!(path, "someone else's file")
      assert {:error, :different_take} = Library.prepare_deletion(levelled, version)

      File.write!(path, "levelled")
      assert {:ok, warning} = Library.prepare_deletion(levelled, version)
      assert {:ok, _} = Library.hard_delete(levelled, warning)
      refute File.exists?(path)
      refute Tracks.get(track.id)
    end

    @tag :tmp_dir
    test "a song filed under a genre by the app can still be deleted", %{tmp_dir: root} do
      File.write!(Path.join(root, "filed.mp3"), "tagged by the app")
      track = insert(:track, rel_path: "filed.mp3", content_sha256: "imported")

      {:ok, _} =
        Beatgrid.Operations.record(%{
          track_id: track.id,
          kind: :tag,
          to: "Forró",
          batch_id: Uniq.UUID.uuid7()
        })

      assert {:ok, _} = Library.hard_delete(track)
      refute File.exists?(Path.join(root, "filed.mp3"))
    end

    @tag :tmp_dir
    test "a file put back after an undone adoption can be deleted once the app wrote to it", %{
      tmp_dir: root
    } do
      path = Path.join(root, "back.mp3")
      File.write!(path, "back from another disk")
      track = insert(:track, rel_path: "back.mp3", content_sha256: nil)
      assert {:error, :different_take} = Library.hard_delete(track)

      {:ok, written} = Tracks.update(track, %{written_sha256: Library.FileInfo.sha256(path)})
      assert {:ok, _} = Library.hard_delete(written)
      refute File.exists?(path)
    end

    @tag :tmp_dir
    test "a library folder that is a link to another disk can still delete its songs", %{
      tmp_dir: tmp
    } do
      disk = Path.join(tmp, "disk")
      link = Path.join(tmp, "DJ")
      File.mkdir_p!(disk)
      File.ln_s!(disk, link)
      :ok = isolate_library_root(%{tmp_dir: link})
      path = Path.join(link, "take.mp3")
      File.write!(path, "take")
      track = insert(:track, rel_path: "take.mp3", content_sha256: Library.FileInfo.sha256(path))

      assert {:ok, _} = Library.hard_delete(track)
      refute File.exists?(path)
    end

    @tag :tmp_dir
    test "a confirmed path cannot delete a different file revision", %{tmp_dir: root} do
      track = insert(:track, rel_path: "take.mp3", content_sha256: "first")
      path = Path.join(root, track.rel_path)
      File.write!(path, "new revision")
      {:ok, latest} = Tracks.update(track, %{content_sha256: "second"})

      assert {:error, :source_changed} = Library.hard_delete(track)

      assert {:error, :source_changed} =
               Library.hard_delete(latest, Library.deletion_version(track))

      assert File.read!(path) == "new revision"
      assert Tracks.get(track.id).content_sha256 == "second"
    end

    @tag :tmp_dir
    test "a stale deletion leaves both the moved track and the replacement audio intact", %{
      tmp_dir: root
    } do
      original = insert(:track, rel_path: "first.mp3", filename: "first.mp3")
      first_path = Path.join(root, original.rel_path)
      File.write!(first_path, "original")
      assert {:ok, moved} = Library.rename(original, "second.mp3")

      replacement = insert(:track, rel_path: original.rel_path, filename: "first.mp3")
      File.write!(first_path, "another recording")

      assert {:error, _} = Library.hard_delete(original)
      assert Tracks.get(moved.id).rel_path == moved.rel_path
      assert File.read!(Path.join(root, moved.rel_path)) == "original"

      assert File.read!(Path.join(root, Tracks.get(replacement.id).rel_path)) ==
               "another recording"
    end

    @tag :tmp_dir
    test "remove arquivo e registro", %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "_Inbox"))
      path = Path.join(root, "_Inbox/x.mp3")
      File.write!(path, "audio")

      t =
        insert(:track,
          rel_path: "_Inbox/x.mp3",
          filename: "x.mp3",
          content_sha256: Library.FileInfo.sha256(path)
        )

      assert {:ok, _} = Library.hard_delete(t)
      refute File.exists?(path)
      assert is_nil(Tracks.get(t.id))
    end

    @tag :tmp_dir
    test "arquivo já ausente ainda remove o registro", %{tmp_dir: _root} do
      t = insert(:track, rel_path: "_Inbox/missing.mp3", filename: "missing.mp3")
      assert {:ok, _} = Library.hard_delete(t)
      assert is_nil(Tracks.get(t.id))
    end
  end
end
