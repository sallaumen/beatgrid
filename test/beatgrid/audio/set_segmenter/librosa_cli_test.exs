defmodule Beatgrid.Audio.SetSegmenter.LibrosaCliTest do
  use ExUnit.Case, async: true

  alias Beatgrid.Audio.SetSegmenter.LibrosaCli

  test "parse_lines collects final segments and dispatches progress" do
    on_progress = fn p -> send(self(), {:tick, p}) end

    output = """
    {"progress": {"stage": "segments", "done": 1, "total": 2}}
    {"progress": {"stage": "segments", "done": 2, "total": 2}}
    {"segments": [{"start_ms": 0, "end_ms": 1000, "bpm": 120.0, "key": 7, "mode": 1}]}
    """

    assert {:ok, [seg]} = LibrosaCli.parse_lines(output, :segments, on_progress)
    assert seg.start_ms == 0 and seg.bpm == 120.0
    assert_received {:tick, %{stage: "segments", done: 1, total: 2}}
    assert_received {:tick, %{stage: "segments", done: 2, total: 2}}
  end

  test "parse_lines collects candidates" do
    output = ~s({"candidates": [{"start_ms": 0, "strength": 0.9}]}\n)

    assert {:ok, [%{start_ms: 0, strength: 0.9}]} =
             LibrosaCli.parse_lines(output, :candidates, fn _ -> :ok end)
  end

  test "partially valid results never become a successful replacement" do
    good = %{start_ms: 0, end_ms: 5000, bpm: 120, key: 9, mode: 0}
    second = %{good | start_ms: 5000, end_ms: 7000}

    for bad <- [
          %{key: -1},
          %{mode: 2},
          %{bpm: 0},
          %{start_ms: "5000"},
          %{end_ms: 5000},
          %{start_ms: 4500},
          %{start_ms: 5100}
        ] do
      output = Jason.encode!(%{segments: [good, Map.merge(second, bad)]})
      assert {:error, _} = LibrosaCli.parse_lines(output, :segments, fn _ -> :ok end)
    end
  end

  test "empty and incomplete analyses cannot overwrite the current segments" do
    for list <- [[], [%{start_ms: 0, end_ms: 1000}]] do
      output = Jason.encode!(%{segments: list})
      assert {:error, _} = LibrosaCli.parse_lines(output, :segments, fn _ -> :ok end)
    end
  end

  test "candidates must have a numeric strength and a valid timestamp" do
    for entry <- [%{start_ms: -1, strength: 1}, %{start_ms: 1, strength: "1"}] do
      output = Jason.encode!(%{candidates: [entry]})
      assert {:error, _} = LibrosaCli.parse_lines(output, :candidates, fn _ -> :ok end)
    end
  end

  test "parse_lines errors when the final line is missing" do
    output = ~s({"progress": {"stage": "segments", "done": 1, "total": 1}}\n)
    assert {:error, _} = LibrosaCli.parse_lines(output, :segments, fn _ -> :ok end)
  end

  test "classify_line recognises progress lines" do
    json = ~s({"progress": {"stage": "bpm", "done": 3, "total": 10}})
    assert {:ok, decoded} = Jason.decode(json)

    assert {:progress, %{stage: "bpm", done: 3, total: 10}} =
             LibrosaCli.classify_line({:ok, decoded})
  end

  test "classify_line recognises segments lines" do
    json = ~s({"segments": [{"start_ms": 0, "end_ms": 1000, "bpm": 120.0, "key": 7, "mode": 1}]})
    assert {:ok, decoded} = Jason.decode(json)
    assert {:segments, [_]} = LibrosaCli.classify_line({:ok, decoded})
  end

  test "classify_line recognises candidates lines" do
    json = ~s({"candidates": [{"start_ms": 0, "strength": 0.9}]})
    assert {:ok, decoded} = Jason.decode(json)
    assert {:candidates, [_]} = LibrosaCli.classify_line({:ok, decoded})
  end

  test "classify_line ignores unknown JSON" do
    assert :ignore = LibrosaCli.classify_line({:ok, %{"unknown" => true}})
  end

  test "classify_line ignores parse errors" do
    assert :ignore = LibrosaCli.classify_line({:error, %Jason.DecodeError{}})
  end

  test "parse_lines tolerates null bpm/key (short segment)" do
    output =
      ~s({"segments": [{"start_ms": 0, "end_ms": 1000, "bpm": null, "key": null, "mode": null}]}\n)

    assert {:ok, [%{bpm: nil, key: nil, mode: nil}]} =
             LibrosaCli.parse_lines(output, :segments, fn _ -> :ok end)
  end
end
