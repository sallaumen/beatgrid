defmodule Beatgrid.Sets.RemixerTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.Library.Track
  alias Beatgrid.Sets.{EnergyArc, Planner, Remixer}
  alias Beatgrid.Soundcharts.Song

  defp track(id, energy, gold \\ false),
    do: %Track{
      id: id,
      soundcharts_song_id: id,
      soundcharts_song: %Song{id: id, energy: energy},
      gold_manual: gold
    }

  test "the remix places each recording exactly once and gives each position its arc role" do
    tracks = for i <- 1..8, do: track(Integer.to_string(i), i / 10)

    placed = Planner.remix_selections(tracks, nil) |> Enum.to_list()

    assert Enum.map(placed, fn {_, _, _, position, _} -> position end) == Enum.to_list(1..8)

    assert Enum.sort(Enum.map(placed, fn {_, t, _, _, _} -> t.id end)) ==
             Enum.map(tracks, & &1.id)

    assert Enum.all?(placed, fn {_, _, role, _, _} -> is_binary(role) end)
  end

  test "with equal intensities the gold highlight is reserved for the pico and plays there" do
    tracks = [track("1", 0.6), track("2", 0.6, true), track("3", 0.6)]

    assert [%{prefer_gold: false}, %{role: "pico", prefer_gold: true}, %{prefer_gold: false}] =
             Remixer.targets(EnergyArc.plan(3), tracks)

    assert Enum.any?(Planner.remix_selections(tracks, nil), fn {_, t, role, _, _} ->
             t.id == "2" and role == "pico"
           end)
  end

  test "an empty set remixes to an empty order" do
    assert Enum.to_list(Planner.remix_selections([], nil)) == []
  end
end
