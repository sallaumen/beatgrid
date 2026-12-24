defmodule Beatgrid.SetGroupsTest do
  use Beatgrid.DataCase, async: true

  alias Beatgrid.{SetGroups, Sets}

  test "links stay live, targets follow their block, and styles count each appearance" do
    a = insert(:track, duration_ms: 1_800_000, tag_genre: nil, genre_folder: nil)
    b = insert(:track, duration_ms: 3_600_000, tag_genre: "Forró", genre_folder: nil)
    {:ok, first} = Sets.create_filled("Abertura", [a])
    {:ok, other} = Sets.create_filled("Salão", [b])
    {:ok, group} = SetGroups.create("Quinta", :planner)
    {:ok, _} = SetGroups.link(group.id, first.id, 30, :planner)
    {:ok, _} = SetGroups.link(group.id, other.id, 60, :planner)
    {:ok, _} = SetGroups.link(group.id, first.id, 30, :planner)

    %{blocks: [start, dance, finish], duration_ms: 7_200_000, repeats: 1} =
      SetGroups.plan(group.id)

    assert start.id != finish.id
    {:ok, _} = SetGroups.move(group.id, dance.id, 1, :planner)
    {:ok, _} = SetGroups.style(group.id, a.id, "Nova MPB", :planner)
    {:ok, _} = Sets.rename(first, "MPB")

    {:ok, _} =
      Sets.append(first, insert(:track, duration_ms: nil, tag_genre: nil, genre_folder: nil))

    plan = SetGroups.plan(group.id)

    assert Enum.map(plan.blocks, &{&1.name, &1.minutes}) == [
             {"Salão", 60},
             {"MPB", 30},
             {"MPB", 30}
           ]

    assert plan.pending == 2
    assert plan.target_ms == 7_200_000
    assert %{count: 2, duration_ms: 3_600_000} = Enum.find(plan.styles, &(&1.name == "Nova MPB"))
    assert hd(Sets.tracks(first)).tag_genre == nil
    {:ok, _} = SetGroups.unlink(group.id, start.id, :planner)
    assert length(SetGroups.plan(group.id).blocks) == 2
    assert length(Sets.tracks(first)) == 2
  end

  test "a kept copy with its own style keeps it when the duplicate leaves" do
    [loser, keeper, untouched] = insert_list(3, :track)
    {:ok, set} = Sets.create_filled("Pista", [loser, keeper])
    {:ok, group} = SetGroups.create("Quinta", :planner)
    {:ok, _} = SetGroups.link(group.id, set.id, nil, :planner)
    {:ok, _} = SetGroups.style(group.id, loser.id, "Roots", :planner)
    {:ok, _} = SetGroups.style(group.id, keeper.id, "MPB", :planner)

    {:ok, _} = Sets.adopt_memberships(untouched.id, keeper.id)
    assert SetGroups.plan(group.id).group.styles == %{loser.id => "Roots", keeper.id => "MPB"}

    {:ok, _} = Sets.adopt_memberships(loser.id, keeper.id)
    assert SetGroups.plan(group.id).group.styles == %{keeper.id => "MPB"}
  end
end
