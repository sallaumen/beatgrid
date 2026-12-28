defmodule Beatgrid.BoothQueue.PlaceTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.BoothQueue.Place

  # Queue a b c d e, by name; `queue/2` gives its entries in any order.
  setup do
    tracks =
      Map.new(
        ~w(a b c d e)a,
        &{&1, insert(:track, tag_title: "#{&1}", duration_ms: 200_000, soundcharts_song: nil)}
      )

    %{tracks: tracks}
  end

  defp queue(tracks, names) do
    for {name, position} <- Enum.with_index(names, 1),
        do: %{track: tracks[name], position: position, role: nil, transition: nil}
  end

  defp playing(tracks, name, names) do
    %Place{} |> Place.choose(queue(tracks, names)) |> start(tracks, name)
  end

  defp start(place, tracks, name, link \\ :starts), do: Place.start(place, tracks[name].id, link)

  defp next(place, tracks, name, names),
    do: place |> Place.next(queue(tracks, names), tracks[name]) |> name()

  defp name(nil), do: nil
  defp name(hint), do: String.to_atom(hint.track.tag_title)

  test "follows the queue as it is now, and starts over only when it loops", %{tracks: t} do
    place = playing(t, :b, ~w(a b c)a)
    assert next(place, t, :b, ~w(a b c)a) == :c
    assert next(place, t, :b, ~w(a b d c)a) == :d

    last = playing(t, :c, ~w(a b c)a)
    assert next(last, t, :c, ~w(a b c)a) == :a
    assert next(%{last | loop: false}, t, :c, ~w(a b c)a) == nil
  end

  test "a record that loses its seat while it plays goes on after its nearest survivor", %{
    tracks: t
  } do
    place = t |> playing(:c, ~w(a b c d)a) |> Place.edited(queue(t, ~w(a b d)a))
    assert next(place, t, :c, ~w(a b d)a) == :d

    place = Place.edited(place, queue(t, ~w(a d)a))
    assert next(place, t, :c, ~w(a d)a) == :d
  end

  test "the recording that took the seat of the one on air is not played after it", %{tracks: t} do
    for {on_air, before, rest, following} <- [
          {:b, ~w(a b c)a, ~w(a d c)a, :c},
          {:a, ~w(a b c)a, ~w(d b c)a, :b}
        ] do
      place = t |> playing(on_air, before) |> Place.edited(queue(t, rest))
      assert next(place, t, on_air, rest) == following

      # The next record came in, and the DJ gave the floor back.
      place = place |> start(t, following) |> start(t, on_air, :resumes)
      assert next(place, t, on_air, rest) == following
    end
  end

  test "two seats that change recording at once have both played", %{tracks: t} do
    place = t |> playing(:b, ~w(a b c)a) |> Place.edited(queue(t, ~w(d e c)a))
    assert next(place, t, :b, ~w(d e c)a) == :c
  end

  test "a queue written again plays from its start, even at the same length", %{tracks: t} do
    place = t |> playing(:a, ~w(a b)a) |> Place.edited(queue(t, ~w(c d)a))
    assert next(place, t, :a, ~w(c d)a) == :c
  end

  test "a record out of the library keeps its seat and is passed over", %{tracks: t} do
    quarantined = %{t | c: %{t.c | status: :quarantined}}
    names = ~w(a b c d)a
    assert next(playing(t, :b, names), quarantined, :b, names) == :d
    assert next(playing(t, :c, names), quarantined, :c, names) == :d

    failed = Place.instead_of(playing(t, :a, names), t.b.id, queue(quarantined, names), t.a)
    assert name(failed) == :d

    assert ["b", "d", "a"] ==
             playing(t, :a, names)
             |> Place.ahead(queue(quarantined, names), t.a, 3)
             |> Enum.map(& &1.track.tag_title)
  end

  test "a predecessor asked for next plays next, even after the record on air lost its seat", %{
    tracks: t
  } do
    place = t |> playing(:c, ~w(a b c d)a) |> Place.edited(queue(t, ~w(a b d)a))
    place = Place.edited(place, queue(t, ~w(a b d)a), t.b.id)
    assert next(place, t, :c, ~w(a b d)a) == :b
  end

  describe "a record without a seat reaches the floor" do
    setup %{tracks: t} do
      %{place: t |> playing(:b, ~w(a b c d)a) |> Place.edited(queue(t, ~w(a b d)a))}
    end

    test "after its predecessor, the set goes on from its old place", %{tracks: t, place: place} do
      place = start(place, t, :c)
      assert next(place, t, :c, ~w(a b d)a) == :d
    end

    test "taking the floor back from its successor, too", %{tracks: t, place: place} do
      place = place |> start(t, :c) |> start(t, :d) |> start(t, :c, :resumes)
      assert next(place, t, :c, ~w(a b d)a) == :d
    end

    test "loaded by hand from anywhere else, it takes no turn", %{tracks: t, place: place} do
      place = place |> start(t, :a) |> start(t, :c)
      assert next(place, t, :c, ~w(a b d)a) == :b
    end
  end

  describe "a record from outside the queue" do
    setup %{tracks: t}, do: %{place: playing(t, :b, ~w(a b c)a)}

    test "takes no turn, nor does another after it", %{tracks: t, place: place} do
      place = start(place, t, :d)
      assert next(place, t, :d, ~w(a b c)a) == :c
      assert next(start(place, t, :e), t, :e, ~w(a b c)a) == :c
    end

    test "goes on from the same place when the next one gives the floor back", %{
      tracks: t,
      place: place
    } do
      place = start(place, t, :d)

      for cancelled <- ~w(c a e)a do
        back = place |> start(t, cancelled) |> start(t, :d, :resumes)
        assert next(back, t, :d, ~w(a b c)a) == :c
      end
    end

    test "leads to the start of a queue nobody played, and past its end only on repeat", %{
      tracks: t
    } do
      names = ~w(a b)a
      unplayed = %Place{} |> Place.choose(queue(t, names)) |> start(t, :d)
      assert next(unplayed, t, :d, names) == :a

      over = t |> playing(:b, names) |> start(t, :d)
      assert next(over, t, :d, names) == :a
      assert next(%{over | loop: false}, t, :d, names) == nil
    end

    test "after a silence, goes on from the last record played", %{tracks: t, place: place} do
      place = place |> Place.silent() |> start(t, :d)
      assert next(place, t, :d, ~w(a b c)a) == :c
    end

    test "follows the queue edited meanwhile", %{tracks: t, place: place} do
      place = start(place, t, :d)

      for {names, expected} <- [
            # The last one played leaves, moves back, or moves ahead to play again.
            {~w(a c)a, :c},
            {~w(b a c)a, :a},
            {~w(a c b)a, :c},
            # Its seat goes to another recording of the same song.
            {~w(a e c)a, :c},
            {~w(a e b c)a, :c},
            {~w(c a b)a, :c},
            {~w(a b e c)a, :e},
            {~w(e a b c)a, :c}
          ] do
        assert {names, place |> Place.edited(queue(t, names)) |> next(t, :d, names)} ==
                 {names, expected}
      end

      # The last one played, asked for again.
      again = Place.edited(place, queue(t, ~w(a b c)a), t.b.id)
      assert next(again, t, :d, ~w(a b c)a) == :b

      # Dragged away or taken out, and put back where it was, it has still played.
      for away <- [~w(a c b)a, ~w(a c)a] do
        back = place |> Place.edited(queue(t, away)) |> Place.edited(queue(t, ~w(a b c)a))
        assert next(back, t, :d, ~w(a b c)a) == :c
      end

      # Played ones dragged to the end stretch the night, whatever is left to come.
      for {drags, names, expected} <- [
            {[~w(a c b)a], ~w(c b a)a, :c},
            {[], ~w(a c b)a, :c}
          ] do
        long = Enum.reduce(drags ++ [names], place, &Place.edited(&2, queue(t, &1)))
        assert next(%{long | loop: false}, t, :d, names) == expected
      end

      over = %{(playing(t, :c, ~w(a b c)a) |> start(t, :d)) | loop: false}
      assert over |> Place.edited(queue(t, ~w(a c b)a)) |> next(t, :d, ~w(a c b)a) == :b

      # One still to come that lands before the last played is skipped, as after any record.
      five = playing(t, :b, ~w(a b c e)a) |> start(t, :d)
      assert five |> Place.edited(queue(t, ~w(a e b c)a)) |> next(t, :d, ~w(a e b c)a) == :c

      # Taken out and added at the end, it plays there.
      names = ~w(a c e b)a
      again = place |> Place.edited(queue(t, ~w(a c e)a)) |> Place.edited(queue(t, names))
      assert next(again, t, :d, names) == :c
    end

    test "is not one that lost its seat while it played", %{tracks: t, place: place} do
      refute Place.outside?(place)
      refute Place.outside?(Place.edited(place, queue(t, ~w(a c)a)))
      assert Place.outside?(start(place, t, :d))
      # Loaded again after it left the queue, it comes from outside.
      assert place
             |> Place.edited(queue(t, ~w(a c)a))
             |> start(t, :d)
             |> start(t, :b)
             |> Place.outside?()
    end

    test "that breaks on air gives way to the queue", %{tracks: t, place: place} do
      place = place |> start(t, :d) |> Place.failed(t.d.id)
      assert place |> Place.instead_of(t.d.id, queue(t, ~w(a b c)a), t.d) |> name() == :c
    end

    test "is placed by what the browser played when the process is new", %{tracks: t} do
      new = Place.choose(%Place{}, queue(t, ~w(a b c)a))
      place = new |> Place.stand_after([t.a.id, t.d.id, t.b.id]) |> start(t, :d, :resumes)
      assert next(place, t, :d, ~w(a b c)a) == :c
      assert next(start(new, t, :d, :resumes), t, :d, ~w(a b c)a) == :a
      assert Place.stand_after(place, [t.a.id]) == place
    end
  end

  test "a new process learns the lost place from the record the browser holds armed", %{tracks: t} do
    place = Place.choose(%Place{}, queue(t, ~w(a b d)a))
    assert Place.recall(place, t.a.id, t.d.id) == place
    assert Place.recall(place, t.c.id, t.e.id) == place

    place = place |> Place.recall(t.c.id, t.d.id) |> start(t, :c, :resumes)
    assert next(place, t, :c, ~w(a b d)a) == :d
  end

  test "a broken record is skipped until a passage goes through", %{tracks: t} do
    names = ~w(a b c)a
    place = t |> playing(:a, names) |> Place.failed(t.b.id)

    instead = fn place, key ->
      place |> Place.instead_of(t[key].id, queue(t, names), t.a) |> name()
    end

    assert instead.(place, :b) == :c
    # With both others broken, the loop must not arm the record on air over itself.
    assert place |> Place.failed(t.c.id) |> instead.(:c) == nil
    assert place |> Place.failed(t.c.id) |> Place.passed() |> instead.(:c) == nil
    assert place |> Place.passed() |> instead.(:a) == :b
    assert place |> Place.open(queue(t, names)) |> instead.(:a) == :b
  end

  test "silence keeps the place of a record that may resume", %{tracks: t} do
    place = t |> playing(:c, ~w(a b c d)a) |> Place.edited(queue(t, ~w(a b d)a))
    resumed = %{Place.silent(place) | on_air: t.c.id}
    assert next(resumed, t, :c, ~w(a b d)a) == :d
  end

  test "another queue forgets every place of the last one", %{tracks: t} do
    place = t |> playing(:c, ~w(a b c d)a) |> Place.edited(queue(t, ~w(a b d)a))
    place = Place.choose(place, queue(t, ~w(d e)a))
    assert next(place, t, :c, ~w(d e)a) == nil
    assert Place.predecessors(place) == nil

    opened = Place.choose(place, queue(t, ~w(d e)a), [])
    assert next(opened, t, :c, ~w(d e)a) == :d
  end

  describe "the armed record" do
    # What the browser hears about `name` as the next record after the one on air.
    defp arm(place, tracks, name, transition \\ %{"type" => "echo", "from_ms" => 180_000}) do
      arm_in(~w(a b c)a, place, tracks, name, transition)
    end

    defp arm_in(names, place, tracks, name, transition \\ nil) do
      hint = name && %{track: tracks[name], transition: transition}
      Place.arm(place, hint, queue(tracks, names), "set", place.armed)
    end

    defp armed(place), do: name(place.armed)

    setup %{tracks: t} do
      {:arm, place} = t |> playing(:a, ~w(a b c)a) |> arm(t, :b)
      %{place: Place.held_on(place, "b")}
    end

    test "is said once, and again only when it leaves another way", %{tracks: t, place: place} do
      assert {:keep, ^place} = arm(place, t, :b)
      assert {:arm, moved} = arm(place, t, :b, %{"type" => "cut", "from_ms" => 180_000})
      assert moved.armed.deck == nil
      assert {:arm, _} = arm(%{place | on_air: t.c.id}, t, :b)
      assert {:arm, other} = arm(place, t, :c)
      assert armed(other) == :c
    end

    test "is cleared once", %{tracks: t, place: place} do
      assert {:clear, cleared} = arm(place, t, nil)
      assert {:keep, %{armed: nil}} = arm(cleared, t, nil)
    end

    test "a passage spends it: the same record must be said again", %{tracks: t, place: place} do
      assert {:arm, _} = place |> Place.spent() |> arm(t, :b)
    end

    test "a stopped or restarted booth holds nothing", %{tracks: t, place: place} do
      assert Place.silent(place).armed == nil
      assert Place.open(place, queue(t, ~w(a b c)a)).armed == nil
    end

    test "a record the DJ loads over it stays while the passage is the same", %{
      tracks: t,
      place: place
    } do
      place = Place.substitute(place, t.e, "b")
      assert armed(place) == :e
      assert %{"from_ms" => 180_000, "to_ms" => nil} = place.armed.transition

      # A cue edit moves the exit; the DJ's record stays and is told the new one.
      assert {:arm, moved} = arm(place, t, :b, %{"type" => "echo", "from_ms" => 170_000})
      assert armed(moved) == :e
      assert moved.armed.transition["from_ms"] == 170_000
      assert {:keep, _} = arm(moved, t, :b, %{"type" => "echo", "from_ms" => 170_000})

      # Another planned record, or another record on air, is another passage.
      assert {:arm, next} = arm(place, t, :c)
      assert armed(next) == :c
      assert {:arm, next} = arm(%{place | on_air: t.d.id}, t, :b)
      assert armed(next) == :b
    end

    test "the DJ's record stays when the one it stands in for leaves the queue", %{
      tracks: t,
      place: place
    } do
      place = Place.substitute(place, t.e, "b")
      assert {:arm, next} = arm_in(~w(a c)a, place, t, :c)
      assert {armed(next), next.armed.planned_track_id} == {:e, t.c.id}

      # Out of the library counts as gone, even with its seat still there.
      quarantined = %{t | b: %{t.b | status: :quarantined}}
      assert {:arm, next} = arm_in(~w(a b c)a, place, quarantined, :c)
      assert armed(next) == :e
    end

    test "after a reconnect the DJ's record comes from the browser", %{tracks: t} do
      place = playing(t, :a, ~w(a b c)a)
      hint = %{track: t.b, transition: nil}
      queue = queue(t, ~w(a b c)a)

      chosen = %{
        planned_track_id: t.b.id,
        source_track_id: t.a.id,
        set_id: "set",
        delivery_id: t.e.id,
        track: t.e
      }

      assert {:arm, back} = Place.arm(place, hint, queue, "set", chosen)
      assert armed(back) == :e

      assert {:arm, back} =
               Place.arm(place, hint, queue, "set", %{chosen | source_track_id: t.c.id})

      assert armed(back) == :b
      assert {:arm, back} = Place.arm(place, hint, queue, "set", nil)
      assert armed(back) == :b
    end
  end

  describe "ahead/4" do
    defp ahead(place, tracks, name, names, count) do
      for hint <- Place.ahead(place, queue(tracks, names), tracks[name], count) do
        {from, _} = Enum.find(tracks, fn {_, track} -> track.id == hint.source_track_id end)
        {from, name(hint)}
      end
    end

    test "names each passage up to the end of a set, or around it on repeat", %{tracks: tracks} do
      names = ~w(a b c)a
      place = playing(tracks, :b, names)
      assert ahead(place, tracks, :b, names, 4) == [b: :c, c: :a, a: :b, b: :c]
      assert ahead(%{place | loop: false}, tracks, :b, names, 4) == [b: :c]
    end

    test "goes on from where a record without a seat stood", %{tracks: tracks} do
      place = playing(tracks, :b, ~w(a b c d)a)
      left = ~w(a c d)a
      place = Place.edited(place, queue(tracks, left))
      assert ahead(place, tracks, :b, left, 2) == [b: :c, c: :d]
    end
  end

  describe "reserve/3" do
    defp reserve(place, tracks, names, count) do
      for hint <- Place.reserve(place, queue(tracks, names), count),
          do: {name(hint), hint.source_track_id, hint.set_id}
    end

    setup %{tracks: t} do
      {:arm, place} = t |> playing(:a, ~w(a b c d)a) |> arm(t, :b)
      %{place: place}
    end

    test "the armed record, then what the queue plays after it", %{tracks: t, place: place} do
      expected = [{:b, t.a.id, "set"}, {:c, t.b.id, "set"}, {:d, t.c.id, "set"}]
      assert reserve(place, t, ~w(a b c d)a, 3) == expected
      assert reserve(Place.spent(place), t, ~w(a b c d)a, 3) == []
    end

    test "a record from outside the queue takes no turn", %{tracks: t, place: place} do
      place = Place.substitute(place, t.e, "b")
      expected = [{:e, t.a.id, "set"}, {:b, t.e.id, "set"}, {:c, t.b.id, "set"}]
      assert reserve(place, t, ~w(a b c d)a, 3) == expected
    end
  end
end
