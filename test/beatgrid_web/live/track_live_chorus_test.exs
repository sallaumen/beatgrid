defmodule BeatgridWeb.TrackLiveChorusTest do
  use BeatgridWeb.ConnCase, async: true
  import Beatgrid.Factory
  import Phoenix.LiveViewTest
  alias Beatgrid.Library.Tracks

  test "previews the lead-in and saves a heard chorus rather than the middle of a section", %{
    conn: conn
  } do
    original = %{"type" => "cue", "source" => "auto", "ms" => 42_000}
    track = insert(:track, duration_ms: 100_000, cue_points: [original])
    {:ok, view, _} = live(conn, ~p"/track/#{track.id}")

    view |> form("#chorus-select", candidate: "42000") |> render_change()
    view |> form("#chorus-time", position: "0:37,250") |> render_change()

    cmd =
      render(view)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#chorus-listen")
      |> LazyHTML.attribute("phx-click")
      |> hd()
      |> Jason.decode!()

    assert [["dispatch", %{"detail" => %{"at_ms" => 33_250}}]] = cmd
    assert Tracks.get(track.id).cue_points == [original]
    view |> form("#chorus-time", position: "0:37,250") |> render_submit()

    assert [%{"ms" => 37_250, "source" => "manual", "role" => "chorus"}] =
             Tracks.get(track.id).cue_points

    assert has_element?(view, "#chorus-review [role=status]", "Refrão confirmado")
  end

  test "rejects invalid clock values without replacing the current marker", %{conn: conn} do
    track = insert(:track, duration_ms: 20_000)
    {:ok, view, _} = live(conn, ~p"/track/#{track.id}")
    view |> form("#chorus-time", position: "2:88") |> render_submit()
    assert has_element?(view, "#chorus-review [role=status]", "minutos")
    assert Tracks.get(track.id).cue_points == []
  end
end
