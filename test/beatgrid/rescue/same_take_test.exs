defmodule Beatgrid.Rescue.SameTakeTest do
  use ExUnit.Case, async: true

  alias Beatgrid.Rescue.SameTake

  @beats Enum.map(1..10, &(&1 * 600))
  @ghost %{duration_ms: 10_000, beat_times_ms: @beats}

  test "uses the duration verified by a complete decode over a short header" do
    assert SameTake.duration_ms(170_000, :ok) == 170_000
    assert SameTake.duration_ms(170_000, {:ok, 180_000}) == 180_000
    assert SameTake.duration_ms(nil, :ok) == nil
  end

  test "matches at the original timestamps, not after shifting the recording" do
    assert SameTake.compare(@ghost, @ghost) == {:same, 100}
    assert SameTake.compare(@ghost, shifted(30)) == {:same, 100}
    assert SameTake.compare(@ghost, shifted(-50)) == {:same, 100}
    assert SameTake.compare(@ghost, shifted(51)) == :other_take
    assert SameTake.compare(@ghost, shifted(200)) == :other_take
  end

  test "matches one-to-one against the old grid and checks 90% before rounding" do
    assert SameTake.compare(@ghost, %{@ghost | beat_times_ms: tl(@beats)}) == {:same, 90}

    close = %{@ghost | beat_times_ms: [60, 100, 150]}
    assert SameTake.compare(close, %{@ghost | beat_times_ms: [80, 150]}) == :other_take

    beats = Enum.map(1..29, &(&1 * 300))
    old = %{@ghost | beat_times_ms: beats}
    assert SameTake.compare(old, %{@ghost | beat_times_ms: Enum.drop(beats, 3)}) == :other_take
  end

  test "shows the signed difference when the copy is more than two seconds off" do
    assert SameTake.compare(@ghost, %{@ghost | duration_ms: 12_000}) == {:same, 100}
    assert SameTake.compare(@ghost, %{@ghost | duration_ms: 7_999}) == {:length, -2_001}
    assert SameTake.compare(@ghost, %{@ghost | duration_ms: 24_000}) == {:length, 14_000}
  end

  test "missing measurements never authorize a swap" do
    for missing <- [%{beat_times_ms: nil}, %{beat_times_ms: []}, %{duration_ms: nil}] do
      incomplete = Map.merge(@ghost, missing)
      assert SameTake.compare(incomplete, @ghost) == :unread
      assert SameTake.compare(@ghost, incomplete) == :reading
    end
  end

  defp shifted(delta), do: %{@ghost | beat_times_ms: Enum.map(@beats, &(&1 + delta))}
end
