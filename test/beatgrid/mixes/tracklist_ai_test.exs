defmodule Beatgrid.Mixes.TracklistAITest do
  use ExUnit.Case, async: true

  import Mox

  setup :verify_on_exit!

  alias Beatgrid.Mixes.TracklistAI

  test "an empty list for a blank description without calling the AI" do
    assert TracklistAI.parse("") == {:ok, []}
    assert TracklistAI.parse(nil) == {:ok, []}
  end

  test "parses the AI's structured tracklist into ordered maps" do
    expect(Beatgrid.AI.Mock, :complete, fn _prompt, _schema, _opts ->
      {:ok,
       %{
         "tracklist" => [
           %{"position" => 0, "start_seconds" => 0, "artist" => "A", "title" => "One"},
           %{"position" => 1, "start_seconds" => 270, "artist" => "B", "title" => "Two"}
         ]
       }}
    end)

    assert {:ok, [%{position: 0, start_seconds: 0, artist: "A", title: "One"}, t_2]} =
             TracklistAI.parse("00:00 A - One\n04:30 B - Two")

    assert t_2.start_seconds == 270 and t_2.artist == "B"
  end

  test "an empty list when the AI finds no tracklist" do
    expect(Beatgrid.AI.Mock, :complete, fn _p, _s, _o -> {:ok, %{"tracklist" => []}} end)
    assert TracklistAI.parse("just some hype text, no tracklist") == {:ok, []}
  end

  test "an AI that fails or answers something else is an error, not an empty tracklist" do
    for reply <- [{:error, :timeout}, {:ok, %{"message" => "limit reached"}}] do
      expect(Beatgrid.AI.Mock, :complete, fn _p, _s, _o -> reply end)
      assert {:error, _reason} = TracklistAI.parse("00:00 A - One")
    end
  end
end
