defmodule BeatgridWeb.GroupPickerTest do
  use BeatgridWeb.ConnCase, async: false
  import Beatgrid.Factory
  import Phoenix.LiveViewTest
  alias Beatgrid.{GroupSessions, SetGroups, Sets}
  alias Beatgrid.Library.Track

  setup do
    {:ok, set} = Sets.create_filled("MPB", [insert(:track, duration_ms: 180_000)])
    {:ok, group} = SetGroups.create("Sexta", :planner)
    for _ <- 1..2, do: SetGroups.link(group.id, set.id, 30, :planner)
    %{set: set, group: group}
  end

  test "from one set find its groups, open one in the booth or link another", %{
    conn: conn,
    set: set,
    group: group
  } do
    {:ok, other} = SetGroups.create("Depois", :planner)
    {:ok, editor, _} = live(conn, ~p"/set/#{set.id}")
    assert has_element?(editor, "#source-nav [aria-current=page]", "Sets")

    {:ok, list, _} =
      editor
      |> element("#set-choose-group")
      |> render_click()
      |> follow_redirect(conn, ~p"/grupos?set=#{set.id}")

    assert has_element?(list, "#app-destinations a[aria-current=page][href='/grupos']")
    assert has_element?(list, "#source-nav [aria-current=page]", "Grupos")
    assert has_element?(list, "#source-nav a[href='/set/#{set.id}']")
    assert has_element?(list, "#group-row-#{group.id}", "Inclui este set")
    assert has_element?(list, "#group-row-#{group.id}", "2 faixas")
    assert has_element?(list, "#group-row-#{group.id}", "0:06:00")
    list |> element("#group-open-#{group.id}") |> render_click()
    [queue] = GroupSessions.list(group.id)
    assert_redirect(list, ~p"/discotecagem?set=#{queue.id}")
    {:ok, list, _} = live(conn, ~p"/grupos?set=#{set.id}")
    list |> element("#group-add-#{other.id}") |> render_click()
    [block] = SetGroups.plan(other.id).blocks
    assert block.set_id == set.id
    assert_patch(list, ~p"/grupos/#{other.id}?bloco=#{block.id}")
  end

  test "make a group from the selected set in one step", %{conn: conn, set: set} do
    {:ok, list, _} = live(conn, ~p"/grupos?set=#{set.id}")
    assert has_element?(list, "#new-group", "Criar e vincular")
    list |> form("#new-group", %{name: "Noite"}) |> render_submit()
    group = Enum.find(SetGroups.list(), &(&1.name == "Noite"))
    assert [%{"set_id" => id}] = group.blocks
    assert id == set.id
  end

  test "the booth keeps the playing source while browsing and on error, and starts or reopens an isolated queue",
       %{conn: conn, group: group, set: set} do
    {:ok, empty} = SetGroups.create("Vazio", :planner)
    {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{set.id}")
    assert has_element?(view, "#app-navigation a[href='/grupos'][data-picker=dj-groups]")
    assert has_element?(view, "#dj-set-picker[data-active=true]")
    view |> element("#dj-groups") |> render_click()
    assert has_element?(view, "#dj-group-picker", "Sexta")
    assert has_element?(view, "#group-open-#{empty.id}[disabled]")
    assert has_element?(view, "#group-row-#{group.id}", "Inclui este set")
    assert GroupSessions.list(group.id) == []
    view |> element("#close-groups") |> render_click()
    refute has_element?(view, "#dj-group-picker")
    view |> element("#dj-groups") |> render_click()
    render_click(view, "open_group", %{"group" => "invalid"})
    assert has_element?(view, "#dj-set-picker option[value='#{set.id}'][selected]")
    view |> element("#group-open-#{group.id}") |> render_click()
    [session] = GroupSessions.list(group.id)
    assert_patch(view, ~p"/discotecagem?set=#{session.id}")
    assert has_element?(view, "#dj-groups[data-active=true]", "Sexta")
    refute has_element?(view, "#dj-group-picker")
    refute has_element?(view, "#dj-set-picker option[value='#{session.id}']")
    refute_push_event(view, "dj_load", _)
    refute_push_event(view, "dj_stop", _)
    view |> form("#dj-set-picker", %{set_id: set.id}) |> render_change()
    assert_patch(view, ~p"/discotecagem?set=#{set.id}")
    view |> element("#dj-groups") |> render_click()
    view |> element("#group-resume-#{group.id}") |> render_click()
    assert_patch(view, ~p"/discotecagem?set=#{session.id}")
    assert has_element?(view, "#dj-groups[data-active=true]")
    assert [^session] = GroupSessions.list(group.id)
  end

  test "when a group takes over from its opener the next track is armed, with no restart",
       %{conn: conn, group: group, set: set} do
    [opener] = Sets.tracks(set)
    {:ok, _} = Sets.append(set, insert(:track, tag_title: "Segunda"))
    {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{set.id}")
    render_click(view, "deck_started", %{"track_id" => opener.id, "deck" => "a"})
    assert_push_event(view, "dj_hint", %{track: %{title: "Segunda"}})
    view |> element("#dj-groups") |> render_click()
    view |> element("#group-open-#{group.id}") |> render_click()
    [session] = GroupSessions.list(group.id)
    [_, second, _, _] = GroupSessions.entries(GroupSessions.get(session.id))
    key = Track.playback_id(second.track)
    assert_push_event(view, "dj_hint", %{track: %{id: ^key}})
    assert has_element?(view, "#dj-set-loop", "Repetir grupo")
    refute_push_event(view, "dj_load", _)
  end

  test "a request made Próxima while the handed-over opener plays is really next",
       %{conn: conn, group: group, set: set} do
    [opener] = Sets.tracks(set)
    {:ok, _} = Sets.append(set, insert(:track, tag_title: "Segunda"))
    request = insert(:track, tag_title: "Pedido")
    {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{set.id}")
    render_click(view, "deck_started", %{"track_id" => opener.id, "deck" => "a"})
    view |> element("#dj-groups") |> render_click()
    view |> element("#group-open-#{group.id}") |> render_click()
    [%{id: id}] = GroupSessions.list(group.id)

    render_hook(view, "queue_add", %{"set_id" => id, "track_id" => request.id, "at" => "next"})

    assert [first, second | _] = id |> GroupSessions.get() |> GroupSessions.entries()
    assert {first.track.id, second.track.id} == {opener.id, request.id}
    assert_push_event(view, "dj_hint", %{track: %{title: "Pedido"}})
    assert has_element?(view, "#dj-queue-announce", "Pedido é a Próxima, nº 2")
  end

  describe "while the record from before the group still plays" do
    setup %{conn: conn, group: group, set: set} do
      [opener] = Sets.tracks(set)
      {:ok, _} = Sets.append(set, insert(:track, tag_title: "Segunda"))
      {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{set.id}")
      render_click(view, "deck_started", %{"track_id" => opener.id, "deck" => "a"})
      view |> element("#dj-groups") |> render_click()
      view |> element("#group-open-#{group.id}") |> render_click()
      [session] = GroupSessions.list(group.id)
      [_, second | _] = GroupSessions.entries(GroupSessions.get(session.id))
      key = Track.playback_id(second.track)
      assert_push_event(view, "dj_hint", %{track: %{id: ^key}})
      %{view: view, opener: opener, session: session, key: key}
    end

    test "cancelling the first transition arms the same next track again", ctx do
      %{view: view, opener: opener, key: key} = ctx

      render_hook(view, "transition_started", %{
        "from_track_id" => opener.id,
        "to_track_id" => key,
        "type" => "cut",
        "deck" => "b"
      })

      render_hook(view, "transition_cancelled", %{"track_id" => opener.id, "deck" => "a"})
      assert_push_event(view, "dj_hint", %{track: %{id: ^key}})
    end

    test "a reconnect keeps the next track armed", ctx do
      %{conn: conn, opener: opener, session: session, key: key} = ctx
      {:ok, again, _} = live(conn, ~p"/discotecagem?set=#{session.id}")

      render_hook(again, "console_resync", %{
        "set_id" => session.id,
        "deck" => "a",
        "playing_track_id" => opener.id,
        "decks" => %{"a" => opener.id, "b" => key},
        "has_hint" => true,
        "armed" => %{"source_track_id" => opener.id, "planned_track_id" => key},
        "auto" => true
      })

      assert_push_event(again, "dj_hint", %{track: %{id: ^key}})
    end

    test "a media error skips to the group's next track", ctx do
      %{view: view, opener: opener, key: key} = ctx

      render_hook(view, "deck_error", %{
        "deck" => "a",
        "track_id" => opener.id,
        "was_playing" => true
      })

      assert_push_event(view, "dj_load", %{track: %{id: ^key}, autoplay: true})
    end
  end

  test "switching from another song queues the beginning of the group", %{
    conn: conn,
    group: group
  } do
    other = insert(:track)
    {:ok, view, _} = live(conn, ~p"/discotecagem")
    render_click(view, "deck_started", %{"track_id" => other.id, "deck" => "a"})
    view |> element("#dj-groups") |> render_click()
    view |> element("#group-open-#{group.id}") |> render_click()
    [session] = GroupSessions.list(group.id)
    [first, _] = GroupSessions.entries(GroupSessions.get(session.id))
    key = Track.playback_id(first.track)
    assert_push_event(view, "dj_hint", %{track: %{id: ^key}})
  end
end
