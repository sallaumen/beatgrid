defmodule Beatgrid.Workers.UniqueContractTest do
  @moduledoc """
  A queue can stay paused for a whole set. A worker that means "one at a time" must not
  forget the job that waits: with a window in seconds, a second click an hour later queued
  the same work again.
  """
  use ExUnit.Case, async: true

  {:ok, modules} = :application.get_key(:beatgrid, :modules)

  @workers Enum.filter(
             modules,
             &(Code.ensure_loaded?(&1) and function_exported?(&1, :__opts__, 0))
           )

  test "work that is unique until it finishes stays unique however long it waits" do
    assert length(@workers) > 20

    forgetful =
      for worker <- @workers,
          %{period: period, states: states} <- [worker.new(%{}).changes[:unique]],
          "completed" not in Enum.map(states, &to_string/1),
          period != :infinity,
          do: worker

    assert forgetful == []
  end
end
