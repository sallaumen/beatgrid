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

  test "the recording that took the seat of the one on air is not played after it", %{tracks: t} do
    for {on_air, before, rest, following} <- [
          {:b, ~w(a b c)a, ~w(a d c)a, :c},
          {:a, ~w(a b c)a, ~w(d b c)a, :b}
        ] do
      place = t |> playing(on_air, before) |> Place.edited(queue(t, rest))
      assert next(place, t, on_air, rest) == following

      # The next record came in, and the DJ gave the floor back.
      place = start(place, t, following, {:from, t[on_air].id}, rest)
      place = start(place, t, on_air, {:back_from, t[following].id}, rest)
      assert next(place, t, on_air, rest) == following
    end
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
end
