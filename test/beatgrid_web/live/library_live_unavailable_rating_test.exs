defmodule BeatgridWeb.LibraryLiveUnavailableRatingTest do
  # Not async: any rating saved by a concurrent test is broadcast on the shared
  # ratings topic and reloads this list, which drops the missing row and closes its
  # menu before the click (the server then ignores it, as for any closed menu).
  use BeatgridWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  alias Beatgrid.Library.Tracks

  test "rating a row whose track went missing keeps its score and says it is unavailable",
       %{conn: conn} do
    first = insert(:track, rating: 5)
    other = insert(:track, rating: 7)
    {:ok, view, _} = live(conn, ~p"/")
    view |> element("#library-row-trigger-#{first.id}") |> render_click()

    {:ok, _} = Tracks.update(first, %{status: :missing})
    render_click(view, "rate_track", %{"track_id" => first.id, "n" => "8"})

    assert Tracks.get(first.id).rating == 5
    refute has_element?(view, "#library-track-#{first.id}")
    assert render(view) =~ "Faixa indisponível"
    assert_push_event(view, "library-rating-focus", %{id: remaining})
    assert remaining == other.id
  end
end
