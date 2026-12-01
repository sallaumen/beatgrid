defmodule Beatgrid.Sets.VoiceClashTest do
  use ExUnit.Case, async: true

  alias Beatgrid.Sets.VoiceClash

  defp line(ms, stop, label \\ "verso"), do: %{"ms" => ms, "end_ms" => stop, "label" => label}

  describe "window/1" do
    test "a blend overlaps from the fire for its reference length, on both clocks" do
      assert VoiceClash.window(%{"type" => "crossfade", "from_ms" => 150_000, "to_ms" => 4_000}) ==
               %{out_ms: 150_000, in_ms: 4_000, ms: 8_000}
    end

    test "the echo only overlaps where the dry voice meets the rising record" do
      assert VoiceClash.window(%{"type" => "echo", "from_ms" => 150_000, "to_ms" => 0}) ==
               %{out_ms: 152_400, in_ms: 2_400, ms: 600}
    end

    test "a cut, a drop, a breather and a sequential pair keep the two records apart" do
      for type <- ~w(cut brake scratch_cut spinback chirp transform scribble) do
        assert VoiceClash.window(%{"type" => type, "from_ms" => 1, "to_ms" => 0}) == :apart
      end

      breather = %{"type" => "echo", "breather" => true, "from_ms" => 196_000, "to_ms" => 0}
      assert VoiceClash.window(breather) == :apart
      assert VoiceClash.window(nil) == :apart
    end

    test "a blend without both positions has no known window" do
      assert VoiceClash.window(%{"type" => "fade", "from_ms" => nil, "to_ms" => 0}) == :unknown

      assert VoiceClash.window(%{"type" => "fade", "from_ms" => 9_000, "to_ms" => nil}) ==
               :unknown
    end
  end

  describe "check/4" do
    @window %{out_ms: 150_000, in_ms: 4_000, ms: 8_000}

    test "reports where both voices sing, on each record's clock" do
      out = [line(140_000, 149_000, "antes"), line(151_000, 156_000, "Adeus, meu bem")]
      into = [line(5_000, 7_000, "Cheguei"), line(9_000, 20_000, "Vem dançar")]

      assert %{status: :clash, ms: 3_000, spans: [first, second]} =
               VoiceClash.check(out, into, @window)

      assert first == %{
               out_ms: 151_000,
               in_ms: 5_000,
               ms: 2_000,
               out_label: "Adeus, meu bem",
               in_label: "Cheguei"
             }

      assert %{out_ms: 155_000, in_ms: 9_000, ms: 1_000, in_label: "Vem dançar"} = second
    end

    test "lines that only touch do not cross" do
      out = [line(150_000, 152_000)]
      into = [line(6_000, 9_000)]

      assert %{status: :clear, ms: 0, spans: []} = VoiceClash.check(out, into, @window)
      # The window itself is half-open too: a line ending where it starts is outside.
      assert %{status: :clear} = VoiceClash.check([line(140_000, 150_000)], into, @window)
    end

    test "a crossing inside the tolerance is not a warning" do
      out = [line(150_000, 152_000)]
      into = [line(4_000, 4_800)]

      assert %{status: :clear, ms: 800} = VoiceClash.check(out, into, @window, 1_000)
      assert %{status: :clash, ms: 800} = VoiceClash.check(out, into, @window, 500)
    end

    test "no lyrics on either record is unknown, never clear" do
      sung = [line(151_000, 156_000)]

      assert %{status: :unknown, ms: 0, spans: []} = VoiceClash.check([], [], @window)
      assert %{status: :unknown} = VoiceClash.check(sung, [], @window)
      assert %{status: :unknown} = VoiceClash.check([], [line(5_000, 7_000)], @window)
    end

    test "one known record that is silent in the window is enough to be clear" do
      silent_exit = [line(100_000, 120_000)]
      assert %{status: :clear} = VoiceClash.check(silent_exit, [], @window)
      assert %{status: :clear} = VoiceClash.check([], [line(30_000, 34_000)], @window)
    end

    test "a line sings until the voice end, else the recognizer end, else five seconds or the next line" do
      voice = [%{"ms" => 149_000, "end_ms" => 158_000, "voice_end_ms" => 151_000, "label" => "a"}]
      into = [line(4_000, 12_000)]
      assert %{ms: 1_000} = VoiceClash.check(voice, into, @window, 0)

      bare = [%{"ms" => 149_000, "label" => "a"}, %{"ms" => 152_000, "label" => "b"}]
      # 149→152 (cut by the next line) and 152→157: all seven seconds inside the window.
      assert %{ms: 7_000} = VoiceClash.check(bare, into, @window, 0)
    end

    test "records kept apart never clash, with or without lyrics" do
      assert VoiceClash.check([], [], :apart) == %{status: :apart, ms: 0, spans: []}
      assert %{status: :apart} = VoiceClash.check([line(0, 9_000)], [line(0, 9_000)], :apart)
    end

    test "an unknown window is unknown even with both lyrics" do
      assert %{status: :unknown} = VoiceClash.check([line(0, 9_000)], [line(0, 9_000)], :unknown)
    end
  end
end
