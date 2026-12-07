defmodule BeatgridWeb.SetPositionTest do
  use BeatgridWeb.ConnCase, async: true

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.Library.Tracks
  alias Beatgrid.Sets
  alias Beatgrid.Sets.RecSetQuery

  test "moving the fourth track to an exact middle position persists its new ordinal", %{
    conn: conn
  } do
    [a, b, c, d] = Enum.map(1..4, fn _ -> insert(:track) end)
    {:ok, set} = Sets.create_filled("Ordem", [a, b, c, d])
    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}")

    view |> element("#set-position-#{d.id}") |> render_click()
    assert has_element?(view, "#set-position-form input[min='1'][max='4'][value='4']")
    view |> form("#set-position-form", %{position: "2"}) |> render_submit()

    assert Enum.map(Sets.tracks(set), & &1.id) == [a.id, d.id, b.id, c.id]
    assert has_element?(view, "#set-track-#{d.id}[data-position='2']")
    refute has_element?(view, "#set-position-form")
  end

  test "rejects out-of-range or malformed destinations and cancels without changing the order", %{
    conn: conn
  } do
    [a, b] = Enum.map(1..2, fn _ -> insert(:track) end)
    {:ok, set} = Sets.create_filled("Duas", [a, b])
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    view |> element("#set-position-#{b.id}") |> render_click()

    for invalid <- ["0", "3", "2x", ""] do
      view |> form("#set-position-form", %{position: invalid}) |> render_submit()
      assert has_element?(view, "#set-position-error", "Informe uma posição de 1 a 2.")
      assert has_element?(view, "#set-position-input-#{b.id}[aria-invalid=true]")
    end

    view |> element("#set-position-cancel") |> render_click()
    refute has_element?(view, "#set-position-form")
    assert Enum.map(Sets.tracks(set), & &1.id) == [a.id, b.id]
  end

  test "a rejected move offers the current range when the set lost another track", %{conn: conn} do
    [a, b, c] = Enum.map(1..3, fn _ -> insert(:track) end)
    {:ok, set} = Sets.create_filled("Mudou", [a, b, c])
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    view |> element("#set-position-#{a.id}") |> render_click()

    # A library deletion can cascade the membership without sending a set tick.
    {:ok, _} = Tracks.delete(c)
    view |> form("#set-position-form", %{position: "3"}) |> render_submit()
    assert has_element?(view, "#set-position-error", "Informe uma posição de 1 a 2.")
    assert has_element?(view, "#set-position-input-#{a.id}[max='2']")
    refute has_element?(view, "#set-track-#{c.id}")
    assert Enum.map(Sets.tracks(set), & &1.id) == [a.id, b.id]
  end

  test "a stale submit cannot target another row or the previously open set", %{conn: conn} do
    [a, b] = Enum.map(1..2, fn _ -> insert(:track) end)
    {:ok, first} = Sets.create_filled("Primeiro", [a, b])
    {:ok, second} = Sets.create_filled("Segundo", [b, a])
    {:ok, view, _} = live(conn, ~p"/set/#{first.id}")
    view |> element("#set-position-#{a.id}") |> render_click()

    render_click(view, "save_position", %{
      "set_id" => first.id,
      "track" => b.id,
      "position" => "1"
    })

    view |> element("aside a[href='/set/#{second.id}']") |> render_click()
    assert_patch(view, ~p"/set/#{second.id}")
    refute has_element?(view, "#set-position-form")
    view |> element("#set-position-#{a.id}") |> render_click()

    render_click(view, "save_position", %{
      "set_id" => first.id,
      "track" => a.id,
      "position" => "1"
    })

    assert Enum.map(Sets.tracks(first), & &1.id) == [a.id, b.id]
    assert Enum.map(Sets.tracks(second), & &1.id) == [b.id, a.id]

    :ok = Sets.remove(second, a)
    send(view.pid, {:set_changed, second.id})
    refute has_element?(view, "#set-position-form")
    assert render(view) =~ "A faixa saiu deste set."

    render_click(view, "save_position", %{
      "set_id" => second.id,
      "track" => a.id,
      "position" => "1"
    })

    assert Enum.map(Sets.tracks(second), & &1.id) == [b.id]
  end

  test "after a cascade leaves a gap, the visible positions and range still refer to the remaining tracks",
       %{conn: conn} do
    [a, b, c, d] = Enum.map(1..4, fn _ -> insert(:track) end)
    {:ok, set} = Sets.create_filled("Com lacuna", [a, b, c, d])
    {:ok, _} = Tracks.delete(b)
    assert Enum.map(RecSetQuery.rows(set.id), & &1.position) == [1, 3, 4]

    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    assert has_element?(view, "#set-position-#{c.id}", "2")
    assert has_element?(view, "#set-track-#{d.id} button[phx-value-dir=bottom][disabled]")
    view |> element("#set-position-#{d.id}") |> render_click()
    assert has_element?(view, "#set-position-input-#{d.id}[max='3'][value='3']")
    view |> form("#set-position-form", %{position: "2"}) |> render_submit()
    assert Enum.map(Sets.tracks(set), & &1.id) == [a.id, d.id, c.id]
  end
end
