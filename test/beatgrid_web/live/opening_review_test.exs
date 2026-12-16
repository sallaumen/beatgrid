defmodule BeatgridWeb.OpeningReviewTest do
  use BeatgridWeb.ConnCase, async: true, oban: true
  import Phoenix.LiveViewTest
  import Beatgrid.Factory
  alias Beatgrid.Library.{MusicalOpening, Tracks}
  alias Beatgrid.Markers.OpeningReview
  alias Beatgrid.Sets.EntryCue

  test "compare, accept, restore, reject and adjust a suggestion without moving the source", %{
    conn: conn
  } do
    track =
      insert(:track,
        source_playlist: "youtube",
        duration_ms: 80_000,
        content_sha256: "take",
        analyzed_at: ~U[2026-01-01 00:00:00Z]
      )

    cue = MusicalOpening.marker(track, %{"ms" => 7600, "reason" => "change"}, [])
    {:ok, _} = Tracks.replace_auto_markers(track, [cue])
    {:ok, view, _} = live(conn, ~p"/track/#{track.id}")
    assert has_element?(view, "#opening-review", "Conferir")
    view |> element("#opening-original") |> render_click()
    assert_push_event(view, "track:audition", %{at_ms: 0})
    view |> element("#opening-listen") |> render_click()
    assert_push_event(view, "track:audition", %{at_ms: 7600})
    view |> element("#opening-accept") |> render_click()
    assert EntryCue.opening_ms(Tracks.get(track.id)) == 7600
    {:ok, view, _} = live(conn, ~p"/track/#{track.id}")
    view |> element("#opening-reset") |> render_click()
    assert Tracks.get(track.id).cue_points == [cue]
    view |> element("#opening-reject") |> render_click()
    assert %{confidence: :manual, start_ms: 0} = EntryCue.opening_info(Tracks.get(track.id))
    view |> form("#opening-adjust", %{"seconds" => "7,35"}) |> render_submit()
    assert EntryCue.opening_ms(Tracks.get(track.id)) == 7350
    view |> form("#opening-adjust", %{"seconds" => "80"}) |> render_submit()
    assert EntryCue.opening_ms(Tracks.get(track.id)) == 7350
    assert has_element?(view, "#track-marker-error")
  end

  test "track ruler distinguishes actual silence, review, manual and restored start", %{
    conn: conn
  } do
    track =
      insert(:track, source_playlist: "youtube", duration_ms: 40_000, content_sha256: "take")

    point = %{"ms" => 8000, "reason" => "change", "silence_ms" => 2000}
    {:ok, _} = Tracks.replace_auto_markers(track, [MusicalOpening.marker(track, point, [])])
    {:ok, view, _} = live(conn, ~p"/track/#{track.id}")
    assert has_element?(view, "#opening-review", "Pula 2,0 s")
    assert has_element?(view, "#track-opening-region[data-start-ms='2000']")
    assert has_element?(view, "#track-opening-review[data-ms='8000']")
    view |> element("#opening-auto") |> render_click()
    assert_push_event(view, "track:audition", %{at_ms: 2000})
    view |> element("#opening-listen") |> render_click()
    assert_push_event(view, "track:audition", %{at_ms: 8000})
    view |> element("#opening-reject") |> render_click()
    refute has_element?(view, "#track-opening-region")
    refute has_element?(view, "#track-opening-review")
    view |> element("#opening-reset") |> render_click()
    assert has_element?(view, "#track-opening-region[data-start-ms='2000']")
    assert has_element?(view, "#track-opening-review[data-ms='8000']")
  end

  test "a stale choice cannot replace another DJ edit and resetting retains fresh evidence" do
    track =
      insert(:track, source_playlist: "youtube", duration_ms: 40_000, content_sha256: "take")

    cue = MusicalOpening.marker(track, %{"ms" => 4000, "reason" => "change"}, [])
    {:ok, first} = Tracks.replace_auto_markers(track, [cue])
    key = OpeningReview.key(first)
    assert {:ok, chosen} = OpeningReview.save(first, key, :accept, origin: :user)
    assert {:error, _} = OpeningReview.save(first, key, 0, origin: :user)
    assert {:ok, fresh} = Tracks.replace_auto_markers(chosen, [cue])

    assert {:ok, reset} =
             OpeningReview.save(fresh, OpeningReview.key(fresh), :reset, origin: :user)

    assert reset.cue_points == [cue]
    assert {:ok, edited} = Tracks.add_marker(reset, 3200, "Entrada do DJ", "intro")
    assert {:error, _} = OpeningReview.save(edited, OpeningReview.key(edited), 0, origin: :user)
    assert EntryCue.opening_ms(Tracks.get(track.id)) == 3200
  end
end
