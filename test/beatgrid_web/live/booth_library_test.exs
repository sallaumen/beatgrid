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

  test "an inverted BPM interval can be repaired without losing the other criteria", %{conn: conn} do
    a = insert(:track, status: :present, norm_title: "xote", bpm_manual: 98.0, rating: 8)
    b = insert(:track, status: :present, norm_title: "xote", bpm_manual: 105.0, rating: 9)
    insert(:track, status: :present, norm_title: "xote", bpm_manual: 101.0, rating: 2)
    insert(:track, status: :present, norm_title: "baiao", bpm_manual: 102.0, rating: 8)
    {:ok, view, _} = live(conn, ~p"/discotecagem")

    render_click(element(view, "#dj-lib-direction"))

    view
    |> form("#dj-lib-search", %{
      q: "xote",
      bpm_min: 105,
      bpm_max: 98,
      sort: "bpm",
      rating_min: "8"
    })
    |> render_change()

    assert rows(view) == []
    assert has_element?(view, "#dj-lib-search-status", "O BPM mínimo é maior que o máximo.")
    assert has_element?(view, "#dj-lib-options [name=bpm_min][aria-invalid=true]")
    render_click(element(view, "#dj-lib-swap-bpm"))
    assert rows(view) == [b.id, a.id]
    refute has_element?(view, "#dj-lib-swap-bpm")
    refute has_element?(view, "#dj-lib-options [aria-invalid=true]")
    assert has_element?(view, "#dj-lib-options [name=bpm_min][value='98']")
    assert has_element?(view, "#dj-lib-options [name=bpm_max][value='105']")
    render_click(view, "swap_library_bpm", %{})
    assert rows(view) == [b.id, a.id]
  end

  test "recover from an empty filtered page while retaining the typed request", %{conn: conn} do
    track = insert(:track, status: :present, norm_title: "xote", rating: 4)
    insert(:track, status: :present, norm_title: "baiao", rating: 8)
    {:ok, view, _} = live(conn, ~p"/discotecagem")
    view |> form("#dj-lib-search", %{q: "xote", rating_min: "8"}) |> render_change()
    assert rows(view) == []

    assert has_element?(
             view,
             "#dj-lib-search-status",
             "Nenhuma faixa corresponde à busca e aos filtros."
           )

    render_click(element(view, "#dj-lib-relax"))
    assert rows(view) == [track.id]
    refute has_element?(view, "#dj-lib-relax")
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
