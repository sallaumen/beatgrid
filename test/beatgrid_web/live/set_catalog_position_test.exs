defmodule BeatgridWeb.SetCatalogPositionTest do
  use BeatgridWeb.ConnCase, async: true

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.Sets

  test "search finds the exact position of either recording as the set changes", %{conn: conn} do
    first = recording("Estúdio")
    second = recording("Ao vivo")
    {:ok, set} = Sets.create("Baile de domingo")
    {:ok, _} = Sets.append(set, first)
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")

    view |> element("#set-panel-toggle-search") |> render_click()
    view |> form("#track-search", q: "reboco") |> render_change()

    assert_location(view, first, 1)
    append = "#set-search-#{second.id} button[phx-click=append]"
    view |> element(append) |> render_click()
    assert_location(view, second, 2)
    refute has_element?(view, append)

    :ok = Sets.move(set, second, :top)
    assert_location(view, second, 1)
    assert_location(view, first, 2)

    :ok = Sets.remove(set, second)
    assert has_element?(view, append)
    assert_location(view, first, 1)
    assert has_element?(view, "#track-search-input[value=reboco]")
  end

  defp recording(folder) do
    insert(:track,
      status: :present,
      tag_artist: "Dominguinhos",
      tag_title: "Sala de reboco",
      norm_title: "sala de reboco",
      rel_path: "#{folder}/Sala de reboco.mp3"
    )
  end

  defp assert_location(view, track, position) do
    target = "set-position-#{track.id}"
    selector = "#set-search-#{track.id} button[aria-controls='#{target}']"
    assert has_element?(view, selector, "Ver no set")
    assert has_element?(view, selector, Integer.to_string(position))
    assert has_element?(view, "#{selector}[aria-label*='#{track.rel_path}']")
    assert has_element?(view, "##{target}", Integer.to_string(position))
  end
end
