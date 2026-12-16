defmodule Beatgrid.Sets.PassageEntryTest do
  use Beatgrid.DataCase, async: true

  import Beatgrid.Factory

  alias Beatgrid.Sets
  alias Beatgrid.Sets.TransitionTiming

  defp marker(type, ms, source \\ "auto"), do: %{"type" => type, "ms" => ms, "source" => source}

  # An automatic exit near the end may only interrupt a record whose level was measured falling.
  defp measured_outro(ms), do: Map.put(marker("outro", ms), "drop_db", 8.0)

  defp section(ms, repeat_ms) do
    Map.merge(marker("cue", ms), %{"role" => "repeated_section", "repeat_ms" => repeat_ms})
  end

  defp record(markers, attrs \\ []) do
    insert(
      :track,
      Keyword.merge([duration_ms: 180_000, bpm_detected: 120.0, cue_points: markers], attrs)
    )
  end

  defp connected(outgoing, incoming) do
    {:ok, set} = Sets.create_filled("Passagem", [outgoing, incoming])
    {set, Sets.entry_after(set.id, outgoing.id).transition}
  end

  test "a connected blend reserves a phrase before the first mapped section on the incoming record" do
    incoming = record([marker("intro", 0), section(16_000, 64_000)])
    {_set, full} = connected(record([measured_outro(172_000)]), incoming)
    {_set, short} = connected(record([measured_outro(176_000)]), incoming)

    assert {full["type"], full["from_ms"], full["to_ms"]} == {"crossfade", 172_000, 8_000}
    assert {short["from_ms"], short["to_ms"]} == {176_000, 12_000}
  end

  test "a DJ-confirmed chorus supplies the opening for a blend before a machine suggestion" do
    chorus = Map.put(marker("cue", 18_000, "manual"), "role", "chorus")
    incoming = record([marker("intro", 250), section(12_000, 44_000), chorus])
    {set, hint} = connected(record([measured_outro(172_000)]), incoming)

    assert hint["to_ms"] == 10_000
    assert List.last(Sets.entries(set)).track.cue_points == incoming.cue_points
  end

  test "a DJ's marked intro outranks the automatic onset and section, including beyond ten seconds" do
    outgoing = record([marker("outro", 172_000)])

    incoming =
      record([marker("intro", 0), section(16_000, 64_000), marker("intro", 23_200, "manual")])

    {_set, hint} = connected(outgoing, incoming)
    assert hint["to_ms"] == 23_200
  end

  test "a trio cut lands on current evidence and loses that entrance when the pair or cue changes" do
    outgoing = record([marker("outro", 172_000)])
    chorus = Map.put(marker("cue", 19_000, "manual"), "role", "chorus")
    repeated = %{section(16_000, 64_000) | "role" => "repeated_vocal"}
    incoming = record([marker("intro", 250), repeated, chorus])
    decision = %{"type" => "cut", "repeated_entry_from_track_id" => outgoing.id}
    timing = &TransitionTiming.resolve/3

    assert %{to_ms: 19_000, entry_source: :chorus} = timing.(outgoing, incoming, decision)

    assert %{from_ms: 180_000, to_ms: 19_000, entry_source: :chorus} =
             timing.(outgoing, incoming, Map.put(decision, "finish_at_end", true))

    later = %{incoming | cue_points: [repeated]}
    assert %{to_ms: 0} = timing.(outgoing, later, decision)
    assert %{to_ms: 250} = timing.(record([marker("outro", 165_000)]), incoming, decision)
    assert %{to_ms: 250} = timing.(%{outgoing | cue_points: []}, incoming, decision)
    assert %{to_ms: 0} = timing.(outgoing, %{incoming | cue_points: []}, decision)

    authored = %{incoming | cue_points: [marker("intro", 750, "manual"), repeated]}
    assert %{to_ms: 750} = timing.(outgoing, authored, decision)

    for override <- [%{"breather" => true}, %{"learned_from_ms" => 163_000}] do
      assert %{to_ms: 250} = timing.(outgoing, incoming, Map.merge(decision, override))
    end
  end

  test "a direct trio cut needs a confirmed chorus or two distinct sung lines repeated with the arrangement" do
    outro = Repo.preload(record([marker("outro", 172_000)]), :soundcharts_song)
    intro = marker("intro", 250)
    repeated = %{section(16_000, 64_000) | "role" => "repeated_vocal"}
    incoming = Repo.preload(record([intro, repeated], bpm_detected: 144.0), :soundcharts_song)
    choice = &Sets.suggest_transition(outro, &1, 4)
    decision = %{"type" => "cut", "repeated_entry_from_track_id" => outro.id}

    first_line = "[00:16][01:04]Fixture alpha"
    two_lines = first_line <> "\n[00:19][01:07]Fixture beta"
    reviewed = %{"type" => "vocal", "source" => "manual", "ms" => 67_000, "label" => "Other"}
    tags = fn lines -> %{"lyrics" => lines} end

    for {marks, lines} <- [
          {[intro, section(16_000, 64_000)], two_lines},
          {[intro, repeated], first_line},
          {[intro, repeated], first_line <> "\n[00:19][01:07]Fixture alpha"},
          {[intro, repeated], first_line <> "\n[00:19][01:10]Fixture beta"},
          {[intro, repeated], first_line <> "\n[00:25][01:13]Fixture beta"},
          {[intro, repeated, reviewed], two_lines}
        ] do
      track = %{incoming | cue_points: marks, raw_tags: tags.(lines)}
      refute choice.(track)["repeated_entry_from_track_id"]
      assert %{to_ms: 250} = TransitionTiming.resolve(outro, track, decision)
    end

    {:ok, track} = incoming |> Ecto.Changeset.change(raw_tags: tags.(two_lines)) |> Repo.update()
    {:ok, set} = Sets.create_filled("Fixture", [record([]), record([]), outro, track])
    {:ok, _} = Sets.set_breather(set, track, false)
    hint = Sets.entry_after(set.id, outro.id).transition

    assert {hint["type"], hint["to_ms"], hint["repeated_entry_from_track_id"]} ==
             {"cut", 16_000, outro.id}

    assert hint["reason"] =~ "duas linhas"
    refute hint["reason"] =~ "refrão"
  end

  test "a trio can wait for an unmarked ending and open on a confirmed chorus at a musical turn" do
    outro = record([])
    intro = marker("intro", 250)
    chorus = Map.put(marker("cue", 19_000, "manual"), "role", "chorus")
    into = record([intro, chorus], bpm_detected: 144.0)
    {:ok, set} = Sets.create_filled("Fixture", [record([]), record([]), outro, into])
    {:ok, _} = Sets.set_breather(set, into, false)
    hint = Sets.entry_after(set.id, outro.id).transition

    assert {hint["type"], hint["from_ms"], hint["to_ms"], hint["ending_gap_ms"]} ==
             {"cut", 180_000, 19_000, 500}

    assert hint["reason"] =~ "refrão marcado pelo DJ"

    for track <- [
          record([intro, chorus]),
          record([intro, section(19_000, 63_000)], bpm_detected: 144.0),
          record([marker("intro", 300, "manual"), chorus], bpm_detected: 144.0)
        ] do
      {:ok, set} = Sets.create_filled("Fixture", [record([]), record([]), outro, track])
      {:ok, _} = Sets.set_breather(set, track, false)
      hint = Sets.entry_after(set.id, outro.id).transition
      assert hint["from_ms"] == 180_000
      refute hint["repeated_entry_from_track_id"]
      refute hint["to_ms"] == 19_000
    end
  end

  test "a trio may finish its last record, including a sacred ending, unless the DJ chose an exit" do
    outgoing = record([marker("outro", 171_000)], sacred_ending: true)
    incoming = record([marker("intro", 250)])
    decision = %{"type" => "cut", "finish_at_end" => true}

    timing = fn a, attrs ->
      TransitionTiming.resolve(a, incoming, Map.merge(decision, attrs))
    end

    assert %{from_ms: 180_000, source: :record_end} = timing.(outgoing, %{})
    assert %{from_ms: 176_000, source: :breather} = timing.(outgoing, %{"breather" => true})

    assert %{from_ms: 163_000, source: :learned} =
             timing.(outgoing, %{"learned_from_ms" => 163_000})

    authored = %{outgoing | cue_points: [marker("outro", 162_000, "manual")]}
    assert %{from_ms: 162_000, source: :marker} = timing.(authored, %{})
  end

  test "a marked vocal substitution uses both source positions through the live hint and editor" do
    word = %{"type" => "vocal", "source" => "manual", "label" => "Vem, coração!"}

    outgoing =
      record([marker("outro", 76_000), Map.put(word, "ms", 98_000)], duration_ms: 100_000)

    incoming = record([marker("intro", 0), Map.put(word, "ms", 17_000)], duration_ms: 100_000)
    {set, hint} = connected(outgoing, incoming)
    assert {hint["type"], hint["from_ms"], hint["to_ms"]} == {"cut", 98_000, 17_000}
    assert hint["reason"] =~ "Vem, coração!"

    assert %{source: :vocal, from_ms: 98_000, to_ms: 17_000} =
             Sets.pair_timing(outgoing, List.last(Sets.entries(set)))

    assert :ignored = Sets.learn_fire_point(set.id, incoming.id, outgoing.id, 98_000)
  end

  test "an octave-ambiguous tempo estimate on a connected pair asks for a cut instead of a pitch stunt" do
    outgoing = record([measured_outro(172_000)], bpm_detected: 82.0)
    incoming = record([marker("intro", 0), section(16_000, 64_000)], bpm_detected: 163.0)
    {_set, hint} = connected(outgoing, incoming)
    assert {hint["type"], hint["to_ms"]} == {"cut", 0}
    assert hint["reason"] =~ "dobro"
  end

  test "section-based entry requires an early analysis cue, a known pulse and a measured exit" do
    intro = marker("intro", 250)
    outro = marker("outro", 172_000)

    for {out, into, bpm} <- [
          {[outro], [intro, marker("cue", 16_000)], 120.0},
          {[outro], [intro, marker("cue", 16_000, "manual")], 120.0},
          {[outro], [intro, section(16_000, 15_000)], 120.0},
          {[outro], [intro, section(16_000, 200_000)], 120.0},
          {[outro], [intro, section(90_000, 130_000)], 120.0},
          {[outro], [intro, section(16_000, 64_000)], nil},
          {[], [intro, section(16_000, 64_000)], 120.0}
        ] do
      {_set, hint} = connected(record(out), record(into, bpm_detected: bpm))
      assert hint["to_ms"] == 250
    end
  end

  test "breathers, learned exits and a hand-set effect take precedence over the marked vocal cut" do
    word = %{"type" => "vocal", "source" => "manual", "label" => "Saudade"}
    a = record([marker("outro", 162_000), Map.put(word, "ms", 168_000)])
    b = record([marker("intro", 750), Map.put(word, "ms", 12_000)])
    {set, original} = connected(a, b)
    assert original["to_ms"] == 12_000

    assert {:ok, _} = Sets.set_breather(set, b, true)
    assert %{"from_ms" => 176_000, "to_ms" => 750} = Sets.entry_after(set.id, a.id).transition
    assert {:ok, _} = Sets.set_breather(set, b, false)
    assert {:ok, 153_000} = Sets.learn_fire_point(set.id, b.id, a.id, 153_000)
    assert %{"from_ms" => 153_000, "to_ms" => 750} = Sets.entry_after(set.id, a.id).transition

    assert {:ok, _} = Sets.connect(set, b, %{"type" => "echo"})

    assert %{"type" => "echo", "from_ms" => 162_000, "to_ms" => 750} =
             Sets.entry_after(set.id, a.id).transition
  end

  test "an ending protected by the DJ or a vocal onset inside the deck's final clamp preserves the intro" do
    word = %{"type" => "vocal", "source" => "manual", "label" => "Cheguei"}
    b = record([marker("intro", 500), Map.put(word, "ms", 12_000)])

    for a <- [
          record([Map.put(word, "ms", 164_000)], sacred_ending: true),
          record([Map.put(word, "ms", 179_700)]),
          record([marker("outro", 158_000, "manual"), Map.put(word, "ms", 164_000)])
        ] do
      {_set, hint} = connected(a, b)
      assert hint["to_ms"] == 500
    end
  end
end
