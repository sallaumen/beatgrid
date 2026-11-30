defmodule BeatgridWeb.TrackLibraryNavigationTest do
  use BeatgridWeb.ConnCase, async: true, oban: true

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.Repo
  alias BeatgridWeb.LibraryNavigation

  setup do
    [first, second, last] =
      for i <- [9, 5, 2] do
        insert(:track,
          rating: i,
          genre_folder: "mpb",
          tag_title: "Track #{i}",
          analyzed_at: DateTime.utc_now(:second)
        )
      end

    insert(:track, rating: 7, genre_folder: "forro_roots")
    %{first: first, second: second, last: last, path: "/?dir=desc&genre_folder=mpb&sort=rating"}
  end

  test "adjacent tracks retain the mixing view on return", c do
    base = c.path <> "&view=mix"
    {:ok, first, _} = live(c.conn, sheet(c.first.id, base))

    {:ok, second, _} =
      first
      |> element("#track-library-next")
      |> render_click()
      |> follow_redirect(c.conn, sheet(c.second.id, base))

    assert has_element?(
             second,
             "#track-return[href='#{LibraryNavigation.focus_path(base, c.second.id)}']"
           )
  end

  test "steps within the sorted crate and returns to the newly inspected track", c do
    {:ok, first, _} = live(c.conn, sheet(c.first.id, c.path))
    refute has_element?(first, "#track-library-previous")
    assert has_element?(first, "#track-library-next[aria-label='Faixa seguinte na Biblioteca']")

    first |> element("#track-edit button[aria-label='Editar Título']") |> render_click()
    assert has_element?(first, "#track-edit-field-title")

    {:ok, middle, _} =
      first
      |> element("#track-library-next")
      |> render_click()
      |> follow_redirect(c.conn, sheet(c.second.id, c.path))

    assert has_element?(middle, "h1", c.second.tag_title)
    refute has_element?(middle, "#track-edit-field-title")
    assert has_element?(middle, "#track-library-previous[href='#{sheet(c.first.id, c.path)}']")
    assert has_element?(middle, "#track-library-next[href='#{sheet(c.last.id, c.path)}']")

    assert has_element?(
             middle,
             "#track-return[href='#{LibraryNavigation.focus_path(c.path, c.second.id)}']"
           )

    {:ok, last, _} =
      middle
      |> element("#track-library-next")
      |> render_click()
      |> follow_redirect(c.conn, sheet(c.last.id, c.path))

    assert has_element?(last, "#track-library-previous[href='#{sheet(c.second.id, c.path)}']")
    refute has_element?(last, "#track-library-next")

    assert has_element?(
             last,
             "#track-return[href='#{LibraryNavigation.focus_path(c.path, c.last.id)}']"
           )
  end

  test "direct and other task visits, detours, exclusions and singleton results have no sibling links",
       c do
    for path <- [
          ~p"/track/#{c.first.id}",
          ~p"/track/#{c.first.id}?from=review&aba=renames",
          ~p"/track/#{c.first.id}?library=#{LibraryNavigation.focus_path(c.path, c.last.id)}",
          ~p"/track/#{c.first.id}?library=https://example.org",
          sheet(c.first.id, "/?genre_folder=forro_roots"),
          sheet(c.first.id, "/?rating_min=9")
        ] do
      {:ok, view, _} = live(c.conn, path)
      refute has_element?(view, "#track-library-neighbors")
    end
  end

  test "editing a rating updates the adjacent tracks or removes the navigation when excluded",
       c do
    path = "/?dir=desc&genre_folder=mpb&rating_min=2&sort=rating"
    {:ok, view, _} = live(c.conn, sheet(c.second.id, path))
    assert has_element?(view, "#track-library-previous[href='#{sheet(c.first.id, path)}']")

    render_click(view, "set_rating", %{"n" => "10"})
    refute has_element?(view, "#track-library-previous")
    assert has_element?(view, "#track-library-next[href='#{sheet(c.first.id, path)}']")

    render_click(view, "set_rating", %{"n" => "1"})
    refute has_element?(view, "#track-library-neighbors")

    assert has_element?(
             view,
             "#track-return[href='#{LibraryNavigation.focus_path(path, c.second.id)}']"
           )
  end

  test "a refresh after the displayed track disappears returns to the filtered crate", c do
    {:ok, view, _} = live(c.conn, sheet(c.second.id, c.path))
    Repo.delete!(c.second)
    send(view.pid, {:analysis_tick})
    assert_redirect(view, LibraryNavigation.focus_path(c.path, c.second.id))
  end

  defp sheet(id, base), do: ~p"/track/#{id}?library=#{LibraryNavigation.focus_path(base, id)}"
end
