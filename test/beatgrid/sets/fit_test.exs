defmodule Beatgrid.Sets.FitTest do
  use ExUnit.Case, async: true

  import Beatgrid.Factory

  alias Beatgrid.Sets.Fit

  # Breathers far away, so every passage counts.
  @never 99

  defp song(title, bpm, key),
    do:
      build(:track,
        id: title,
        tag_title: title,
        bpm_manual: bpm,
        camelot_manual: key,
        soundcharts_song: nil
      )

  test "the tempo warning begins above eight percent" do
    refute Fit.tempo_jump?(100.0, 108.0)
    assert Fit.tempo_jump?(100.0, 108.1)
    assert Fit.tempo_jump?(100.0, 91.9)
    refute Fit.tempo_jump?(nil, 104.0)
  end

  test "goes between the two records it ties together" do
    tracks = [
      song("a", 90.0, "8A"),
      song("b", 92.0, "8A"),
      song("d", 118.0, "9A"),
      song("e", 120.0, "9A"),
      song("new", 104.0, "8A")
    ]

    assert %{position: 3, previous: %{id: "b"}, next: %{id: "d"}} =
             Fit.better_place(tracks, "new", @never)
  end

  test "stays quiet when the record is already well placed" do
    tracks = [song("a", 100.0, "8A"), song("b", 130.0, "3B"), song("new", 130.0, "3B")]
    assert Fit.better_place(tracks, "new", @never) == nil
  end

  test "a respiro forgives the jump it separates" do
    # The third record and the fourth never meet when a pause sits between them.
    slow = for title <- ~w(a b c d e), do: song(title, 90.0, "8A")
    tracks = List.insert_at(slow, 2, song("new", 130.0, "3B"))

    assert Fit.better_place(tracks, "new", 3) == nil
    assert %{position: 6, next: nil} = Fit.better_place(tracks, "new", @never)
  end

  test "never offers to open the night, nor moves who opens it" do
    tracks = [song("a", 130.0, "3B"), song("b", 132.0, "3B"), song("new", 90.0, "8A")]
    refute match?(%{position: 1}, Fit.better_place(tracks, "new", @never))
    assert Fit.better_place(tracks, "a", @never) == nil
  end

  test "a record without readings, alone or absent has no better place" do
    assert Fit.better_place([song("new", nil, nil)], "new", @never) == nil
    assert Fit.better_place([song("a", 90.0, "8A")], "gone", @never) == nil
    tracks = [song("a", 90.0, "8A"), song("b", 92.0, "8A"), song("new", nil, nil)]
    assert Fit.better_place(tracks, "new", @never) == nil
  end

  describe "places/3" do
    test "keeps the opening and current seat out, and distinguishes key clashes from tempo jumps" do
      tracks = [
        song("a", 90.0, "8A"),
        song("b", 100.0, "8A"),
        song("c", 108.0, "9A"),
        song("d", 104.0, "2B"),
        song("new", 104.0, "8A")
      ]

      assert [
               %{position: 2, fit: nil, enters: %{jump: true}},
               %{position: 3, fit: :good, best: true},
               %{position: 4, fit: :near, eases: nil}
             ] = Fit.places(tracks, ["new"], @never)
    end

    test "a block enters and leaves in set order, with the exit shifted by its length" do
      tracks = [
        song("a", 100.0, "8A"),
        song("b", 80.0, "1A"),
        song("c", 99.0, "8A"),
        song("d", 130.0, "3B")
      ]

      assert [
               %{
                 position: 2,
                 fit: :good,
                 enters: %{into: %{bpm: 99.0}, breather: false},
                 leaves: %{from: %{bpm: 130.0}, breather: true, jump: false}
               }
             ] = Fit.places(tracks, ["d", "c"], 3)
    end

    test "an eased tempo jump gets a signed delta even when the entrance still jumps" do
      tracks =
        for {id, bpm} <- [a: 100, b: 120, c: 96, d: 110], do: song(to_string(id), bpm * 1.0, "8A")

      assert [_, %{position: 3, fit: :near, eases: -24.0, enters: %{jump: true}}] =
               Fit.places(tracks, ["d"], 3)
    end

    test "unknown readings leave the lamps dark even when cadence forgives one side" do
      for {bpm, key} <- [{nil, "8A"}, {100.0, nil}] do
        tracks = [song("a", 100.0, "8A"), song("b", bpm, key), song("c", 100.0, "8A")]
        assert [%{position: 3, leaves: nil, fit: nil, best: false}] = Fit.places(tracks, ["b"], 2)
      end
    end

    test "an unknown tail leaves the whole block unscored even at the end of the set" do
      tracks = [
        song("a", 100.0, "8A"),
        song("b", 100.0, "8A"),
        song("c", nil, "8A"),
        song("d", 100.0, "8A")
      ]

      assert [%{position: 3, leaves: nil, fit: nil, best: false}] =
               Fit.places(tracks, ["b", "c"], @never)
    end

    test "stale and empty selections have no destinations" do
      tracks = [song("a", 100.0, "8A"), song("b", 100.0, "8A"), song("c", 100.0, "8A")]

      for ids <- [[], ["b", "gone"], ["a", "b", "c"]] do
        assert Fit.places(tracks, ids, 3) == []
      end
    end

    test "the suggested seat is the lowest cost and agrees with Find across varied orders" do
      :rand.seed(:exsss, {30, 11, 22})

      for _ <- 1..50 do
        tracks =
          for i <- 1..12,
              do: song(to_string(i), 85.0 + :rand.uniform(50), Enum.random(~w(1A 8A 8B 9A)))

        every = Enum.random(2..6)
        id = Enum.random(tracks).id
        choices = Fit.places(tracks, [id], every)

        case Fit.better_place(tracks, id, every) do
          nil ->
            refute Enum.any?(choices, & &1.best)

          %{position: position} ->
            assert [%{position: ^position}] = Enum.filter(choices, & &1.best)
            assert Enum.min_by(choices, & &1.cost).position == position
        end
      end
    end
  end
end
