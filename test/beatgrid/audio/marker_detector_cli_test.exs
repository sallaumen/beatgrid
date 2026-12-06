defmodule Beatgrid.Audio.MarkerDetectorCliTest do
  use ExUnit.Case, async: true

  alias Beatgrid.Audio.MarkerDetectorCli
  alias Beatgrid.Markers

  @fixture Path.expand(Path.join([__DIR__, "..", "..", "support", "fixtures", "sample.mp3"]))

  describe "parse/1" do
    test "takes the last markers line, ignoring progress lines" do
      output = """
      {"progress": {"stage": "decoding", "done": 1, "total": 1}}
      {"progress": {"stage": "structure", "done": 1, "total": 1}}
      {"markers": {"intro_ms": 1200, "outro_ms": 150000, "beat_ms": 500, "bpm": 120.0, "sections": [30000], "repeats": [{"ms": 30000, "repeat_ms": 72000}]}}
      """

      assert {:ok, detection} = MarkerDetectorCli.parse(output)
      assert detection.intro_ms == 1200
      assert detection.outro_ms == 150_000
      assert detection.sections == [30_000]
      assert detection.repeats == [%{"ms" => 30_000, "repeat_ms" => 72_000}]
    end

    test "stores the measured drop only when the vocal release leaves the ending free" do
      data = ~s({"markers":{"outro_ms":16000,"outro_drop_db":7.4,"sections":[]}})
      assert {:ok, outcome} = MarkerDetectorCli.parse(data)
      track = %{cue_points: [], raw_tags: %{}, duration_ms: 20_000}
      early = %{"ms" => 9_000, "voice_end_ms" => 12_000}
      assert [%{"ms" => 16_000, "drop_db" => 7.4}] = Markers.auto_markers(outcome, track, [early])
      line = %{"ms" => 14_000, "voice_end_ms" => 15_800}
      assert [] == Markers.auto_markers(outcome, track, [line])
    end

    test "an early exit needs a transcript and a located end of the last sung line" do
      data = ~s({"markers":{"outro_ms":16000,"outro_drop_db":7.4,"sections":[]}})
      assert {:ok, outcome} = MarkerDetectorCli.parse(data)
      track = %{cue_points: [], raw_tags: %{}, duration_ms: 20_000}
      assert [] == Markers.auto_markers(outcome, track)
      # Whisper closed the line at 13 s, yet no pause of the voice was found after it.
      held = %{"ms" => 9_000, "end_ms" => 13_000}
      assert [] == Markers.auto_markers(outcome, track, [held])

      assert [%{"drop_db" => 7.4}] =
               Markers.auto_markers(outcome, track, [%{held | "end_ms" => 10_400}])
    end

    test "errors when no markers line exists" do
      assert {:error, {:no_markers, _}} = MarkerDetectorCli.parse("garbage\n")
    end
  end

  test "a missing file answers {:error, :enoent} without launching python" do
    assert {:error, :enoent} = MarkerDetectorCli.detect("/nowhere/ghost.mp3")
  end

  # `:librosa`-tagged: runs the real python+librosa v2 script; excluded by
  # default. The fixture is a ~1s clip — no beat grid, no structure — so this
  # pins the graceful-degrade path: the full shape comes back, never a crash.
  @tag :librosa
  test "analyzes a real (tiny) mp3 via the v2 script without crashing" do
    assert {:ok, detection} = MarkerDetectorCli.detect(@fixture)
    assert Map.has_key?(detection, :intro_ms)
    assert Map.has_key?(detection, :outro_ms)
    assert is_list(detection.sections)
  end
end
