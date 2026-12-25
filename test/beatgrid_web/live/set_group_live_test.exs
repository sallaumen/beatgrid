defmodule BeatgridWeb.SetGroupLiveTest do
  use BeatgridWeb.ConnCase, async: false
  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.{GroupSessions, SetGroups, Sets}
  alias Beatgrid.Library.Track

  test "a saved queue shows its first divergence without touching the decks or the queue", %{
    conn: conn
  } do
    a = insert(:track, tag_title: "Feira")
    b = insert(:track, tag_title: "Fogueira")
    {:ok, first} = Sets.create_filled("Abertura", [a])
    {:ok, last} = Sets.create_filled("Volta", [b, a])
    {:ok, group} = SetGroups.create("Baile", :planner)
    for set <- [first, last], do: SetGroups.link(group.id, set.id, nil, :planner)
    [_, right] = SetGroups.plan(group.id).blocks
    {:ok, session} = GroupSessions.start(group.id, :planner)

    {:ok, view, _} = live(conn, ~p"/grupos/#{group.id}")
    view |> element("#group-saved") |> render_click()
    compare = "#compare-#{session.id}"
    view |> element(compare) |> render_click()
    assert has_element?(view, "#queue-comparison", "Mesmas faixas na mesma ordem")
    Sets.broadcast_set_changed(session.id)
    refute has_element?(view, "#queue-comparison")
    view |> element(compare) |> render_click()
    assert has_element?(view, "#queue-comparison", "Mesmas faixas na mesma ordem")
    {:ok, _} = SetGroups.move(group.id, right.id, 1, :planner)
    refute has_element?(view, "#queue-comparison")
    view |> element("#group-repeats") |> render_click()
    assert has_element?(view, "#repeat-breakdown", "ordem atual")
    assert has_element?(view, "#repeat-breakdown li", "Em seguida")
    view |> element(compare) |> render_click()
    assert has_element?(view, "#queue-comparison", "Primeira diferença na faixa 1")
    assert has_element?(view, "#queue-comparison [data-saved]", "Feira")
    assert has_element?(view, "#queue-comparison [data-planned]", "Fogueira")
    assert Enum.map(GroupSessions.entries(session), & &1.track.id) == [a.id, b.id, a.id]
    view |> element(compare) |> render_click()
    refute has_element?(view, "#queue-comparison")
  end

  test "the planner locates both ends of a repeat and refreshes when the order changes", %{
    conn: conn
  } do
    a = insert(:track, tag_title: "Volta", duration_ms: 130_000)
    b = insert(:track, tag_title: "Volta", duration_ms: 180_000)
    {:ok, first} = Sets.create_filled("Início", [a, b])
    {:ok, last} = Sets.create_filled("Fim", [a])
    {:ok, group} = SetGroups.create("Baile", :planner)
    for set <- [first, last], do: SetGroups.link(group.id, set.id, nil, :planner)
    [left, right] = SetGroups.plan(group.id).blocks
    {:ok, view, _} = live(conn, ~p"/grupos/#{group.id}?bloco=#{right.id}")
    view |> element("#group-repeats") |> render_click()
    assert has_element?(view, "#repeat-breakdown li", "1 faixa entre elas")
    assert has_element?(view, "#repeat-breakdown li", "0:03:00")

    for block <- [left, right] do
      path = ~p"/set/#{block.set_id}?#{%{grupo: group.id, bloco: block.id, faixa: a.id}}"
      assert has_element?(view, ~s|#repeat-breakdown a[href="#{path}"]|)
    end

    {:ok, _} = SetGroups.move(group.id, right.id, 1, :planner)
    assert has_element?(view, "#repeat-breakdown li", "Em seguida")
    view |> element("#repeats-back") |> render_click()
    assert has_element?(view, "#detail-#{right.id}")
    assert GroupSessions.list(group.id) == []
  end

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
    view |> element("#show-styles") |> render_click()
    assert has_element?(view, "#style-breakdown", "Nova MPB")
    assert has_element?(view, "#style-breakdown", "100%")
    view |> element("#styles-back") |> render_click()
    {:ok, _} = Sets.append(source, insert(:track, tag_title: "Segundo"))
    assert render(view) =~ "Segundo"
    {:ok, restored, _} = live(conn, ~p"/grupos/#{group.id}?bloco=#{block.id}")
    assert has_element?(restored, "#style-#{a.id} input[value='Nova MPB']")
    restored |> element("#prepare-session") |> render_click()
    [session] = GroupSessions.list(group.id)
    assert_redirect(restored, ~p"/discotecagem?set=#{session.id}")
  end

  test "removing another block keeps the selected one and a live planner sees saved versions", %{
    conn: conn
  } do
    {:ok, source} = Sets.create_filled("Sala", [insert(:track)])
    {:ok, group} = SetGroups.create("Quinta", :planner)
    for _ <- 1..3, do: SetGroups.link(group.id, source.id, nil, :planner)
    [head, _, tail] = SetGroups.plan(group.id).blocks
    {:ok, planner, _} = live(conn, ~p"/grupos/#{group.id}?bloco=#{tail.id}")
    planner |> element("#block-#{head.id} [phx-click=unlink]") |> render_click()
    assert has_element?(planner, "#detail-#{tail.id}")
    {:ok, session} = GroupSessions.start(group.id, :planner)
    assert has_element?(planner, "#group-saved", "1")
    planner |> element("#group-saved") |> render_click()
    assert has_element?(planner, "#saved-queues a[href='/discotecagem?set=#{session.id}']")
    {:ok, saved} = GroupSessions.copy(session, :booth)
    assert has_element?(planner, "#saved-queues a[href='/discotecagem?set=#{saved.id}']")
    assert has_element?(planner, "#saved-queues time[datetime]")
    planner |> element("#group-order") |> render_click()
    assert has_element?(planner, "#detail-#{tail.id}")
  end

  test "swap and its empty-search removal address just the chosen occurrence", %{conn: conn} do
    song = insert(:track, tag_title: "Só no baile", bpm_manual: nil)
    {:ok, source} = Sets.create_filled("Bis", [song])
    {:ok, group} = SetGroups.create("Domingo", :planner)
    for _ <- 1..2, do: SetGroups.link(group.id, source.id, nil, :planner)
    {:ok, session} = GroupSessions.start(group.id, :planner)
    [first, second] = GroupSessions.entries(session) |> Enum.map(&Track.playback_id(&1.track))
    {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{session.id}")
    view |> element("#dj-queue-track-#{second} [data-swap]") |> render_click()
    assert has_element?(view, "#dj-queue-track-#{first} [data-swap][aria-pressed=false]")
    assert has_element?(view, "#dj-queue-track-#{second} [data-swap][aria-pressed=true]")
    view |> element("#dj-swap button", "Tirar da fila") |> render_click()
    assert [^first] = GroupSessions.entries(session) |> Enum.map(&Track.playback_id(&1.track))
    view |> element("#dj-queue-track-#{first} [phx-click=queue_remove]") |> render_click()
    assert has_element?(view, "#dj-queue-panel", "Fila vazia")
    view |> element("#dj-queue-undo") |> render_click()
    assert has_element?(view, "#dj-queue-track-#{first}")
    assert SetGroups.plan(group.id).count == 2
  end

  test "a delayed Undo checks each occurrence even when the recordings are identical", %{
    conn: conn
  } do
    a = insert(:track, tag_title: "Volta", status: :present)
    b = insert(:track, tag_title: "B", status: :present)
    {:ok, set} = Sets.create_filled("MPB", [a, b])
    {:ok, group} = SetGroups.create("Ensaio", :planner)
    SetGroups.link(group.id, set.id, 30, :planner)
    {:ok, session} = GroupSessions.start(group.id, :planner)
    {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{session.id}")
    order = fn -> Enum.map(GroupSessions.entries(session), &Track.playback_id(&1.track)) end
    [first, second] = order.()

    render_hook(view, "queue_add", %{
      "set_id" => session.id,
      "track_id" => a.id,
      "at" => "next",
      "quiet" => true,
      "order" => [first, second]
    })

    [request, ^first, ^second] = order.()
    assert_reply view, %{id: ^request, position: 1}

    # A second arrival card still sees the two original occurrences.
    render_hook(view, "queue_add", %{
      "set_id" => session.id,
      "track_id" => a.id,
      "at" => "next",
      "quiet" => true,
      "order" => [first, second]
    })

    assert order.() == [request, first, second]
    assert_reply view, %{error: "A fila mudou. Confira a ordem."}

    undo = %{"set_id" => session.id, "track_id" => request, "order" => order.()}

    {:ok, _} = GroupSessions.move(session, request, 2, :booth)
    render_hook(view, "queue_remove", undo)
    assert order.() == [first, request, second]
    assert has_element?(view, "#dj-queue-track-#{request}[data-position='2']")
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
    assert has_element?(view, "#session-block-jump option[value='#{first}']", "01 · MPB")
    assert has_element?(view, "#session-block-jump option[value='#{third}']", "02 · MPB")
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
    assert has_element?(view, "#session-block-jump option[value='#{fourth}']", "02 · MPB")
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
