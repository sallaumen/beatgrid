defmodule BeatgridWeb.SetRunningOrderTest do
  use BeatgridWeb.ConnCase, async: true

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.Sets

  test "both versions of the running order group incoming passages by their destination trio", %{
    conn: conn
  } do
    {:ok, set} = Sets.create("Dois trios no terreiro")

    [a, b, c, d] =
      for title <- ["Abertura", "Quentão", "Despedida", "Bis"] do
        track = insert(:track, tag_title: title)
        {:ok, _} = Sets.append_quiet(set, track)
        track
      end

    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")

    for {trio, tracks} <- [{1, [a, b, c]}, {2, [d]}], track <- tracks do
      assert has_element?(
               view,
               "#set-passage-choice optgroup[label='Trio #{trio}'] option[value='#{track.id}']"
             )

      assert has_element?(
               view,
               "#set-running-order [data-route-track='#{track.id}'][data-route-trio='#{trio}']"
             )
    end

    assert has_element?(
             view,
             "#set-passage-choice optgroup[label='Trio 2'] option",
             "3 → 4 · Despedida → Bis"
           )
  end

  test "copies with the same artist and title show their library paths in the index", %{
    conn: conn
  } do
    {:ok, set} = Sets.create("As duas gravações")

    for path <- ["Ao vivo/01.mp3", "Estúdio/01.mp3"] do
      track =
        insert(:track,
          tag_artist: "Marinês",
          tag_title: "Aquarela",
          rel_path: path,
          filename: "01.mp3"
        )

      {:ok, _} = Sets.append_quiet(set, track)
    end

    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    assert has_element?(view, "#set-running-order [data-route-track]", "Ao vivo/01.mp3")
    assert has_element?(view, "#set-running-order [data-route-track]", "Estúdio/01.mp3")
  end

  test "the running order names every track and only times boundaries with known preceding audio",
       %{conn: conn} do
    {:ok, set} = Sets.create("Roteiro da varanda")
    opening = insert(:track, tag_title: "Sanfona sentida", duration_ms: 185_000)
    middle = insert(:track, tag_title: "Forró no escuro", duration_ms: nil)
    ending = insert(:track, tag_title: "Feira de Mangaio", duration_ms: 96_000)
    for track <- [opening, middle, ending], do: Sets.append_quiet(set, track)
    {:ok, _} = Sets.connect(set, middle, %{"enabled" => true, "type" => "echo"})
    {:ok, _} = Sets.set_breather(set, middle, true)

    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")

    assert has_element?(
             view,
             "#set-running-order [data-route-track='#{opening.id}']",
             "Sanfona sentida"
           )

    assert has_element?(view, "#set-running-order [data-route-track='#{middle.id}']", "ECO")
    assert has_element?(view, "#set-running-order [data-route-track='#{middle.id}']", "Respiro")

    assert has_element?(
             view,
             "#set-running-order [data-route-track='#{middle.id}'] [data-route-time]",
             "3:05"
           )

    assert has_element?(
             view,
             "#set-running-order [data-route-track='#{ending.id}'] [data-route-time]",
             "—"
           )

    assert has_element?(
             view,
             "#set-running-order [data-route-track='#{ending.id}']",
             "Em sequência"
           )

    assert has_element?(
             view,
             "#set-passage-map [data-landmark='#{ending.id}']",
             "Feira de Mangaio"
           )
  end
end
