defmodule Beatgrid.Library.VocalCueTest do
  use ExUnit.Case, async: true
  alias Beatgrid.Library.{Track, VocalCue}
  alias Beatgrid.Sets.TrackConnection

  test "matches a sung phrase at an exit and entry, retaining the DJ's spelling" do
    outgoing = track([cue(98_000, "Vem, coração!"), cue(81_000, "Vem")])
    incoming = track([cue(17_000, "VEM CORAÇÃO"), cue(4_000, "vem")])

    assert VocalCue.match(outgoing, incoming) ==
             %{out_ms: 98_000, in_ms: 17_000, phrase: "Vem, coração!"}
  end

  test "a word marked by the DJ catches the start of a longer sung line on either deck" do
    word = cue(95_000, "Saudade!")
    lyric = "SAUDADE bate no terreiro"
    entry = Map.put(track([]), :raw_tags, %{"lyrics" => "[00:07.00]" <> lyric})
    exit = Map.put(track([]), :raw_tags, %{"lyrics" => "[01:35.00]" <> lyric})

    assert VocalCue.match(track([word]), entry) ==
             %{out_ms: 95_000, in_ms: 7_000, phrase: "Saudade!"}

    assert VocalCue.match(exit, track([%{word | "ms" => 7_000}])) ==
             %{out_ms: 95_000, in_ms: 7_000, phrase: "Saudade!"}
  end

  test "the DJ can mark the two-word call in two lines that continue in different directions" do
    # Simulated DJ review on the durations of Adeus Adeus and Jerimum de Gogó.
    exit = %{duration_ms: 160_276, cue_points: [cue(143_730, "Eu vou")]}
    entry = %{duration_ms: 129_347, cue_points: [cue(31_206, "Eu vou voltar")]}

    assert VocalCue.match(exit, entry) ==
             %{out_ms: 143_730, in_ms: 31_206, phrase: "Eu vou"}

    automatic_exit =
      Map.merge(exit, %{cue_points: [], raw_tags: %{"lyrics" => "[02:23.730]Eu vou embora"}})

    automatic_entry =
      Map.merge(entry, %{cue_points: [], raw_tags: %{"lyrics" => "[00:31.206]Eu vou voltar"}})

    assert VocalCue.match(automatic_exit, automatic_entry) == nil

    assert VocalCue.match(%{exit | cue_points: [cue(143_730, "Eu vou embora")]}, entry) == nil

    assert VocalCue.match(exit, %{entry | cue_points: [cue(31_206, "Eu volto pra dançar")]}) ==
             nil
  end

  test "a whole marked word needs an onset and two full verses cannot invent a hook" do
    saudade = track([cue(95_000, "Saudade")])

    for lyric <- [
          "[00:07.00]Bate saudade no terreiro",
          "[00:07.00]Saudades do meu sertão",
          "Saudade bate no terreiro"
        ] do
      assert VocalCue.match(saudade, Map.put(track([]), :raw_tags, %{"lyrics" => lyric})) == nil
    end

    # Two reviewed lines may both start with a common word without the DJ
    # ever having marked that word as the hook.
    assert VocalCue.match(
             track([cue(95_000, "Eu voltei pro sertão")]),
             track([cue(7_000, "Eu danço até de manhã")])
           ) == nil
  end

  test "word hooks keep the playable repeats and yield to a fully marked phrase" do
    exits = [cue(92_000, "Sanfona"), cue(97_000, "Sanfona"), cue(99_800, "Sanfona")]
    entries = [cue(12_000, "Sanfona chama"), cue(4_000, "Sanfona respondeu")]

    assert VocalCue.match(track(exits), track(entries)) ==
             %{out_ms: 97_000, in_ms: 4_000, phrase: "Sanfona"}

    assert VocalCue.match(
             track([cue(94_000, "Pé de serra") | exits]),
             track([cue(8_000, "Pé de serra") | entries])
           ) ==
             %{out_ms: 94_000, in_ms: 8_000, phrase: "Pé de serra"}

    assert VocalCue.match(Map.put(track(exits), :sacred_ending, true), track(entries)) == nil

    intro = %{"type" => "intro", "source" => "manual", "ms" => 12_000}
    assert %{in_ms: 12_000} = VocalCue.match(track(exits), track([intro | entries]))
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

    word_timed = %{incoming | raw_tags: %{"lyrics" => "[00:06]<00:07.030>Lua do sertão"}}
    assert VocalCue.match(outgoing, word_timed) == %{expected | in_ms: 7_030}

    for text <- [
          "Lua do sertão",
          "[00:07.025][Instrumental]",
          "[00:07.025]<00:77.030>Lua do sertão"
        ] do
      assert VocalCue.match(outgoing, %{incoming | raw_tags: %{"lyrics" => text}}) == nil
    end
  end

  test "a later repeat beyond the booth clamp cannot hide the playable occurrence" do
    a = track([cue(96_000, "Saudade"), cue(99_900, "Saudade")])
    b = track([cue(9_500, "saudade")])
    assert VocalCue.match(a, b) == %{out_ms: 96_000, in_ms: 9_500, phrase: "Saudade"}
  end

  test "curation omits the timed bonus when a protected ending or authored mix point owns the boundary" do
    a = struct!(Track, track([cue(98_000, "Lua cheia")]))
    b = struct!(Track, track([cue(7_000, "Lua cheia")]))

    evidence = fn prev, next ->
      TrackConnection.evidence(TrackConnection.profile(prev), TrackConnection.profile(next))
    end

    assert evidence.(a, b) == {:phrase, "Lua cheia"}
    assert evidence.(%{a | sacred_ending: true}, b) == nil
    assert evidence.(%{a | cue_points: [cue(99_500, "Lua cheia")]}, b) == nil

    assert evidence.(a, %{
             b
             | cue_points: [cue(7_000, "Lua cheia"), %{"type" => "intro", "ms" => 3_000}]
           }) == nil
  end

  test "repeated timed lines keep one best pair and prefer authored cues on each side" do
    # Repeated timestamps are valid LRC, including duplicate lyric tags on imports.
    exits = String.duplicate("[01:37.00]", 800) <> "A lua voltou"
    entries = String.duplicate("[00:01.00]", 800) <> "A lua voltou"
    manual_a = [cue(93_000, "A LUA voltou"), cue(95_000, "A lua voltou!")]
    manual_b = [cue(7_000, "A lua voltou"), cue(8_000, "A lua voltou")]

    for {a, b} <- [{manual_a, manual_b}, {Enum.reverse(manual_a), Enum.reverse(manual_b)}] do
      outgoing = Map.put(track(a), :raw_tags, %{"lyrics" => exits})
      incoming = Map.put(track(b), :raw_tags, %{"lyrics" => entries})

      assert VocalCue.match(outgoing, incoming) ==
               %{out_ms: 95_000, in_ms: 7_000, phrase: "A lua voltou!"}
    end
  end

  test "a phrase confirmed on the receiving deck keeps the DJ's spelling over embedded text" do
    a = Map.put(track([]), :raw_tags, %{"lyrics" => "[01:35.00]lua do sertão"})
    b = track([cue(8_000, "Lua do Sertão!")])
    assert %{phrase: "Lua do Sertão!"} = VocalCue.match(a, b)
  end

  test "a reviewed phrase can land on the intro itself, including an authored intro at zero" do
    a = track([cue(95_000, "Meu sertão")])

    for source <- ["auto", "manual"] do
      point = %{
        "type" => "intro",
        "source" => source,
        "ms" => 0,
        "label" => "Cabeça",
        "vocal_label" => "Meu sertão",
        "vocal_source" => "manual"
      }

      assert %{out_ms: 95_000, in_ms: 0} = VocalCue.match(a, track([point]))
      assert VocalCue.match(a, track([Map.delete(point, "vocal_source")])) == nil
    end
  end

  defp track(cues), do: %{duration_ms: 100_000, cue_points: cues}

  defp cue(ms, label),
    do: %{"type" => "vocal", "source" => "manual", "ms" => ms, "label" => label}
end
