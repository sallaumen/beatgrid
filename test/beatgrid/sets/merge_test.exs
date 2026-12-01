defmodule Beatgrid.Sets.MergeTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.{Error, Sets}

  test "merging two namesakes creates a connected musical set of the distinct recordings" do
    [a, b, c, d] = for bpm <- [102, 104, 106, 108], do: insert(:track, bpm_manual: bpm * 1.0)
    {:ok, left} = Sets.create_filled("Baile", [a, b, c])
    {:ok, right} = Sets.create_filled("Baile", [b, d])
    {:ok, _} = Sets.connect(left, b, %{"type" => "brake"})
    before = Enum.map([left, right], &Sets.entries/1)

    assert {:ok, merged} = Sets.merge(left, right.id)
    refute merged.id in [left.id, right.id]
    assert merged.name == "Baile + Baile"
    [opening | rest] = entries = Sets.entries(merged)
    assert Enum.sort(Enum.map(entries, & &1.track.id)) == Enum.sort([a.id, b.id, c.id, d.id])
    assert opening.role == "abertura"
    assert is_nil(opening.transition)

    for [from, to] <- Enum.chunk_every(entries, 2, 1, :discard) do
      suggested = Sets.suggest_transition(from.track, to.track, to.position)
      assert Map.take(to.transition, Map.keys(suggested)) == suggested
    end

    assert List.last(rest).role == "queda"
    assert Enum.map([left, right], &Sets.entries/1) == before
  end

  test "a merge keeps the common target style and recordings with missing files or signals" do
    name = String.duplicate("Forró", 51)
    {:ok, left} = Sets.create(name)
    {:ok, right} = Sets.create(name)
    {:ok, _} = Sets.set_target_style(left, "forro")
    {:ok, _} = Sets.set_target_style(right, "forro")
    track = insert(:track, status: :missing, duration_ms: nil)
    {:ok, _} = Sets.append(right, track)
    assert {:ok, merged} = Sets.merge(left, right.id)
    assert merged.target_style == "forro"
    assert String.contains?(merged.name, " + ")
    assert length(String.codepoints(merged.name)) == 255
    assert [%{id: id}] = Sets.tracks(merged)
    assert id == track.id
  end

  test "a deleted, invalid or identical second source leaves the library of sets untouched" do
    {:ok, left} = Sets.create("Primeiro")
    {:ok, gone} = Sets.create("Segundo")
    {:ok, _} = Sets.delete(gone)

    for id <- [left.id, gone.id, "", "invalid"] do
      assert {:error, %Error{}} = Sets.merge(left, id)
      assert [left] == Sets.list()
    end
  end
end
