defmodule Beatgrid.Library.NameSyncTest do
  # async: false — overrides the global :library_root app env and touches disk.
  use Beatgrid.DataCase, async: false

  alias Beatgrid.Library.{NameSync, Tracks}

  setup :isolate_library_root

  describe "canonical_filename/3" do
    test "joins artist and title and keeps the extension" do
      assert NameSync.canonical_filename("Trio Ternura", "A Gira", ".mp3") ==
               "Trio Ternura - A Gira.mp3"
    end

    test "sanitizes path separators and collapses whitespace" do
      assert NameSync.canonical_filename("Wesley", "Seis / Baião  de Dois", ".mp3") ==
               "Wesley - Seis - Baião de Dois.mp3"
    end
  end

  describe "propose/0 + apply_auto/0" do
    @tag :tmp_dir
    test "auto-renames high-confidence files on disk and updates the row", %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/Enxuga o Rato.mp3"), "audio")

      track =
        insert(:track,
          rel_path: "MPB/Enxuga o Rato.mp3",
          filename: "Enxuga o Rato.mp3",
          genre_folder: "mpb",
          soundcharts_song:
            build(:soundcharts_song, credit_name: "Zé Ranulfo", name: "Enxuga o Rato"),
          sc_match_confidence: :high
        )

      assert {:ok, %{created: 1}} = NameSync.propose()
      assert {:ok, %{applied: 1, failed: 0}} = NameSync.apply_auto()

      assert File.exists?(Path.join(root, "MPB/Zé Ranulfo - Enxuga o Rato.mp3"))
      refute File.exists?(Path.join(root, "MPB/Enxuga o Rato.mp3"))

      reloaded = Tracks.get(track.id)
      assert reloaded.filename == "Zé Ranulfo - Enxuga o Rato.mp3"
      assert reloaded.rel_path == "MPB/Zé Ranulfo - Enxuga o Rato.mp3"
    end

    @tag :tmp_dir
    test "leaves low-confidence matches as pending suggestions, untouched on disk", %{
      tmp_dir: root
    } do
      File.mkdir_p!(Path.join(root, "Forró Roots"))
      File.write!(Path.join(root, "Forró Roots/Baiao.mp3"), "audio")

      insert(:track,
        rel_path: "Forró Roots/Baiao.mp3",
        filename: "Baiao.mp3",
        soundcharts_song:
          build(:soundcharts_song, credit_name: "Wesley Safadão", name: "Seis Cordas / Baião"),
        sc_match_confidence: :low
      )

      assert {:ok, %{created: 1}} = NameSync.propose()
      assert {:ok, %{applied: 0, failed: 0}} = NameSync.apply_auto()

      assert File.exists?(Path.join(root, "Forró Roots/Baiao.mp3"))
      assert [suggestion] = NameSync.list_by(status: :pending)
      assert suggestion.confidence == :low
      assert suggestion.to_filename == "Wesley Safadão - Seis Cordas - Baião.mp3"
    end

    @tag :tmp_dir
    test "skips files whose name already matches the canonical", %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/Artist - Song.mp3"), "audio")

      insert(:track,
        rel_path: "MPB/Artist - Song.mp3",
        filename: "Artist - Song.mp3",
        soundcharts_song: build(:soundcharts_song, credit_name: "Artist", name: "Song"),
        sc_match_confidence: :high
      )

      assert {:ok, %{created: 0}} = NameSync.propose()
    end

    test "proposes from the tags when there is no Soundcharts match, capped at :medium" do
      insert(:track,
        rel_path: "_Inbox/ekPJXrNwsAc.mp3",
        filename: "ekPJXrNwsAc.mp3",
        soundcharts_song_id: nil,
        tag_artist: "Luiz Gonzaga",
        tag_title: "Penerando"
      )

      assert {:ok, %{created: 1}} = NameSync.propose()

      assert [suggestion] = NameSync.list_by(status: :pending)
      assert suggestion.to_filename == "Luiz Gonzaga - Penerando.mp3"
      assert suggestion.confidence == :medium
      assert suggestion.reason == "tags: Luiz Gonzaga - Penerando"

      # never auto-applied: tag-backed proposals wait for review
      assert {:ok, %{applied: 0, failed: 0}} = NameSync.apply_auto()
    end

    test "skips unmatched tracks without usable tags or already-canonical names" do
      insert(:track,
        rel_path: "_Inbox/mystery.mp3",
        filename: "mystery.mp3",
        soundcharts_song_id: nil,
        tag_artist: nil,
        tag_title: nil
      )

      insert(:track,
        rel_path: "_Inbox/Luiz Gonzaga - Penerando.mp3",
        filename: "Luiz Gonzaga - Penerando.mp3",
        soundcharts_song_id: nil,
        tag_artist: "Luiz Gonzaga",
        tag_title: "Penerando"
      )

      assert {:ok, %{created: 0}} = NameSync.propose()
    end
  end

  describe "generated name limits" do
    @tag :tmp_dir
    test "keeps long metadata and the extension, including folder and collision space", %{
      tmp_dir: root
    } do
      dir = String.duplicate("p", 110)
      File.mkdir_p!(Path.join(root, dir))
      artist = String.duplicate("Á", 150)
      title = String.duplicate("🎵", 130)
      old = Path.join(dir, "original.flac")
      File.write!(Path.join(root, old), "ours")

      track =
        insert(:track,
          rel_path: old,
          filename: "original.flac",
          tag_artist: artist,
          tag_title: title
        )

      assert {:ok, %{created: 1}} = NameSync.propose()
      [proposal] = NameSync.list_by(status: :pending)
      assert proposal.reason == "tags: #{artist} - #{title}"
      assert proposal.to_filename =~ " - "
      assert proposal.to_filename =~ "Á"
      assert proposal.to_filename =~ "🎵"
      assert Path.extname(proposal.to_filename) == ".flac"
      assert byte_size(proposal.to_filename) <= 255
      assert length(String.codepoints(Path.join(dir, proposal.to_filename))) <= 255
      collision = Path.join([root, dir, proposal.to_filename])
      File.write!(collision, "other")

      assert {:ok, %{applied: 1, failed: 0}} = NameSync.apply_batch([proposal])
      moved = Tracks.get(track.id)
      assert String.ends_with?(moved.filename, " (2).flac")
      assert byte_size(moved.filename) <= 255
      assert length(String.codepoints(moved.rel_path)) <= 255
      assert File.read!(Path.join(root, moved.rel_path)) == "ours"
      assert File.read!(collision) == "other"
      assert {moved.tag_artist, moved.tag_title} == {artist, title}
      assert {:ok, %{created: 0}} = NameSync.propose()
      assert {:ok, _} = NameSync.undo(NameSync.get(proposal.id))
      assert File.read!(Path.join(root, old)) == "ours"
      assert Tracks.get(track.id).rel_path == old
      assert File.read!(collision) == "other"
    end

    @tag :tmp_dir
    test "a tenth version preserves both the short title and the full collision suffix", %{
      tmp_dir: root
    } do
      track =
        insert(:track,
          rel_path: "src.mp3",
          filename: "src.mp3",
          tag_artist: "A - " <> String.duplicate("B", 247),
          tag_title: "Z (1999)"
        )

      File.write!(Path.join(root, track.filename), "ours")

      for _ <- 1..9 do
        assert {:ok, candidate} = NameSync.filename_for(track, track.tag_artist, track.tag_title)
        File.write!(Path.join(root, candidate), "occupied")
      end

      assert {:ok, %{created: 1}} = NameSync.propose()
      [s] = NameSync.list_by(status: :pending)
      assert String.ends_with?(s.to_filename, " - Z (1999) (10).mp3")
      assert byte_size(s.to_filename) <= 255
      assert {:ok, %{applied: 1}} = NameSync.apply_batch([s])
      assert {:ok, %{created: 0}} = NameSync.propose()
      assert {:ok, _} = NameSync.undo(NameSync.get(s.id))
      assert File.read!(Path.join(root, track.filename)) == "ours"
    end

    @tag :tmp_dir
    test "an existing oversized proposal uses its original credit without shortening a DJ edit",
         %{tmp_dir: root} do
      dir = "Collection"
      File.mkdir_p!(Path.join(root, dir))
      old = Path.join(dir, "old.mp3")
      File.write!(Path.join(root, old), "source")
      artist = String.duplicate("A", 118)
      title = String.duplicate("Z", 125)

      track =
        insert(:track, rel_path: old, filename: "old.mp3", tag_artist: artist, tag_title: title)

      legacy = artist <> " - " <> title <> ".mp3"
      assert byte_size(legacy) <= 255
      assert byte_size(Path.join(dir, legacy)) > 255
      {:ok, _} = NameSync.propose()
      [proposal] = NameSync.list_by(status: :pending)
      old_proposal = proposal |> Ecto.Changeset.change(to_filename: legacy) |> Repo.update!()
      assert {:ok, %{applied: 1}} = NameSync.apply_batch([old_proposal])
      assert byte_size(Tracks.get(track.id).rel_path) <= 255
      assert {:ok, _} = NameSync.undo(NameSync.get(proposal.id))

      {:ok, _} = NameSync.propose()
      [new_proposal] = NameSync.list_by(status: :pending)
      {:ok, edited} = NameSync.edit_to(new_proposal, String.duplicate("W", 245) <> ".mp3")
      assert {:ok, %{failed: 1}} = NameSync.apply_batch([edited])
      assert File.read!(Path.join(root, old)) == "source"
      assert Tracks.get(track.id).rel_path == old
    end

    @tag :tmp_dir
    test "a deep folder fails only its own proposal and preserves the other track", %{
      tmp_dir: root
    } do
      dir = String.duplicate("d", 249)
      File.mkdir_p!(Path.join(root, dir))
      rel = Path.join(dir, "x.mp3")
      File.write!(Path.join(root, rel), "original")

      deep =
        insert(:track, rel_path: rel, filename: "x.mp3", tag_artist: "Artist", tag_title: "Title")

      insert(:track,
        rel_path: "other.mp3",
        filename: "other.mp3",
        tag_artist: "Other",
        tag_title: "Song"
      )

      assert {:ok, %{created: 1, errors: [{id, %Beatgrid.Error{code: :filename_too_long}}]}} =
               NameSync.propose()

      assert id == deep.id
      assert [%{to_filename: "Other - Song.mp3"}] = NameSync.list_by(status: :pending)
      assert File.read!(Path.join(root, rel)) == "original"
    end

    @tag :tmp_dir
    test "shortens long Soundcharts names against PostgreSQL's full relative path", %{
      tmp_dir: root
    } do
      dir = String.duplicate("d", 105)
      File.mkdir_p!(Path.join(root, dir))
      rel = Path.join(dir, "src.mp3")
      File.write!(Path.join(root, rel), "ours")
      credit = String.duplicate("A", 185)
      title = String.duplicate("T", 150)

      track =
        insert(:track,
          rel_path: rel,
          filename: "src.mp3",
          soundcharts_song: build(:soundcharts_song, credit_name: credit, name: title),
          sc_match_confidence: :high
        )

      assert {:ok, %{created: 1}} = NameSync.propose()
      [suggestion] = NameSync.list_by(status: :pending)
      assert suggestion.reason == "soundcharts: #{credit} - #{title}"
      assert {:ok, %{applied: 1}} = NameSync.apply_auto()
      moved = Tracks.get(track.id)
      assert byte_size(moved.rel_path) <= 255
      assert File.exists?(Path.join(root, moved.rel_path))
    end
  end

  describe "undo/1" do
    @tag :tmp_dir
    test "reverses an applied rename", %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/Old.mp3"), "a")

      track =
        insert(:track,
          rel_path: "MPB/Old.mp3",
          filename: "Old.mp3",
          soundcharts_song: build(:soundcharts_song, credit_name: "Artist", name: "New"),
          sc_match_confidence: :high
        )

      {:ok, _} = NameSync.propose()
      {:ok, _} = NameSync.apply_auto()
      assert [applied] = NameSync.list_by(status: :applied)

      assert {:ok, _undone} = NameSync.undo(applied)
      assert File.exists?(Path.join(root, "MPB/Old.mp3"))
      assert Tracks.get(track.id).filename == "Old.mp3"
    end
  end
end
