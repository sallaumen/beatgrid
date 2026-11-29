defmodule Beatgrid.Sets.PositionConcurrencyTest do
  use ExUnit.Case, async: false

  import Beatgrid.Factory
  import Ecto.Query, only: [from: 2]

  alias Beatgrid.Library.{Track, Tracks}
  alias Beatgrid.Repo
  alias Beatgrid.Sets
  alias Ecto.Adapters.SQL.Sandbox

  test "a library deletion cannot invalidate the selected ordinal before the move commits" do
    # Two connections must see the same committed fixtures for PostgreSQL to
    # exercise its real FK cascade. Only these test-owned records are removed.
    {set, [first, _middle, last] = tracks} =
      unboxed(fn ->
        {:ok, fixture} =
          Repo.transact(fn ->
            {:ok, set} = Sets.create("Position lock fixture")

            tracks =
              for n <- 1..3 do
                track = insert(:track, rel_path: "test/#{set.id}/#{n}.mp3")
                {:ok, _} = Sets.append(set, track)
                track
              end

            {:ok, {set, tracks}}
          end)

        fixture
      end)

    on_exit(fn ->
      unboxed(fn ->
        Sets.delete(set)
        ids = Enum.map(tracks, & &1.id)
        Repo.delete_all(from t in Track, where: t.id in ^ids)
      end)
    end)

    unboxed(fn ->
      Repo.transact(fn ->
        assert {:ok, 2} = Sets.move_to_position(set, last.id, 2)
        # This first member did not need an UPDATE during the move. Losing it
        # now would commit the requested track at ordinal 1 instead of 2.
        deletion = Task.async(fn -> unboxed(fn -> try_delete(first) end) end)
        assert Task.await(deletion) == :lock_not_available
        {:ok, :done}
      end)
    end)

    assert {:ok, _} = unboxed(fn -> Tracks.delete(first) end)
  end

  defp try_delete(track) do
    Repo.transact(fn ->
      Repo.query!("SET LOCAL lock_timeout = '150ms'")
      Tracks.delete(track)
    end)
  rescue
    error in Postgrex.Error -> error.postgres.code
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
