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
end
