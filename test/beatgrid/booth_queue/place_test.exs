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
    %Place{} |> Place.choose(queue(tracks, names)) |> start(tracks, name, nil, names)
  end

  defp start(place, tracks, name, link, names),
    do:
      Place.start(
        place,
        tracks[name].id,
        link || {:from, nil},
        queue(tracks, names),
        tracks[name]
      )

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
      place = start(place, t, :c, {:from, t.b.id}, ~w(a b d)a)
      assert next(place, t, :c, ~w(a b d)a) == :d
    end

    test "taking the floor back from its successor, too", %{tracks: t, place: place} do
      place = place |> start(t, :d, {:from, t.c.id}, ~w(a b d)a)
      place = start(place, t, :c, {:back_from, t.d.id}, ~w(a b d)a)
      assert next(place, t, :c, ~w(a b d)a) == :d
    end

    test "loaded by hand from anywhere else, it stays outside the set", %{tracks: t, place: place} do
      place = start(place, t, :c, {:from, t.a.id}, ~w(a b d)a)
      assert next(place, t, :c, ~w(a b d)a) == nil
    end
  end

  test "a new process learns the lost place from the record the browser holds armed", %{tracks: t} do
    place = Place.choose(%Place{}, queue(t, ~w(a b d)a))
    assert {:ok, place} = Place.recall(place, t.c.id, t.d.id)
    place = start(place, t, :c, {:back_from, t.d.id}, ~w(a b d)a)
    assert next(place, t, :c, ~w(a b d)a) == :d

    assert Place.recall(place, t.a.id, t.d.id) == :unknown
    assert Place.recall(place, t.c.id, t.e.id) == :unknown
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
  end

  test "silence keeps the place of a record that may resume; an emptied deck does not", %{
    tracks: t
  } do
    place = t |> playing(:c, ~w(a b c d)a) |> Place.edited(queue(t, ~w(a b d)a))
    resumed = %{Place.silent(place) | on_air: t.c.id}
    assert next(resumed, t, :c, ~w(a b d)a) == :d

    vacated = %{Place.vacate(place) | on_air: t.c.id}
    assert next(vacated, t, :c, ~w(a b d)a) == nil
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
      hint = name && %{track: tracks[name], transition: transition}
      Place.arm(place, hint, "set", place.armed)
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
      # A stopped or restarted booth holds nothing either.
      assert {:arm, _} = place |> Place.silent() |> arm(t, :b)
      assert {:arm, _} = place |> Place.vacate() |> arm(t, :b)
      assert {:arm, _} = place |> Place.open(queue(t, ~w(a b c)a)) |> arm(t, :b)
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

    test "after a reconnect the DJ's record comes from the browser", %{tracks: t} do
      place = playing(t, :a, ~w(a b c)a)
      hint = %{track: t.b, transition: nil}

      chosen = %{
        planned_track_id: t.b.id,
        source_track_id: t.a.id,
        set_id: "set",
        delivery_id: t.e.id,
        track: t.e
      }

      assert {:arm, back} = Place.arm(place, hint, "set", chosen)
      assert armed(back) == :e
      assert {:arm, back} = Place.arm(place, hint, "set", %{chosen | source_track_id: t.c.id})
      assert armed(back) == :b
      assert {:arm, back} = Place.arm(place, hint, "set", nil)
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

  describe "reserve/4" do
    defp reserve(place, tracks, names, count) do
      for hint <- Place.reserve(place, queue(tracks, names), tracks.a, count),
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
