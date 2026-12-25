defmodule Beatgrid.Audio.LibrosaCliTest do
  use ExUnit.Case, async: true

  alias Beatgrid.Audio.LibrosaCli

  @fixture Path.expand(Path.join([__DIR__, "..", "..", "support", "fixtures", "sample.mp3"]))

  test "a missing file answers :enoent without starting the script" do
    assert {:error, :enoent} = LibrosaCli.analyze("/nonexistent/ghost.mp3")
  end

  describe "parse/1" do
    test "parses the analyzer JSON line" do
      assert {:ok, %{bpm: 128.0, key: 9, mode: 0}} =
               LibrosaCli.parse(~s({"bpm":128.0,"key":9,"mode":0}))
    end

    test "coerces an integer bpm to a float" do
      assert {:ok, %{bpm: 120.0}} = LibrosaCli.parse(~s({"bpm":120,"key":0,"mode":1}))
    end

    test "no beat and no sound read as unknown, never as 0 BPM in C minor" do
      assert {:ok, %{bpm: nil, key: nil, mode: nil, beats: []}} =
               LibrosaCli.parse(~s({"bpm":null,"key":null,"mode":null,"beats":[]}))

      assert {:error, _} = LibrosaCli.parse(~s({"bpm":0.0,"key":9,"mode":null,"beats":[]}))
    end

    test "errors on non-JSON or unexpected shapes" do
      assert {:error, _} = LibrosaCli.parse("boom")
      assert {:error, _} = LibrosaCli.parse(~s({"bpm":120}))
      assert {:error, _} = LibrosaCli.parse(~s({"bpm":120,"key":0,"mode":1,"beats":["x"]}))
    end

    test "reads the beats the record was tracked on, in whole milliseconds" do
      assert {:ok, %{bpm: 93.96, beats: [370, 1009, 1648]}} =
               LibrosaCli.parse(~s({"bpm":93.96,"key":0,"mode":1,"beats":[370.2,1008.6,1648]}))
    end

    test "rejects impossible keys and a timeline that is unusable after rounding" do
      good = %{bpm: 120, key: 0, mode: 1, beats: [0, 500]}

      for bad <- [
            %{key: 12},
            %{key: -1},
            %{mode: 2},
            %{bpm: 0},
            %{bpm: -1},
            %{beats: [500, 0]},
            %{beats: [0, 500, 500.1]}
          ] do
        assert {:error, _} = LibrosaCli.parse(Jason.encode!(Map.merge(good, bad)))
      end
    end

    test "an older script's line without beats reads as no beats" do
      assert {:ok, %{beats: []}} = LibrosaCli.parse(~s({"bpm":120,"key":0,"mode":1}))
    end
  end

  # `:librosa`-tagged: runs the real python+librosa script; excluded by default.
  @tag :librosa
  test "analyzes a real mp3 via the librosa script" do
    # the fixture is ~1s of silence: the real pipeline runs and finds nothing to report.
    assert {:ok, %{bpm: nil, key: nil, mode: nil, beats: []}} = LibrosaCli.analyze(@fixture)
  end
end
