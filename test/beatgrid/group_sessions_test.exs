defmodule Beatgrid.GroupSessionsTest do
  use Beatgrid.DataCase, async: true
  alias Beatgrid.{GroupSessions, SetGroups, Sets}
  alias Beatgrid.Library.Track

  test "an independent, replayable performance preserves repetitions, order and only intact pairs" do
    a = insert(:track)
    b = insert(:track)
    {:ok, set} = Sets.create_filled("Fonte", [a, b])
    {:ok, _} = Sets.connect(set, b, %{"type" => "echo"})
    {:ok, group} = SetGroups.create("Festa", :planner)
    {:ok, _} = SetGroups.link(group.id, set.id, 30, :planner)
    {:ok, _} = SetGroups.link(group.id, set.id, 60, :planner)
    {:ok, session} = GroupSessions.start(group.id, :planner)
    assert [one, two, three, four] = GroupSessions.entries(session)
    assert two.transition["type"] == "echo"
    assert three.transition == nil
    assert one.track.id == three.track.id
    assert Track.playback_id(one.track) != Track.playback_id(three.track)
    assert Sets.live_hint([one, two, three, four], three.track, nil).position == 4
    :ok = Sets.remove(set, b)
    {:ok, _} = GroupSessions.move(session, Track.playback_id(three.track), 4, :booth)
    assert [_, _, moved, last] = GroupSessions.entries(session)
    assert moved.track.id == b.id
    assert moved.transition == nil
    assert last.track == three.track
    assert [only] = Sets.tracks(set)
    assert only.id == a.id
    assert SetGroups.plan(group.id).count == 2
    {:ok, saved} = GroupSessions.copy(session, :booth)
    {:ok, undo} = GroupSessions.remove(session, last.track, :booth)
    assert length(GroupSessions.entries(saved)) == 4
    assert length(GroupSessions.entries(session)) == 3
    :ok = GroupSessions.restore(session, undo.entry, undo.order, :booth)
    assert List.last(GroupSessions.entries(session)).track.id == a.id
    assert Sets.list() == [set]
  end

  test "a deleted original blocks a new handoff but cannot invalidate an old performance" do
    {:ok, group} = SetGroups.create("Salão", :planner)
    {:ok, source} = Sets.create("Vazio")
    {:ok, _} = SetGroups.link(group.id, source.id, nil, :planner)
    assert {:error, %{code: :incomplete_group}} = GroupSessions.start(group.id, :planner)
    a = insert(:track)
    {:ok, _} = Sets.append(source, a)
    {:ok, session} = GroupSessions.start(group.id, :planner)
    {:ok, _} = Sets.delete(source)
    refute hd(SetGroups.plan(group.id).blocks).available
    assert {:error, %{code: :incomplete_group}} = GroupSessions.start(group.id, :planner)
    assert hd(GroupSessions.entries(session)).track.id == a.id
  end

  test "late undo and stale swap cannot overwrite a request or a different seat" do
    {:ok, group} = SetGroups.create("Salão", :planner)
    a = insert(:track)
    b = insert(:track)
    {:ok, source} = Sets.create_filled("Pista", [a, b])
    {:ok, _} = SetGroups.link(group.id, source.id, nil, :planner)
    {:ok, session} = GroupSessions.start(group.id, :planner)
    [first, last] = GroupSessions.entries(session)
    {:ok, undo} = GroupSessions.remove(session, last.track, :booth)
    {:ok, request} = GroupSessions.add(session, b, :next, Track.playback_id(first.track), :booth)

    assert {:error, %{code: :stale_order}} =
             GroupSessions.restore(session, undo.entry, undo.order, :booth)

    assert {:error, %{code: :stale_order}} =
             GroupSessions.replace(session, last.track, a, 2, :booth)

    assert {:ok, _} = GroupSessions.replace(session, request, a, 2, :booth)
    [x, y] = GroupSessions.entries(session)
    assert x.track.id == y.track.id
    assert Track.playback_id(x.track) != Track.playback_id(y.track)
    assert Sets.live_hint([x, y], x.track, nil).position == 2
    assert Enum.map(Sets.tracks(source), & &1.id) == [a.id, b.id]
  end
end
