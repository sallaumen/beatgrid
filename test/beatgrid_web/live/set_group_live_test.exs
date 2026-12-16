defmodule BeatgridWeb.SetGroupLiveTest do
  use BeatgridWeb.ConnCase, async: false
  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.{GroupSessions, SetGroups, Sets}
  alias Beatgrid.Library.Track

  test "the planner links real sets, restores the selection and hands off a fresh queue", %{
    conn: conn
  } do
    a =
      insert(:track,
        tag_title: "Volta",
        duration_ms: 1_800_000,
        genre_folder: nil,
        tag_genre: nil
      )

    {:ok, source} = Sets.create_filled("Abertura", [a])
    {:ok, editor, _} = live(conn, ~p"/set/#{source.id}")
    assert has_element?(editor, "a[href='/grupos']", "Grupos")
    {:ok, view, _} = live(conn, ~p"/grupos")
    view |> form("#new-group", %{name: "Sexta"}) |> render_submit()
    [group] = SetGroups.list()
    assert_patch(view, ~p"/grupos/#{group.id}")
    view |> form("#link-set", %{source: source.id, minutes: "30"}) |> render_submit()
    [block] = SetGroups.plan(group.id).blocks
    assert_patch(view, ~p"/grupos/#{group.id}?bloco=#{block.id}")
    assert has_element?(view, "#group-summary", "0:30:00")
    assert has_element?(view, "#group-source", "Editar original")
    assert has_element?(view, "#unknown-styles")
    view |> element("#unknown-styles") |> render_click()
    assert has_element?(view, "#style-#{a.id}")
    view |> form("#style-#{a.id}", %{style: "Nova MPB"}) |> render_submit()
    assert has_element?(view, "#group-styles", "Nova MPB")
    {:ok, _} = Sets.append(source, insert(:track, tag_title: "Segundo"))
    assert render(view) =~ "Segundo"
    {:ok, restored, _} = live(conn, ~p"/grupos/#{group.id}?bloco=#{block.id}")
    assert has_element?(restored, "#style-#{a.id} input[value='Nova MPB']")
    restored |> element("#prepare-session") |> render_click()
    [session] = GroupSessions.list(group.id)
    assert_redirect(restored, ~p"/discotecagem?set=#{session.id}")
  end

  test "the booth identifies each play, survives reload, and edits only the performance", %{
    conn: conn
  } do
    a = insert(:track, tag_title: "Volta", source_playlist: "youtube", status: :present)
    b = insert(:track, tag_title: "B", status: :present)
    {:ok, set} = Sets.create_filled("MPB", [a, b])
    {:ok, group} = SetGroups.create("Ensaio", :planner)
    for _ <- 1..2, do: SetGroups.link(group.id, set.id, 30, :planner)
    {:ok, session} = GroupSessions.start(group.id, :planner)

    [first, second, third, fourth] =
      GroupSessions.entries(session) |> Enum.map(&Track.playback_id(&1.track))

    path = ~p"/discotecagem?set=#{session.id}"
    {:ok, view, _} = live(conn, path)
    assert has_element?(view, "#session-origin", "Ensaio")
    assert has_element?(view, "#dj-queue-track-#{third}[data-block='2']", "Volta")

    for key <- [first, third] do
      assert has_element?(
               view,
               "#dj-library-track-#{a.id} button[aria-controls='dj-queue-track-#{key}']"
             )
    end

    render_click(view, "set_loop", %{"on" => false})
    render_click(view, "play_set", %{})
    src = "/audio/#{a.id}"
    assert_push_event(view, "dj_load", %{track: %{id: ^first, src: ^src}})
    assert_push_event(view, "dj_hint", %{track: %{id: ^second}})
    render_click(view, "deck_started", %{"track_id" => second, "deck" => "b"})
    assert_push_event(view, "dj_hint", %{track: %{id: ^third, src: ^src}})
    render_click(view, "load_deck", %{"deck" => "a", "track_id" => a.id})
    assert_push_event(view, "dj_load", %{autoplay: false, track: %{id: ^third, src: ^src}})
    render_click(view, "transition_started", %{"to_track_id" => third, "deck" => "a"})
    assert_push_event(view, "dj_hint", %{track: %{id: ^fourth}})
    assert has_element?(view, "#dj-queue-track-#{third}[aria-current=step]")

    render_click(view, "console_resync", %{
      "set_id" => session.id,
      "playing_track_id" => third,
      "deck" => "a",
      "decks" => %{"a" => third, "b" => fourth}
    })

    assert has_element?(view, "#dj-queue-track-#{third}[aria-current=step]")
    send(view.pid, {:markers_changed, a.id})
    assert_push_event(view, "dj_markers", %{track_id: ^first, opening: %{start_ms: 0}})
    assert_push_event(view, "dj_markers", %{track_id: ^third, opening: %{start_ms: 0}})
    send(view.pid, {:lyrics_changed, a.id})
    assert_push_event(view, "dj_lyrics", %{track_id: ^third})
    render_click(view, "queue_remove", %{"set_id" => session.id, "track_id" => third})
    assert has_element?(view, "#dj-queue-track-#{third}")
    render_click(view, "stop_all", %{})
    render_click(view, "queue_move", %{"set_id" => session.id, "track_id" => third, "to" => "4"})
    assert has_element?(view, "#dj-queue-track-#{third}[data-position='4']")
    render_click(view, "queue_remove", %{"set_id" => session.id, "track_id" => third})
    refute has_element?(view, "#dj-queue-track-#{third}")
    assert has_element?(view, "#dj-queue-track-#{first}")
    view |> element("#dj-queue-undo") |> render_click()
    view |> element("#copy-session") |> render_click()
    assert length(GroupSessions.list(group.id)) == 2
    {:ok, again, _} = live(conn, path)
    assert has_element?(again, "#dj-queue-track-#{third}[data-position='4']")
    assert Enum.map(Sets.tracks(set), & &1.id) == [a.id, b.id]
    assert SetGroups.plan(group.id).count == 4
  end
end
