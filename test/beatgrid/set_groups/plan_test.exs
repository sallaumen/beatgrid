defmodule Beatgrid.SetGroups.PlanTest do
  use ExUnit.Case, async: true

  alias Beatgrid.SetGroups.Plan

  test "each replay starts at the previous occurrence, even when a set is linked twice" do
    a = track("a", 120_000)

    blocks = [
      block("1", "intro", [a, track("homonym", 180_000)]),
      block("2", "end", [a]),
      block("3", "end", [a])
    ]

    assert [adjacent, later] = Plan.repetitions(blocks)
    assert %{between: 0, duration_ms: 0, from: %{block_id: "2"}, to: %{block_id: "3"}} = adjacent
    assert adjacent.from.set_id == adjacent.to.set_id

    assert %{
             between: 1,
             duration_ms: 180_000,
             from: %{block_id: "1", position: 1},
             to: %{block_id: "2"}
           } = later

    assert later.track.id == "a"
  end

  test "unknown audio only affects intervals that contain it" do
    a = track("a", 120_000)

    for gap <- [track("b", nil), track("b", 0), %{track("b", 5000) | status: :missing}] do
      blocks = [
        block("1", "start", [a, gap]),
        block("2", "end", [a, track("c", 2000)]),
        block("3", "once", [a])
      ]

      assert [%{between: 1, duration_ms: nil}, %{between: 1, duration_ms: 2000}] =
               Plan.repetitions(blocks)
    end
  end

  defp track(id, ms), do: %{id: id, title: "Volta", status: :present, duration_ms: ms}

  defp block(id, source, tracks),
    do: %{id: id, set_id: source, name: "Bloco", available: true, tracks: tracks}
end
