defmodule Beatgrid.OperationsTest do
  # async: false — undo_batch/1 touches disk and overrides :library_root.
  use Beatgrid.DataCase, async: false

  alias Beatgrid.Library
  alias Beatgrid.Library.{NameSync, Tracks}
  alias Beatgrid.Operations
  alias Beatgrid.Organization

  setup :isolate_library_root

  setup tags do
    if root = tags[:tmp_dir] do
      File.mkdir_p!(Path.join(root, "_Inbox"))
    end

    :ok
  end

  describe "record/1, list_by/1, count/1" do
    test "records an operation (defaults to :applied) and filters it back" do
      track = insert(:track)
      batch = Uniq.UUID.uuid7()

      assert {:ok, op} =
               Operations.record(%{
                 track_id: track.id,
                 kind: :rename,
                 from: "Old.mp3",
                 to: "New.mp3",
                 batch_id: batch
               })

      assert op.status == :applied
      assert Operations.count(batch_id: batch) == 1
      assert [found] = Operations.list_by(batch_id: batch, kind: :rename)
      assert found.id == op.id
      assert Operations.list_by(batch_id: batch, status: :undone) == []
    end

    test "list_by accepts compound ordering and breaks timestamp ties before applying the limit" do
      track = insert(:track)
      timestamp = ~U[2026-11-27 12:00:00Z]

      operations =
        for _ <- 1..2 do
          {:ok, op} =
            Operations.record(%{
              track_id: track.id,
              kind: :quarantine,
              batch_id: Uniq.UUID.uuid7()
            })

          op |> Ecto.Changeset.change(inserted_at: timestamp) |> Repo.update!()
        end

      expected = Enum.max_by(operations, & &1.id)

      assert [%{id: id}] =
               Operations.list_by(
                 track_id: track.id,
                 kind: :quarantine,
                 order_by: [desc: :inserted_at, desc: :id],
                 limit: 1
               )

      assert id == expected.id
    end

    test "requires kind, batch_id and track_id" do
      assert {:error, changeset} = Operations.record(%{from: "x"})
      assert %{kind: _, batch_id: _, track_id: _} = errors_on(changeset)
    end
  end

  describe "recording operations in one millisecond" do
    @earlier "019b76da-a800-7000-8000-000000000002"
    @later "019b76da-a800-7000-8000-000000000001"

    defp record_at_tick(track, kind, id) do
      Repo.insert!(%Operations.Operation{
        track_id: track.id,
        kind: kind,
        id: id,
        batch_id: id,
        inserted_at: ~U[2026-01-01 00:00:00Z]
      })
    end

    test "status updates and caller-supplied order cannot rewrite the evidence" do
      attrs = %{
        track_id: insert(:track).id,
        kind: :gain,
        batch_id: @earlier,
        source_sha256: String.duplicate("1", 64),
        recording_sha256: String.duplicate("2", 64),
        recorded_order: -1
      }

      assert {:ok, op} = Operations.record(attrs)
      assert is_integer(op.recorded_order) and op.recorded_order > 0

      edits = %{source_sha256: nil, recording_sha256: nil, recorded_order: -2, status: :undone}
      row = op |> Operations.Operation.changeset(edits) |> Repo.update!() |> Repo.reload!()
      assert row.status == :undone
      assert row.source_sha256 == attrs.source_sha256
      assert row.recording_sha256 == attrs.recording_sha256
      assert row.recorded_order == op.recorded_order
    end

    test "the backup and the panel select the last gain, not the greater random suffix" do
      track = insert(:track)
      first = record_at_tick(track, :gain, @earlier)
      last = record_at_tick(track, :gain, @later)
      assert Operations.latest_gain_operation(track.id).id == last.id
      assert [batch] = Operations.gain_batches()
      assert batch.batch_ids == [last.id, first.id]
    end

    test "restoring the first gain supersedes the adoption that came after it" do
      track = insert(:track)
      gain = record_at_tick(track, :gain, @earlier)
      record_at_tick(track, :adopt, @later)
      assert Operations.adopted_since?(gain)
      assert :ok = Operations.supersede_adoption(gain)
      assert Operations.latest_adoption(track.id).status == :failed
    end

    test "a gain applied to the adopted copy does not supersede it" do
      track = insert(:track)
      record_at_tick(track, :adopt, @earlier)
      gain = record_at_tick(track, :gain, @later)
      refute Operations.adopted_since?(gain)
      assert :ok = Operations.supersede_adoption(gain)
      assert Operations.latest_adoption(track.id).status == :applied
    end

    test "manual moves and batch history use the same order as recovery" do
      track = insert(:track)
      first = record_at_tick(track, :move, @earlier)
      last = record_at_tick(track, :move, @later)
      assert Operations.OperationQuery.latest_move_since(first) == {last.id, :applied}
      assert [latest, previous] = Operations.recent_batches()
      assert latest.batch_id == last.batch_id
      assert previous.batch_id == first.batch_id
    end

    test "the latest adoption belongs to the last operation" do
      track = insert(:track)
      record_at_tick(track, :adopt, @earlier)
      last = record_at_tick(track, :adopt, @later)
      assert Operations.latest_adoption(track.id).id == last.id
      refute Operations.adopted_since?(last)
    end
  end

  describe "recent_batches/1" do
    test "groups the disk writes into batches a DJ can still undo" do
      track = insert(:track)
      older = Uniq.UUID.uuid7()
      newer = Uniq.UUID.uuid7()

      for {batch, kind} <- [{older, :rename}, {newer, :move}, {newer, :tag}] do
        {:ok, _} =
          Operations.record(%{track_id: track.id, kind: kind, batch_id: batch, to: "x"})
      end

      # Real batches are minutes apart; two uuid7() in a row share a millisecond
      # and would leave the ordering to the v7 random bits. Age the older batch
      # so the test pins the actual ordering column, not a coin flip.
      age_batch(older, -60)

      assert [first, second] = Operations.recent_batches(limit: 5)

      # Newest first: the DJ undoes what he just did, not what he did an hour ago.
      assert first.batch_id == newer
      assert first.count == 2
      assert first.kinds == %{move: 1, tag: 1}
      assert first.left == 2
      assert first.undoable?
      refute first.by_ai?
      assert second.batch_id == older
      assert second.count == 1
    end

    test "a batch already undone is listed but no longer offers an undo" do
      track = insert(:track)
      batch = Uniq.UUID.uuid7()
      {:ok, op} = Operations.record(%{track_id: track.id, kind: :rename, batch_id: batch})
      {:ok, _} = op |> Ecto.Changeset.change(status: :undone) |> Beatgrid.Repo.update()

      assert [only] = Operations.recent_batches(limit: 5)
      assert only.batch_id == batch
      assert only.left == 0
      refute only.undoable?
    end

    test "says how many changes would still come back from a batch undone in part" do
      batch = Uniq.UUID.uuid7()

      [first | _] =
        for _ <- 1..3 do
          {:ok, op} =
            Operations.record(%{track_id: insert(:track).id, kind: :rename, batch_id: batch})

          op
        end

      {:ok, _} = first |> Ecto.Changeset.change(status: :undone) |> Beatgrid.Repo.update()

      assert [%{count: 3, left: 2, undoable?: true}] = Operations.recent_batches(limit: 5)
    end

    test "legacy same-second batches fall back to the original batch_id order" do
      track = insert(:track)
      # Hand-picked v7-shaped ids where byte order is unambiguous.
      low = "01900000-0000-7000-8000-000000000001"
      high = "01900000-0000-7000-8000-000000000002"

      for batch <- [high, low] do
        {:ok, _} = Operations.record(%{track_id: track.id, kind: :rename, batch_id: batch})
      end

      import Ecto.Query

      # A row predating the sequence has no trustworthy order within a second.
      Repo.update_all(from(o in Operations.Operation, where: o.track_id == ^track.id),
        set: [recorded_order: nil, inserted_at: ~U[2026-01-01 00:00:00Z]]
      )

      assert [first, second] = Operations.recent_batches(limit: 5)
      assert first.batch_id == high
      assert second.batch_id == low
    end

    defp age_batch(batch_id, seconds) do
      import Ecto.Query

      Beatgrid.Repo.update_all(
        from(o in Beatgrid.Operations.Operation, where: o.batch_id == ^batch_id),
        set: [inserted_at: DateTime.add(DateTime.utc_now(), seconds, :second)]
      )
    end

    test "gain batches stay out: the Painel owns those, with their own restore" do
      track = insert(:track)

      {:ok, _} =
        Operations.record(%{track_id: track.id, kind: :gain, batch_id: Uniq.UUID.uuid7()})

      assert Operations.recent_batches(limit: 5) == []
    end
  end

  describe "quarantine restoration identity" do
    @tag :tmp_dir
    test "undoing an old same-path record leaves the file quarantined", %{tmp_dir: root} do
      path = "_Quarantine/dupla.mp3"
      File.mkdir_p!(Path.join(root, "_Quarantine"))
      File.write!(Path.join(root, path), "audio")
      track = insert(:track, status: :quarantined, rel_path: path)

      {:ok, noop} =
        Operations.record(%{
          track_id: track.id,
          kind: :quarantine,
          from: path,
          to: path,
          batch_id: Uniq.UUID.uuid7()
        })

      assert :undone = Operations.undo_operation(noop)
      assert Tracks.get(track.id).status == :quarantined
      assert File.read!(Path.join(root, path)) == "audio"
    end

    @tag :tmp_dir
    test "an old batch cannot restore a newer quarantine even when the destination is reused", %{
      tmp_dir: root
    } do
      File.mkdir_p!(Path.join(root, "_Quarantine"))
      path = "_Quarantine/same.mp3"
      File.write!(Path.join(root, path), "new quarantine")
      track = insert(:track, status: :quarantined, rel_path: path, filename: "same.mp3")

      {:ok, old} =
        Operations.record(%{
          track_id: track.id,
          kind: :quarantine,
          from: "MPB/old.mp3",
          to: path,
          batch_id: Uniq.UUID.uuid7()
        })

      {:ok, new} =
        Operations.record(%{
          track_id: track.id,
          kind: :quarantine,
          from: "_Inbox/same.mp3",
          to: path,
          batch_id: Uniq.UUID.uuid7()
        })

      # The operation IDs are UUID v7, but two test inserts can share a millisecond.
      age_batch(old.batch_id, -60)

      assert {:ok, %{undone: 0, failed: 1}} = Operations.undo_batch(old.batch_id)
      assert Tracks.get(track.id).rel_path == path
      assert File.read!(Path.join(root, path)) == "new quarantine"
      assert {:ok, %{undone: 1, failed: 0}} = Operations.undo_batch(new.batch_id)
      assert Tracks.get(track.id).rel_path == "_Inbox/same.mp3"
      assert File.read!(Path.join(root, "_Inbox/same.mp3")) == "new quarantine"
      assert :undone = Operations.undo_operation(new)
      assert Tracks.get(track.id).rel_path == "_Inbox/same.mp3"
      assert File.read!(Path.join(root, "_Inbox/same.mp3")) == "new quarantine"
    end

    @tag :tmp_dir
    test "a different current path is not restored by a stale exact-path record", %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "_Quarantine"))
      path = "_Quarantine/new.mp3"
      File.write!(Path.join(root, path), "new quarantine")
      track = insert(:track, status: :quarantined, rel_path: path, filename: "new.mp3")

      {:ok, op} =
        Operations.record(%{
          track_id: track.id,
          kind: :quarantine,
          from: "_Inbox/old.mp3",
          to: "_Quarantine/old.mp3",
          batch_id: Uniq.UUID.uuid7()
        })

      assert :failed = Operations.undo_operation(op)
      assert Tracks.get(track.id).rel_path == path
      assert File.read!(Path.join(root, path)) == "new quarantine"
    end

    @tag :tmp_dir
    test "a latest legacy quarantine record can restore its file", %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "_Quarantine"))
      path = "_Quarantine/legacy.mp3"
      File.write!(Path.join(root, path), "legacy quarantine")
      track = insert(:track, status: :quarantined, rel_path: path, filename: "legacy.mp3")

      {:ok, op} =
        Operations.record(%{
          track_id: track.id,
          kind: :quarantine,
          from: "_Inbox/legacy.mp3",
          to: "_Quarantine",
          batch_id: Uniq.UUID.uuid7()
        })

      assert :undone = Operations.undo_operation(op)
      assert Tracks.get(track.id).rel_path == "_Inbox/legacy.mp3"
      assert File.read!(Path.join(root, "_Inbox/legacy.mp3")) == "legacy quarantine"
    end
  end

  test "latest_applied_by_track/2 answers the newest applied operation per track in one read" do
    one = insert(:track, rel_path: "um.mp3")
    two = insert(:track, rel_path: "dois.mp3")
    none = insert(:track, rel_path: "nenhum.mp3")

    gain = fn track, to, status ->
      {:ok, op} =
        Operations.record(%{
          track_id: track.id,
          kind: :gain,
          status: status,
          from: "1.0",
          to: to,
          batch_id: Uniq.UUID.uuid7()
        })

      op
    end

    # Timestamps are second-precision and two UUID v7 of the same millisecond
    # carry no order, so the older rows are dated explicitly.
    at = fn op, at -> op |> Ecto.Changeset.change(inserted_at: at) |> Repo.update!() end

    _older = gain.(one, "old", :applied) |> at.(~U[2020-01-01 00:00:00Z])
    newest = gain.(one, "new", :applied)
    _undone = gain.(two, "undone", :undone)
    kept = gain.(two, "kept", :applied) |> at.(~U[2020-01-01 00:00:00Z])

    {:ok, _other_kind} =
      Operations.record(%{
        track_id: one.id,
        kind: :quarantine,
        status: :applied,
        from: "um.mp3",
        to: "_Quarantine/um.mp3",
        batch_id: Uniq.UUID.uuid7()
      })

    latest = Operations.latest_applied_by_track([one.id, two.id, none.id], :gain)

    assert Map.keys(latest) |> Enum.sort() == Enum.sort([one.id, two.id])
    assert latest[one.id].id == newest.id
    assert latest[two.id].id == kept.id
    assert Operations.latest_applied_by_track([], :gain) == %{}
  end

  describe "undo_batch/1" do
    @tag :tmp_dir
    test "reverts an applied rename and an applied move in one batch", %{tmp_dir: root} do
      insert(:genre_folder, key: "mpb", dir_name: "MPB")

      # --- applied rename fixture ---
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/Old.mp3"), "a")

      rtrack =
        insert(:track,
          rel_path: "MPB/Old.mp3",
          filename: "Old.mp3",
          genre_folder: "mpb",
          soundcharts_song: build(:soundcharts_song, credit_name: "Artist", name: "New"),
          sc_match_confidence: :high
        )

      {:ok, _} = NameSync.propose()
      {:ok, %{applied: 1}} = NameSync.apply_auto()
      [rename] = NameSync.list_by(status: :applied)

      # --- applied move fixture ---
      File.write!(Path.join(root, "_Inbox/song.mp3"), "audio")

      mtrack =
        insert(:track, rel_path: "_Inbox/song.mp3", filename: "song.mp3", genre_folder: nil)

      {:ok, move} =
        Organization.create_suggestion(%{
          track_id: mtrack.id,
          from_rel_path: "_Inbox/song.mp3",
          to_genre_folder: "mpb",
          source: :claude
        })

      {:ok, %{applied: 1}} = Organization.apply_batch([move])

      # --- log both into one operations batch ---
      batch = Uniq.UUID.uuid7()

      {:ok, _} =
        Operations.record(%{
          track_id: rtrack.id,
          kind: :rename,
          from: "Old.mp3",
          to: "Artist - New.mp3",
          batch_id: batch,
          suggestion_id: rename.id
        })

      {:ok, _} =
        Operations.record(%{
          track_id: mtrack.id,
          kind: :move,
          from: "_Inbox/song.mp3",
          to: "mpb",
          batch_id: batch,
          suggestion_id: move.id
        })

      assert {:ok, %{undone: 2, failed: 0}} = Operations.undo_batch(batch)

      # rename reverted on disk + suggestion :undone
      assert File.exists?(Path.join(root, "MPB/Old.mp3"))
      assert Tracks.get(rtrack.id).filename == "Old.mp3"
      assert NameSync.get(rename.id).status == :undone

      # move reverted on disk + suggestion :undone
      assert File.exists?(Path.join(root, "_Inbox/song.mp3"))
      assert Tracks.get(mtrack.id).rel_path == "_Inbox/song.mp3"
      assert Organization.get(move.id).status == :undone

      # operations themselves are now :undone
      assert Operations.count(batch_id: batch, status: :undone) == 2
    end

    @tag :tmp_dir
    test "reverts a manual move (suggestion_id: nil) back to its original folder", %{
      tmp_dir: root
    } do
      insert(:genre_folder, key: "mpb", dir_name: "MPB")
      insert(:genre_folder, key: "forro", dir_name: "Forró")

      # the file currently sits in Forró (it was moved there); undo sends it back to MPB
      File.mkdir_p!(Path.join(root, "Forró"))
      File.write!(Path.join(root, "Forró/x.mp3"), "audio")

      track =
        insert(:track,
          status: :present,
          rel_path: "Forró/x.mp3",
          filename: "x.mp3",
          genre_folder: "forro"
        )

      batch = Uniq.UUID.uuid7()

      {:ok, _} =
        Operations.record(%{
          track_id: track.id,
          kind: :move,
          from: "MPB/x.mp3",
          to: "forro",
          batch_id: batch,
          suggestion_id: nil
        })

      assert {:ok, %{undone: 1, failed: 0}} = Operations.undo_batch(batch)

      assert File.exists?(Path.join(root, "MPB/x.mp3"))
      refute File.exists?(Path.join(root, "Forró/x.mp3"))
      assert Tracks.get(track.id).rel_path == "MPB/x.mp3"
      assert Tracks.get(track.id).genre_folder == "mpb"
    end
  end

  describe "undoing after a later rename" do
    setup do
      insert(:genre_folder, key: "forro", display_name: "Forró", dir_name: "Forró")
      Mox.stub(Beatgrid.Tagging.Mock, :write_genre, fn _path, _genre -> :ok end)
      :ok
    end

    defp inbox_track(root, name) do
      File.write!(Path.join(root, "_Inbox/#{name}"), "audio")
      insert(:track, rel_path: "_Inbox/#{name}", filename: name)
    end

    @tag :tmp_dir
    test "a move gives the folder back and keeps the name", %{tmp_dir: root} do
      track = inbox_track(root, "dQw4w9WgXcQ.mp3")
      {:ok, moved, batch} = Library.move_to_folder(track, "forro")
      {:ok, _} = Library.rename(moved, "Trio - Xote.mp3")

      assert {:ok, %{failed: 0}} = Operations.undo_batch(batch)
      assert Tracks.get(track.id).rel_path == "_Inbox/Trio - Xote.mp3"
      assert File.read!(Path.join(root, "_Inbox/Trio - Xote.mp3")) == "audio"
    end

    @tag :tmp_dir
    test "a number the move itself added goes away with the move", %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "Forró"))
      File.write!(Path.join(root, "Forró/x.mp3"), "other song")
      track = inbox_track(root, "x.mp3")
      {:ok, %{rel_path: "Forró/x (2).mp3"}, batch} = Library.move_to_folder(track, "forro")

      assert {:ok, %{failed: 0}} = Operations.undo_batch(batch)
      assert Tracks.get(track.id).rel_path == "_Inbox/x.mp3"
    end

    @tag :tmp_dir
    test "a name and a folder approved together both go back", %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "Forró"))
      File.write!(Path.join(root, "Forró/y.mp3"), "other song")
      track = inbox_track(root, "x.mp3")
      from = %{track_id: track.id, from_rel_path: track.rel_path}

      rename =
        Repo.insert!(
          struct!(
            Beatgrid.Library.RenameSuggestion,
            Map.merge(from, %{from_filename: "x.mp3", to_filename: "y.mp3"})
          )
        )

      {:ok, move} =
        Organization.create_suggestion(
          Map.merge(from, %{to_genre_folder: "forro", source: :claude})
        )

      assert {:ok, %{applied: 2, batch_id: batch}} =
               Beatgrid.Review.apply_selected([rename.id, move.id])

      assert Tracks.get(track.id).rel_path == "Forró/y (2).mp3"
      assert {:ok, %{failed: 0}} = Operations.undo_batch(batch)
      assert Tracks.get(track.id).rel_path == "_Inbox/x.mp3"
    end

    @tag :tmp_dir
    test "a Revisão rename leaves the name the DJ typed since", %{tmp_dir: root} do
      track = inbox_track(root, "x.mp3")

      suggestion =
        Repo.insert!(%Beatgrid.Library.RenameSuggestion{
          track_id: track.id,
          from_rel_path: track.rel_path,
          from_filename: "x.mp3",
          to_filename: "y.mp3"
        })

      assert {:ok, %{applied: 1, batch_id: batch}} =
               Beatgrid.Review.apply_selected([suggestion.id])

      {:ok, _} = Library.rename(Tracks.get(track.id), "z.mp3")
      assert {:ok, %{undone: 0, failed: 1}} = Operations.undo_batch(batch)
      assert Tracks.get(track.id).filename == "z.mp3"

      # Back to the reviewed name by hand, the undo is available again.
      {:ok, _} = Library.rename(Tracks.get(track.id), "y.mp3")
      assert {:ok, %{undone: 1, failed: 0}} = Operations.undo_batch(batch)
      assert Tracks.get(track.id).filename == "x.mp3"
    end
  end

  describe "gain_batches/0" do
    import Beatgrid.Factory

    defp gain(batch_id, from, at, attrs \\ %{}) do
      {:ok, op} =
        Operations.record(
          Map.merge(
            %{track_id: insert(:track).id, kind: :gain, from: from, to: "x", batch_id: batch_id},
            attrs
          )
        )

      op |> Ecto.Changeset.change(inserted_at: at) |> Beatgrid.Repo.update!()
    end

    test "lists batches newest first and folds neighbouring one-track batches into one row" do
      [big, old, a, b] = for _ <- 1..4, do: Ecto.UUID.generate()

      gain(old, "1.0", ~U[2026-06-30 18:00:00Z])
      gain(big, "-5.6", ~U[2026-12-06 19:13:00Z])
      gain(big, "7.7", ~U[2026-12-06 19:13:00Z], %{status: :undone})
      gain(a, "-0.8", ~U[2026-12-06 23:00:00Z])
      gain(b, "4.1", ~U[2026-12-07 00:06:00Z])

      assert [imports, batch, oldest] = Operations.gain_batches()

      assert %{key: ^b, batch_ids: [^b, ^a], count: 2, applied: 2, min_db: -0.8, max_db: 4.1} =
               imports

      assert imports.since == ~U[2026-12-06 23:00:00Z]
      assert imports.at == ~U[2026-12-07 00:06:00Z]

      assert %{key: ^big, batch_ids: [^big], count: 2, applied: 1, min_db: -5.6, max_db: 7.7} =
               batch

      # a one-track batch away from the others stays its own row
      assert %{key: ^old, batch_ids: [^old], count: 1} = oldest
    end

    test "gain_entries/1 says which tracks still carry the batch's gain" do
      batch = Ecto.UUID.generate()
      kept = gain(batch, "2.0", ~U[2026-12-01 10:00:00Z])
      replaced = gain(batch, "3.0", ~U[2026-12-01 10:00:00Z])
      gain(Ecto.UUID.generate(), "1.0", ~U[2026-12-02 10:00:00Z], %{track_id: replaced.track_id})

      entries = Map.new(Operations.gain_entries([batch]), &{&1.operation.id, &1})

      assert %{current?: true, backup?: false, gain_db: 2.0} = entries[kept.id]
      assert %{current?: false} = entries[replaced.id]
    end
  end
end
