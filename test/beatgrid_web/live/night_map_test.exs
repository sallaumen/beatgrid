defmodule BeatgridWeb.NightMapTest do
  use BeatgridWeb.ConnCase, async: false

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.{GroupSessions, SetGroups, Sets}
  alias Beatgrid.Library.Track

  defp song(title, bpm, cues \\ []) do
    insert(:track,
      status: :present,
      tag_title: title,
      tag_artist: "Trio",
      duration_ms: 200_000,
      bpm_manual: bpm,
      camelot_manual: "8A",
      cue_points: cues
    )
  end

  defp row(track), do: "#dj-queue-track-#{Track.playback_id(track)}"

  test "reading is opt-in, uses both cues and follows a moved neighbour", %{conn: conn} do
    a = song("Primeira", 100.0, [%{"type" => "outro", "ms" => 150_000}])
    b = song("Segunda", 130.0, [%{"type" => "intro", "ms" => 7_500}])
    c = song("Terceira", 104.0)
    {:ok, set} = Sets.create_filled("Baile", [a, b, c])
    {:ok, _} = Sets.connect(set, b, %{"type" => "cut", "breather" => false})
    {:ok, _} = Sets.connect(set, c, %{"type" => "cut", "breather" => true})
    {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{set.id}")

    render_async(view)
    assert has_element?(view, "#{row(a)}[data-ms='200000'][data-key='8A'][data-levels]")

    assert has_element?(
             view,
             "#{row(b)}[data-title='Segunda'][data-artist='Trio'][data-bpm='130.0']"
           )

    refute has_element?(view, "#dj-queue-list [data-jump]")

    render_hook(view, "night_read", %{"set_id" => set.id})
    render_async(view)
    assert has_element?(view, "#dj-queue-list[data-night-ready=true]")
    assert has_element?(view, "#{row(a)}[data-ms='150000']")

    assert has_element?(
             view,
             "#{row(b)}[data-ms='192500'][data-in-ms='7500'][data-jump='30.0'][data-relation=same]"
           )

    assert has_element?(view, "#{row(c)}[data-breather=true][data-rest-ms='3000']")
    refute has_element?(view, "#{row(c)}[data-jump]")

    render_hook(view, "queue_move", %{"set_id" => set.id, "track_id" => c.id, "to" => "2"})
    render_async(view)
    assert has_element?(view, "#{row(a)}[data-ms='200000']")
    assert has_element?(view, "#{row(b)}[data-jump='26.0']")
    refute_push_event(view, "dj_load", _)
    refute_push_event(view, "dj_stop", _)
  end

  test "a closed or stale request cannot publish timings into a different set", %{conn: conn} do
    a = song("A", 100.0)
    b = song("B", 130.0)
    {:ok, first} = Sets.create_filled("Um", [a, b])
    {:ok, second} = Sets.create_filled("Dois", [b, a])
    {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{first.id}")

    render_hook(view, "night_read", %{})
    render_change(view, "select_set", %{"set_id" => second.id})
    render_async(view)
    assert has_element?(view, "#{row(a)}[data-jump='-30.0']")
    refute has_element?(view, "#{row(b)}[data-jump]")

    render_hook(view, "night_read", %{"open" => false})
    render_hook(view, "night_read", %{"set_id" => first.id})
    render_async(view)
    refute has_element?(view, "#dj-queue-list[data-night-ready=true]")
    refute has_element?(view, "#dj-queue-list [data-jump]")
  end

  test "a missing file has no waveform and an unknown duration stays unknown", %{conn: conn} do
    missing = insert(:track, integrity_status: :missing_file, duration_ms: nil)
    {:ok, set} = Sets.create_filled("Baile", [missing])
    {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{set.id}")
    render_hook(view, "night_read", %{})
    render_async(view)
    assert has_element?(view, "#{row(missing)}[data-blocked=true]")
    refute has_element?(view, "#{row(missing)}[data-levels]")
    refute has_element?(view, "#{row(missing)}[data-ms]")
  end

  test "two appearances of the same recording keep their own incoming passage", %{conn: conn} do
    {:ok, set} = Sets.create_filled("Dois", [song("A", 100.0), song("B", 130.0)])
    {:ok, group} = SetGroups.create("Noite", :planner)
    for _ <- 1..2, do: SetGroups.link(group.id, set.id, 30, :planner)
    {:ok, session} = GroupSessions.start(group.id, :booth)
    [first, second, repeated, last] = entries = GroupSessions.entries(session)
    {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{session.id}")
    render_hook(view, "night_read", %{})
    render_async(view)
    refute has_element?(view, "#{row(first.track)}[data-jump]")
    assert has_element?(view, "#{row(repeated.track)}[data-jump='-30.0']")

    ids = fn rows -> Enum.map(rows, &Track.playback_id(&1.track)) end
    current = Track.playback_id(second.track)
    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => current})

    move = %{
      "set_id" => session.id,
      "anchor" => current,
      "order" => ids.(entries),
      "track_id" => Track.playback_id(first.track),
      "to" => "2"
    }

    render_hook(view, "night_move", Map.put(move, "anchor", nil))
    assert ids.(GroupSessions.entries(session)) == ids.(entries)
    render_hook(view, "night_move", move)
    assert ids.(GroupSessions.entries(session)) == ids.([second, first, repeated, last])
    render_hook(view, "night_move", %{move | "to" => "4"})
    assert ids.(GroupSessions.entries(session)) == ids.([second, first, repeated, last])
  end
end
