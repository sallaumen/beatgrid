defmodule BeatgridWeb.BoothLibraryTest do
  use BeatgridWeb.ConnCase, async: false

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  test "paging has a stable order, a bounded scroll window and rejects stale events", %{
    conn: conn
  } do
    ids =
      for _ <- 1..204,
          do: insert(:track, status: :present, norm_artist: "trio", norm_title: "xote").id

    ids = Enum.sort(ids)
    {:ok, view, _} = live(conn, ~p"/discotecagem")
    assert has_element?(view, "#dj-lib-next")
    assert rows(view) == Enum.take(ids, 50)

    for revision <- 1..4 do
      scroll(view, "down", revision)
      assert rows(view) == Enum.slice(ids, (max(0, revision - 2) * 50)..((revision + 1) * 50 - 1))
    end

    scroll(view, "up", 5)
    assert rows(view) == Enum.slice(ids, 50, 150)
    render_click(element(view, "#dj-lib-prev"))
    assert rows(view) == Enum.take(ids, 50)
    render_click(element(view, "#dj-lib-next"))
    assert rows(view) == Enum.slice(ids, 50, 50)
    render_change(view, "search_library", %{"q" => "missing-result"})
    scroll(view, "down", 8)
    refute has_element?(view, "#dj-lib-list li")
    render_click(element(view, "#dj-lib-clear"))
    assert rows(view) == Enum.take(ids, 50)
    scroll(view, "down", 8)
    assert rows(view) == Enum.take(ids, 50)
  end

  test "manual tempo wins, combined filters survive text clearing, and reset restores order", %{
    conn: conn
  } do
    a =
      insert(:track,
        status: :present,
        tag_title: "Feira",
        norm_artist: "a",
        rating: 8,
        bpm_manual: 98.0,
        bpm_detected: 124.0,
        camelot_manual: "8A"
      )

    b =
      insert(:track,
        status: :present,
        tag_title: "Rua",
        norm_artist: "b",
        rating: 9,
        bpm_manual: 104.0,
        camelot_manual: "8A"
      )

    c = insert(:track, status: :present, norm_artist: "c", bpm_manual: 99.0, rating: 4)
    {:ok, view, _} = live(conn, ~p"/discotecagem")

    view
    |> form("#dj-lib-search", %{
      sort: "bpm",
      bpm_min: 95,
      bpm_max: 110,
      rating_min: "8",
      camelot: "8A"
    })
    |> render_change()

    assert rows(view) == [a.id, b.id]
    render_click(element(view, "#dj-lib-direction"))
    assert rows(view) == [b.id, a.id]
    view |> form("#dj-lib-search", %{q: "Feira"}) |> render_change()
    assert rows(view) == [a.id]
    render_click(element(view, "#dj-lib-clear"))
    assert rows(view) == [b.id, a.id]
    render_click(element(view, "#dj-lib-reset"))
    assert rows(view) == [b.id, c.id, a.id]

    render_change(view, "search_library", %{
      "q" => "",
      "sort" => "unsafe",
      "rating_min" => %{},
      "bpm_min" => "-1"
    })

    assert rows(view) == [c.id, b.id, a.id]
  end

  test "duration lists short recordings first and unknown lengths last in both directions", %{
    conn: conn
  } do
    missing = insert(:track, status: :present, duration_ms: nil)
    zero = insert(:track, status: :present, duration_ms: 0)
    long = insert(:track, status: :present, duration_ms: 613_100)
    tied = for _ <- 1..50, do: insert(:track, status: :present, duration_ms: 118_000).id
    ties = Enum.sort(tied)
    unknown = Enum.sort([missing.id, zero.id])
    {:ok, view, _} = live(conn, ~p"/discotecagem")
    view |> form("#dj-lib-search", %{sort: "duration"}) |> render_change()
    assert rows(view) == ties
    render_click(element(view, "#dj-lib-next"))
    assert rows(view) == [long.id | unknown]
    render_click(element(view, "#dj-lib-direction"))
    assert rows(view) == [long.id | Enum.take(ties, 49)]
    render_click(element(view, "#dj-lib-next"))
    assert rows(view) == [List.last(ties) | unknown]
  end

  defp scroll(view, action, revision),
    do:
      render_hook(view, "library_page", %{"action" => action, "revision" => to_string(revision)})

  defp rows(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#dj-lib-list li")
    |> LazyHTML.attribute("data-track-id")
  end
end
