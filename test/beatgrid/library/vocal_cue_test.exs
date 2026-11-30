defmodule Beatgrid.Library.VocalCueTest do
  use ExUnit.Case, async: true
  alias Beatgrid.Library.VocalCue

  test "matches a sung phrase at an exit and entry, retaining the DJ's spelling" do
    outgoing = track([cue(98_000, "Vem, coração!"), cue(81_000, "Vem")])
    incoming = track([cue(17_000, "VEM CORAÇÃO"), cue(4_000, "vem")])

    assert VocalCue.match(outgoing, incoming) ==
             %{out_ms: 98_000, in_ms: 17_000, phrase: "Vem, coração!"}
  end

  test "a similar title, untyped label, auto marker or misplaced phrase cannot trigger a switch" do
    for invalid <- [
          cue(50_000, "saudade"),
          cue(101_000, "saudade"),
          %{cue(95_000, "saudade") | "source" => "auto"},
          %{cue(95_000, "saudade") | "type" => "cue"},
          cue(95_000, "!!!"),
          %{"type" => "vocal", "source" => "manual", "ms" => 95_000}
        ] do
      assert VocalCue.match(track([invalid]), track([cue(8_000, "saudade")])) == nil
    end

    assert VocalCue.match(track([cue(95_000, "saudade")]), track([cue(60_000, "saudade")])) == nil
    assert VocalCue.match(%{duration_ms: nil}, track([])) == nil
    assert VocalCue.match(track([cue(95_000, "lua")]), track([cue(8_000, "luar")])) == nil
  end

  test "matches timed embedded lyric lines after their LRC offset; unsynced text cannot fire" do
    outgoing = Map.put(track([]), :raw_tags, %{"LYRICS-por" => "[offset:+150]
[00:11.05][01:35.20]Lua do sertão"})
    incoming = Map.put(track([]), :raw_tags, %{"lyrics" => "[00:07.025]Lua do sertão"})
    expected = %{out_ms: 95_050, in_ms: 7_025, phrase: "Lua do sertão"}

    assert VocalCue.match_prepared(VocalCue.prepare(outgoing), VocalCue.prepare(incoming)) ==
             expected

    for text <- [
          "Lua do sertão",
          "[00:07.025][Instrumental]",
          "[00:07.025]<00:07.030>Lua do sertão"
        ] do
      assert VocalCue.match(outgoing, %{incoming | raw_tags: %{"lyrics" => text}}) == nil
    end
  end

  defp track(cues), do: %{duration_ms: 100_000, cue_points: cues}

  defp cue(ms, label),
    do: %{"type" => "vocal", "source" => "manual", "ms" => ms, "label" => label}
end
