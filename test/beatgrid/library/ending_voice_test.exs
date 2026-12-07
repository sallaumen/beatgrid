defmodule Beatgrid.Library.EndingVoiceTest do
  use ExUnit.Case, async: true

  alias Beatgrid.Library.EndingVoice

  defp track(outro, attrs \\ %{}) do
    Map.merge(
      %{duration_ms: 274_000, sacred_ending: false, raw_tags: %{}, cue_points: List.wrap(outro)},
      attrs
    )
  end

  defp outro(ms, extra), do: Map.merge(%{"ms" => ms, "type" => "outro", "label" => nil}, extra)

  @last_line [%{"ms" => 238_000, "end_ms" => 243_000, "voice_end_ms" => 242_500, "label" => "x"}]

  test "a detected exit after the last phrase, with a measured fall, is clear" do
    auto = outro(268_600, %{"source" => "auto", "drop_db" => 6.3})

    assert {:clear,
            %{
              outro_ms: 268_600,
              drop_db: 6.3,
              remaining_ms: 5_400,
              source: "auto",
              voice_end_ms: 242_500,
              heard?: true
            }} = EndingVoice.verdict(track(auto), @last_line)
  end

  test "an exit inside the last phrase cuts it and offers the first free position" do
    auto = outro(241_000, %{"source" => "auto", "drop_db" => 7.1})

    assert {:cuts_phrase, %{voice_end_ms: 242_500, suggested_ms: 243_000}} =
             EndingVoice.verdict(track(auto), @last_line)

    # The DJ's own exit is judged by the voice alone.
    assert {:cuts_phrase, %{source: "manual"}} =
             EndingVoice.verdict(track(outro(241_000, %{})), @last_line)
  end

  test "a detected exit without a measured fall of 6 dB is not trusted" do
    assert {:no_drop, _} =
             EndingVoice.verdict(track(outro(268_600, %{"source" => "auto"})), @last_line)

    weak = outro(268_600, %{"source" => "auto", "drop_db" => 5.9})
    assert {:no_drop, %{drop_db: 5.9}} = EndingVoice.verdict(track(weak), @last_line)
    assert {:clear, %{source: "manual"}} = EndingVoice.verdict(track(outro(268_600, %{})), [])
  end

  test "no exit, an exit past the file, and a protected ending" do
    assert {:no_outro, _} = EndingVoice.verdict(track([]), @last_line)
    assert {:no_outro, _} = EndingVoice.verdict(track(outro(274_000, %{})), @last_line)

    auto = outro(268_600, %{"source" => "auto", "drop_db" => 6.3})
    assert {:sacred, _} = EndingVoice.verdict(track(auto, %{sacred_ending: true}), @last_line)
  end
end
