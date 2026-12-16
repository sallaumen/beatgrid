defmodule Beatgrid.SetsBreatherSettingsTest do
  # async: false — Settings overrides live in a global :persistent_term cache.
  use Beatgrid.DataCase, async: false

  import Beatgrid.Factory

  alias Beatgrid.Sets
  alias Beatgrid.Sets.Breather
  alias Beatgrid.Settings

  setup do
    Settings.invalidate()
    on_exit(fn -> Settings.invalidate() end)
  end

  defp breather_set(track_count) do
    tracks =
      for i <- 1..track_count do
        insert(:track,
          status: :present,
          tag_title: "T#{i}",
          duration_ms: 200_000,
          cue_points: [%{"ms" => 180_000, "type" => "outro", "source" => "auto"}]
        )
      end

    {:ok, set} = Sets.create_filled("Ajustável", tracks)
    {set, tracks}
  end

  test "the census counts the boundaries that breathe across saved sets at any cadence" do
    {set, _} = breather_set(9)
    breather_set(3)

    live =
      Enum.count(Sets.entries(set), &Sets.breather?/1) +
        Enum.count(2..3, &Breather.at_position?(&1, Sets.breather_every()))

    assert Sets.breather_census() == %{sets: 2, breathers: live}
    assert Sets.breather_census(2).breathers > Sets.breather_census(4).breathers
    assert Sets.breather_every() == 3
  end

  test "default pauses follow complete trios and a saved cadence takes precedence" do
    {set, tracks} = breather_set(8)
    {:ok, _} = Sets.connect_all(set)

    pauses = fn ->
      for {track, index} <- Enum.with_index(Enum.take(tracks, 7), 1),
          Sets.entry_after(set.id, track.id).transition["breather"],
          do: index
    end

    assert pauses.() == [3, 6]

    for index <- [2, 5] do
      outgoing = Enum.at(tracks, index)
      assert Sets.entry_after(set.id, outgoing.id).transition["gap_ms"] == 3000
    end

    {:ok, _} = Settings.put(:breather_every, 4)
    assert pauses.() == [4]
  end

  test "an appended track beyond the cadence gap gets no timed vocal handoff bonus" do
    {:ok, _} = Settings.put(:breather_every, 2)

    cue = fn ms, phrase ->
      %{"type" => "vocal", "source" => "manual", "ms" => ms, "label" => phrase}
    end

    lyrics = %{"lyrics" => "Na praça acende a luz"}
    opts = [duration_ms: 90_000, bpm_manual: 120.0]
    opener = insert(:track)
    seed = insert(:track, opts ++ [cue_points: [cue.(84_000, "Uma volta")], raw_tags: lyrics])
    {:ok, set} = Sets.create_filled("Dois limites", [opener, seed])

    insert(:track, opts ++ [cue_points: [cue.(3000, "Uma volta")], raw_tags: lyrics])
    favorite = insert(:track, opts ++ [rating: 10, cue_points: [cue.(85_000, "Minha rua")]])
    answer = insert(:track, opts ++ [cue_points: [cue.(4000, "Minha rua")]])
    insert(:track, opts ++ [rating: 5])

    {:ok, _} = Sets.plan(set, %{"mode" => "tracks", "track_count" => 2, "fill_mode" => "append"})

    assert [_, _, breather, blend] = Sets.entries(set)
    assert Sets.breather?(breather) and breather.track.id == favorite.id
    refute Sets.breather?(blend)
    assert blend.track.id == answer.id
  end

  test "the /ajustes gap flows into the hint the console fires with" do
    {set, [a | _rest]} = breather_set(5)
    {:ok, _} = Settings.put(:breather_every, 1)
    {:ok, _} = Sets.connect_all(set)

    {:ok, _} = Settings.put(:breather_gap_s, 7.5)

    assert Sets.entry_after(set.id, a.id).transition["gap_ms"] == 7_500
  end

  test "cadence follows audible order when a library deletion leaves a hole" do
    {set, [removed, a, b, c]} = breather_set(4)
    {:ok, _} = Settings.put(:breather_every, 2)
    Beatgrid.Repo.delete!(removed)

    refute Sets.entry_after(set.id, a.id).transition["breather"]
    assert Sets.entry_after(set.id, b.id).track.id == c.id
    assert Sets.entry_after(set.id, b.id).transition["breather"]
    refute Sets.breather?(%{position: 1, transition: %{"enabled" => true, "breather" => true}})
    refute Sets.breather?(%{position: 3, transition: %{"enabled" => false, "breather" => true}})
  end

  test "the /ajustes cadence decides the breathers BY POSITION at read time" do
    {set, _tracks} = breather_set(5)
    {:ok, _} = Sets.connect_all(set)

    {:ok, _} = Settings.put(:breather_every, 2)
    flags = set |> Sets.entries() |> Enum.drop(1) |> Enum.map(&Sets.breather?/1)
    assert flags == [false, true, false, true]

    # tightening the cadence in /ajustes re-decides EXISTING sets instantly
    {:ok, _} = Settings.put(:breather_every, 1)
    flags = set |> Sets.entries() |> Enum.drop(1) |> Enum.map(&Sets.breather?/1)
    assert flags == [true, true, true, true]
  end
end
