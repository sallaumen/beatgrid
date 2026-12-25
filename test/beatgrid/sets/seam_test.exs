defmodule Beatgrid.Sets.SeamTest do
  use ExUnit.Case, async: true

  import Beatgrid.Factory

  alias Beatgrid.Library.EndingVoice
  alias Beatgrid.Sets
  alias Beatgrid.Sets.Seam

  defp marker(type, ms), do: %{"type" => type, "source" => "manual", "ms" => ms, "label" => "x"}

  defp song(id, bpm, cues) do
    build(:track,
      id: id,
      duration_ms: 180_000,
      bpm_manual: bpm,
      cue_points: cues,
      soundcharts_song: nil
    )
  end

  setup do
    from = song("a", 120.0, [marker("outro", 160_000)])
    into = song("b", 100.0, [marker("intro", 12_000)])

    lines = %{
      "a" => [%{"ms" => 150_000, "voice_end_ms" => 155_000, "end_ms" => 156_000}],
      "b" => [%{"ms" => 19_200}]
    }

    %{from: from, into: into, lines: lines}
  end

  test "the gap uses ten outgoing beats and twelve incoming beats on separate clocks",
       %{from: from, into: into, lines: lines} do
    assert %{
             "a" => %{out_beats: 10.0, in_beats: nil, gap_beats: nil, to_ms: nil},
             "b" => %{
               source: :marker,
               from_ms: 160_000,
               to_ms: 12_000,
               out_beat_ms: 500.0,
               in_beat_ms: 600.0,
               voice_end_ms: 155_000,
               voice_start_ms: 19_200,
               out_beats: 10.0,
               in_beats: 12.0,
               gap_beats: 22,
               gap_ms: 12_200,
               estimated?: false,
               cuts?: false
             }
           } = Seam.page(from, [from, into], lines)
  end

  test "an exit that cuts a phrase and a voice already singing at the entry leave no gap",
       %{from: from, into: into} do
    lines = %{
      "a" => [%{"ms" => 152_000, "voice_end_ms" => 165_000}],
      "b" => [%{"ms" => 10_000, "voice_end_ms" => 14_000}, %{"ms" => 19_200}]
    }

    assert %{"b" => %{cuts?: true, gap_beats: 0, gap_ms: 0}} = Seam.page(from, [into], lines)
  end

  test "a phrase over before the entry is not counted as singing at the cut",
       %{from: from, into: into, lines: lines} do
    lines = Map.update!(lines, "b", &[%{"ms" => 800, "voice_end_ms" => 9_000} | &1])
    assert %{"b" => %{gap_beats: 22}} = Seam.page(from, [into], lines)
  end

  test "a transcript end is approximate and carries none of the booth safety margin",
       %{from: from, into: into, lines: lines} do
    lines = Map.put(lines, "a", [%{"ms" => 150_000, "end_ms" => 155_000}])
    assert EndingVoice.protected?(from, lines["a"], 160_000)

    assert %{"b" => %{estimated?: true, gap_beats: 22, cuts?: false}} =
             Seam.page(from, [into], lines)
  end

  test "an unknown start, stop or tempo is not a measured zero", %{
    from: from,
    into: into,
    lines: lines
  } do
    for unknown <- [%{}, Map.drop(lines, ["b"]), Map.put(lines, "a", [%{"ms" => 150_000}])] do
      assert %{"b" => %{gap_beats: nil, gap_ms: nil}} = Seam.page(from, [into], unknown)
    end

    assert %{"b" => %{gap_beats: nil, gap_ms: 12_200}} =
             Seam.page(from, [%{into | bpm_manual: nil}], lines)
  end

  test "timed tags and reviewed cues can mark an onset, never invent an ending",
       %{from: from, into: into, lines: lines} do
    into = %{into | raw_tags: %{"lyrics" => "[00:18.00]Test"}}
    assert %{"b" => %{gap_beats: 20}} = Seam.page(from, [into], lines)

    into = %{into | cue_points: [marker("vocal", 15_000) | into.cue_points]}
    assert %{"b" => %{gap_beats: 15}} = Seam.page(from, [into], lines)

    from = %{from | cue_points: [marker("vocal", 158_000) | from.cue_points]}
    assert %{"b" => %{voice_end_ms: nil, gap_beats: nil}} = Seam.page(from, [into], lines)
  end

  test "an early exit falls back to the full record and a sacred ending follows the set",
       %{from: from, into: into, lines: lines} do
    early = %{from | cue_points: [marker("outro", 20_000)]}

    assert %{"b" => %{source: :record_end, from_ms: 180_000, gap_beats: 62}} =
             Seam.page(early, [into], lines)

    sacred = %{from | sacred_ending: true}
    %{from_ms: exit, to_ms: entry} = Sets.pair_timing(sacred, %{track: into, transition: nil})

    assert %{"b" => %{source: :protected, from_ms: ^exit, to_ms: ^entry}} =
             Seam.page(sacred, [into], lines)
  end

  test "unmeasured length has no seam", %{from: from, into: into, lines: lines} do
    assert %{"a" => %{}, "b" => nil} = Seam.page(from, [%{into | duration_ms: nil}], lines)
    assert %{"a" => nil, "b" => nil} = Seam.page(%{from | duration_ms: nil}, [into], lines)
  end
end
