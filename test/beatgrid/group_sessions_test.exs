defmodule Beatgrid.GroupSessionsTest do
  use Beatgrid.DataCase, async: true
  alias Beatgrid.{BoothQueue, GroupSessions, SetGroups, Sets}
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
    key = Track.playback_id(first.track)
    {:ok, request} = BoothQueue.add(session, b, :next, key, nil, :booth)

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

  defp open_queue(tracks) do
    {:ok, source} = Sets.create_filled("Pista", tracks)
    {:ok, group} = SetGroups.create("Salão", :planner)
    {:ok, _} = SetGroups.link(group.id, source.id, nil, :planner)
    {:ok, session} = GroupSessions.start(group.id, :planner)
    session
  end

  defp order(session), do: Enum.map(GroupSessions.entries(session), & &1.track.id)

  test "Próxima follows the nearest surviving place when the record on air has no slot" do
    [a, b, c, first, second, third] = insert_list(6, :track)
    session = open_queue([a, b, c])
    [slot_a, slot_b, _] = Enum.map(GroupSessions.entries(session), &Track.playback_id(&1.track))

    {:ok, _} = BoothQueue.add(session, first, :next, a.id, [slot_a], :booth)
    assert order(session) == [a.id, first.id, b.id, c.id]

    {:ok, _} = BoothQueue.add(session, second, :next, "gone", ["also gone", slot_b], :booth)
    assert order(session) == [a.id, first.id, b.id, second.id, c.id]

    {:ok, _} = BoothQueue.add(session, third, :next, "gone", [], :booth)
    assert hd(order(session)) == third.id
  end

  test "a track deleted from the library leaves no hidden place in a saved queue" do
    [a, b, c, d, other] = insert_list(5, :track)
    session = open_queue([a, b, c, d])
    Beatgrid.Repo.delete!(a)

    assert GroupSessions.latest()[session.group_id].count == 3
    assert [%{count: 3}] = GroupSessions.list(session.group_id)

    [_, _, last] = GroupSessions.entries(session)
    {:ok, _} = GroupSessions.move(session, Track.playback_id(last.track), 2, :booth)
    assert order(session) == [b.id, d.id, c.id]

    third = Enum.at(GroupSessions.entries(session), 2)
    assert {:ok, _} = GroupSessions.replace(session, third.track, other, 3, :booth)
    assert order(session) == [b.id, d.id, other.id]
  end

  test "undo works in a queue that lost a track from the library" do
    [a, b, c] = insert_list(3, :track)
    session = open_queue([a, b, c])
    Beatgrid.Repo.delete!(a)

    [first, _] = GroupSessions.entries(session)
    {:ok, undo} = GroupSessions.remove(session, first.track, :booth)
    assert undo.order == Enum.map(GroupSessions.entries(session), &Track.playback_id(&1.track))
    assert :ok = GroupSessions.restore(session, undo.entry, undo.order, :booth)
    assert order(session) == [b.id, c.id]
  end

  test "clearing or repeating the pinned FX profile from the open queue is saved" do
    session = open_queue([insert(:track)])

    for profile <- ["roots", nil, "voice", nil] do
      assert {:ok, ^profile} = GroupSessions.profile(session, profile, :booth)
      assert GroupSessions.get(session.id).fx_profile == profile
    end

    Beatgrid.Repo.delete!(session)
    assert {:error, %{code: :missing_session}} = GroupSessions.profile(session, "roots", :booth)
  end
end
