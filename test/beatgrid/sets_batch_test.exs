defmodule Beatgrid.SetsBatchTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.Library.Tracks
  alias Beatgrid.Repo
  alias Beatgrid.Sets
  alias Beatgrid.Sets.SetTrack

  defp rankable_track(n) do
    song = build(:soundcharts_song, camelot: "8A", tempo_bpm: 120.0, energy: 0.6)

    insert(:track,
      soundcharts_song: song,
      status: :present,
      genre_folder: "forro",
      tag_artist: "Artist #{n}",
      tag_title: "Song #{n}"
    )
  end

  defp filled_set(tracks) do
    {:ok, set} = Sets.create("Fila")
    for track <- tracks, do: {:ok, _} = Sets.append(set, track)
    set
  end

  describe "append/3 position integrity" do
    test "appending after a library deletion cascaded a hole keeps positions unique" do
      [a, b, c, d] = for n <- 1..4, do: rankable_track(n)
      set = filled_set([a, b, c])

      {:ok, _} = Tracks.delete(b)
      {:ok, _} = Sets.append(set, d)

      entries = Sets.entries(set)
      positions = Enum.map(entries, & &1.position)
      assert Enum.map(entries, & &1.track.id) == [a.id, c.id, d.id]
      assert positions == Enum.uniq(positions)
    end
  end

  describe "move_to_position/3" do
    test "moves directly to an occupied ordinal and preserves the other tracks across a gap" do
      [a, b, c, d, e] = for n <- 1..5, do: rankable_track(n)
      set = filled_set([a, b, c, d, e])
      {:ok, _} = Tracks.delete(b)
      id = set.id
      Sets.subscribe_set(id)

      assert {:ok, 2} = Sets.move_to_position(set, e.id, 2)

      assert Enum.map(Sets.entries(set), &{&1.track.id, &1.position}) ==
               [{a.id, 1}, {e.id, 2}, {c.id, 3}, {d.id, 4}]

      assert_receive {:set_changed, ^id}
      assert {:ok, 2} = Sets.move_to_position(set, e.id, 2)
      refute_receive {:set_changed, ^id}, 100
    end

    test "rejects positions outside the currently locked sequence and stale membership" do
      [a, b, c] = for n <- 1..3, do: rankable_track(n)
      set = filled_set([a, b, c])
      :ok = Sets.remove(set, c)
      Sets.subscribe_set(set.id)

      for invalid <- [3, 0, -1, "2", nil] do
        assert {:error, %Beatgrid.Error{code: :invalid_position, details: %{max_position: 2}}} =
                 Sets.move_to_position(set, a.id, invalid)
      end

      assert {:error, %Beatgrid.Error{code: :track_not_in_set}} =
               Sets.move_to_position(set, c.id, 1)

      assert Enum.map(Sets.tracks(set), & &1.id) == [a.id, b.id]
      refute_receive {:set_changed, _}, 100

      {:ok, _} = Sets.delete(set)
      assert_receive {:set_changed, _}
      assert {:error, %Beatgrid.Error{code: :set_not_found}} = Sets.move_to_position(set, a.id, 1)
      refute_receive {:set_changed, _}, 100
    end

    test "moving down preserves a legacy transition's actual predecessor and the track's role" do
      [a, b, c, d] = for n <- 1..4, do: rankable_track(n)
      set = filled_set([a, b])
      {:ok, _} = Sets.append_quiet(set, c, "pico", %{"learned_from_ms" => 95_000})
      {:ok, _} = Sets.append(set, d)

      assert {:ok, 3} = Sets.move_to_position(set, b.id, 3)
      [first, receiving, third, last] = Sets.entries(set)

      assert [first.track.id, receiving.track.id, third.track.id, last.track.id] ==
               [a.id, c.id, b.id, d.id]

      assert receiving.role == "pico"

      assert receiving.transition == %{
               "learned_from_ms" => 95_000,
               "learned_from_track_id" => b.id
             }
    end
  end

  describe "batch fills notify subscribers once" do
    setup do
      for n <- 1..12, do: rankable_track(n)
      {:ok, set} = Sets.create("Set")
      Sets.subscribe_set(set.id)
      %{set: set}
    end

    test "auto_fill/2", %{set: set} do
      {:ok, _} = Sets.auto_fill(set, count: 3)

      assert_receive {:set_changed, _}, 500
      refute_receive {:set_changed, _}, 100
      assert length(Sets.tracks(set)) == 3
    end

    test "fill_section/3", %{set: set} do
      {:ok, _} = Sets.fill_section(set, "pico", 3)

      assert_receive {:set_changed, _}, 500
      refute_receive {:set_changed, _}, 100
      assert Enum.all?(Sets.entries(set), &(&1.role == "pico"))
    end

    test "plan/2", %{set: set} do
      {:ok, _} = Sets.plan(set, %{"mode" => "tracks", "track_count" => "6"})

      assert_receive {:set_changed, _}, 2_000
      refute_receive {:set_changed, _}, 100
    end
  end

  test "a failed second insert rolls back an appended plan without broadcasting" do
    [tail, _a, _b] = for n <- 1..3, do: rankable_track(n)
    {:ok, set} = Sets.create("Falha no preenchimento")
    {:ok, row} = Sets.append(set, tail)

    # The persisted integer column permits max-1 and the first new slot at max,
    # but the second new slot cannot be encoded. No fake persistence is needed.
    {:ok, row} = row |> SetTrack.changeset(%{position: 2_147_483_646}) |> Repo.update()
    before = Sets.entries(set)
    id = set.id
    Sets.subscribe_set(id)

    assert_raise DBConnection.EncodeError, fn ->
      Sets.plan(set, %{"mode" => "tracks", "track_count" => "2", "fill_mode" => "append"})
    end

    assert Sets.entries(set) == before
    assert Repo.reload!(row).position == 2_147_483_646
    refute_receive {:set_changed, ^id}, 100
  end

  describe "carrying a selection" do
    setup do
      tracks = for n <- 1..5, do: rankable_track(n)
      %{set: filled_set(tracks), tracks: tracks, order: Enum.map(tracks, & &1.id)}
    end

    test "the preview respects authored pauses, disabled transitions and suppressed cadence",
         %{set: set, tracks: [_, b, c, d, e]} do
      {:ok, _} = Sets.set_breather(set, b, true)
      {:ok, _} = Sets.set_breather(set, c, false)
      {:ok, _} = Sets.connect(set, d, %{"enabled" => false, "breather" => true})
      {:ok, _} = Sets.connect(set, e, %{"type" => "cut"})

      assert [
               %{position: 2, leaves: %{breather: true}},
               %{position: 3, leaves: %{breather: false}},
               %{position: 4, enters: %{breather: true}, leaves: %{breather: false}}
             ] = Sets.places(Sets.entries(set), [e.id])
    end

    test "a single change notification and exact undo for a scattered block",
         %{set: set, tracks: [a, b, c, d, e], order: order} do
      {:ok, _} = Sets.connect(set, b, %{"type" => "fade", "breather" => false})
      {:ok, _} = Sets.set_breather(set, d, true)
      before = Sets.entries(set)
      id = set.id
      Sets.subscribe_set(id)

      assert {:ok, :unchanged} = Sets.move_block_for_undo(set, [b.id], 2, order)
      refute_received {:set_changed, ^id}
      assert {:ok, rewrite} = Sets.move_block_for_undo(set, [d.id, b.id], 4, order)
      assert rewrite.order == [a.id, c.id, e.id, b.id, d.id]
      assert Enum.map(Sets.entries(set), & &1.track.id) == rewrite.order
      assert_receive {:set_changed, ^id}
      refute_received {:set_changed, ^id}

      assert :ok = Sets.restore_all(set, rewrite)
      assert Sets.entries(set) == before
    end

    test "rejects stale orders, incomplete selections and newer decisions on the same order",
         %{set: set, tracks: [_, b, c, _, _], order: order} do
      assert {:error, %Beatgrid.Error{code: :track_not_in_set}} =
               Sets.move_block_for_undo(set, [c.id, Ecto.UUID.generate()], 2, order)

      assert {:ok, rewrite} = Sets.move_block_for_undo(set, [c.id], 2, order)

      assert {:error, %Beatgrid.Error{code: :stale_order}} =
               Sets.move_block_for_undo(set, [b.id], 1, order)

      {:ok, _} = Sets.set_breather(set, b, true)
      updated = Sets.entries(set)
      assert {:error, %Beatgrid.Error{code: :stale_order}} = Sets.restore_all(set, rewrite)
      assert Sets.entries(set) == updated
    end
  end

  describe "restore_all/2" do
    setup do
      tracks = for n <- 1..6, do: rankable_track(n)
      set = filled_set(Enum.take(tracks, 3))
      %{set: set, tracks: tracks}
    end

    test "puts every seat back as it was before a plan or a remix", %{
      set: set,
      tracks: [_, b, c | _]
    } do
      {:ok, _} = Sets.connect(set, b, %{"type" => "fade", "breather" => false})
      {:ok, row} = Sets.connect(set, c, %{"type" => "echo"})
      learned = Map.put(row.transition, "learned_from_ms", 110_000)
      {:ok, _} = row |> SetTrack.changeset(%{role: "pico", transition: learned}) |> Repo.update()
      before = Sets.entries(set)

      for edit <- [
            &Sets.plan(&1, %{"mode" => "tracks", "track_count" => "4"}),
            &Sets.plan(&1, %{"mode" => "tracks", "track_count" => "2", "fill_mode" => "append"}),
            &Sets.remix/1
          ] do
        assert {:ok, rewrite} = edit.(set)
        refute Sets.entries(set) == before
        assert Sets.restore_all(set, rewrite) == :ok
        assert Sets.entries(set) == before
      end
    end

    test "never overwrites a newer order", %{set: set} do
      {:ok, rewrite} = Sets.plan(set, %{"mode" => "tracks", "track_count" => "4"})
      :ok = Sets.remove(set, hd(Sets.tracks(set)))
      newer = Sets.entries(set)

      assert {:error, %Beatgrid.Error{code: :stale_order}} = Sets.restore_all(set, rewrite)
      assert Sets.entries(set) == newer
    end

    test "keeps the plan when one of the old recordings left the library", %{set: set} do
      [gone | _] = Sets.tracks(set)

      {:ok, rewrite} =
        Sets.plan(set, %{"mode" => "tracks", "track_count" => "2", "fill_mode" => "append"})

      {:ok, _} = Tracks.delete(gone)
      planned = Sets.entries(set)
      rewrite = %{rewrite | order: Enum.map(planned, & &1.track.id)}

      assert {:error, %Ecto.Changeset{}} = Sets.restore_all(set, rewrite)
      assert Sets.entries(set) == planned
    end
  end

  test "extending connects only new boundaries and preserves manual and disconnected pairs" do
    [a, b, c, d] = for n <- 1..4, do: rankable_track(n)
    set = filled_set([a, b, c])
    {:ok, _} = Sets.connect(set, b, %{"type" => "fade", "breather" => false})
    before = Sets.entries(set)

    assert {:ok, _} = Sets.plan(set, %{"fill_mode" => "append", "track_count" => "2"})
    {original, [added]} = Enum.split(Sets.entries(set), 3)
    assert Enum.map(original, & &1.transition) == Enum.map(before, & &1.transition)
    assert added.track.id == d.id
    assert added.transition["enabled"]
  end

  test "a small candidate pool gets a complete energy arc even when more tracks were requested" do
    for n <- 1..4, do: rankable_track(n)
    {:ok, set} = Sets.create("Curto")

    assert {:ok, _} = Sets.plan(set, %{"mode" => "tracks", "track_count" => "80"})
    entries = Sets.entries(set)
    assert length(entries) == 4
    assert hd(entries).role == "abertura"
    assert List.last(entries).role == "queda"
  end

  describe "create_filled/2" do
    test "creates the set with the tracks in order and every pair connected" do
      tracks = for n <- 1..3, do: rankable_track(n)

      assert {:ok, set} = Sets.create_filled("Playlist do YouTube", tracks)

      entries = Sets.entries(set)
      assert set.name == "Playlist do YouTube"
      assert Enum.map(entries, & &1.track.id) == Enum.map(tracks, & &1.id)
      assert [nil | transitions] = Enum.map(entries, & &1.transition)
      assert Enum.all?(transitions, &is_map/1)
    end

    test "a failing row rolls the whole creation back" do
      ghost = build(:track, id: Uniq.UUID.uuid7(), status: :present)

      assert {:error, _} = Sets.create_filled("Meio a meio", [rankable_track(1), ghost])
      assert Sets.list() == []
    end

    test "an invalid name surfaces the changeset instead of raising" do
      assert {:error, %Ecto.Changeset{}} = Sets.create_filled(nil, [])
    end
  end

  describe "stale membership" do
    test "filling a deleted set returns a domain error without announcing a fill" do
      candidate = rankable_track(1)
      deleted = filled_set([])
      remaining = filled_set([])
      {:ok, _} = Sets.delete(deleted)
      Sets.subscribe_set(deleted.id)

      assert {:error, %Beatgrid.Error{code: :set_not_found}} = Sets.auto_fill(deleted, count: 1)

      assert {:error, %Beatgrid.Error{code: :set_not_found}} =
               Sets.fill_section(deleted, "pico", 1)

      assert Sets.list() |> Enum.map(& &1.id) == [remaining.id]
      assert Sets.entries(remaining) == []
      assert Tracks.get(candidate.id)
      refute_receive {:set_changed, _id}, 100
    end

    test "a live set with no candidates still completes either fill without changing its entries" do
      set = filled_set([])
      Sets.subscribe_set(set.id)

      assert {:ok, %{id: id}} = Sets.auto_fill(set, count: 1)
      assert id == set.id
      assert_receive {:set_changed, ^id}, 500
      refute_receive {:set_changed, ^id}, 100

      assert {:ok, %{id: ^id}} = Sets.fill_section(set, "pico", 1)
      assert_receive {:set_changed, ^id}, 500
      refute_receive {:set_changed, ^id}, 100
      assert Sets.entries(set) == []
    end

    test "send to bottom uses the actual order even after library deletions leave holes" do
      [a, b, c, d, e] = for n <- 1..5, do: rankable_track(n)
      set = filled_set([a, b, c, d, e])
      {:ok, _} = Tracks.delete(b)
      {:ok, _} = Tracks.delete(c)

      assert :ok = Sets.move(set, a, :bottom)

      assert Enum.map(Sets.entries(set), &{&1.track.id, &1.position}) ==
               [{d.id, 1}, {e.id, 2}, {a.id, 3}]

      assert :ok = Sets.remove(set, a)
      assert :ok = Sets.move(set, a, :top)
      assert Enum.map(Sets.tracks(set), & &1.id) == [d.id, e.id]
    end

    test "connect/3 on a track outside the set returns an error instead of raising" do
      [a, b] = for n <- 1..2, do: rankable_track(n)
      set = filled_set([a])

      assert {:error, :not_a_member} = Sets.connect(set, b, %{"type" => "fade"})
      assert {:error, :not_a_member} = Sets.disconnect(set, b)
    end
  end
end
