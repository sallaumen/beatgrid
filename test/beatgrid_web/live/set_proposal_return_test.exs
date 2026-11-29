defmodule BeatgridWeb.SetProposalReturnTest do
  use BeatgridWeb.ConnCase, async: true, oban: true

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.Sets
  alias BeatgridWeb.LibraryNavigation

  test "a proposal returns to the original library sheet after selecting and reopening a set", %{
    conn: conn
  } do
    track = insert(:track, analyzed_at: DateTime.utc_now(:second))
    {:ok, set} = Sets.create("Teste de montagem")
    library = LibraryNavigation.focus_path("/?bpm_min=80&dir=desc&sort=bpm", track.id)
    sheet = ~p"/track/#{track.id}?library=#{library}"
    {:ok, detail, _} = live(conn, sheet)

    {:ok, picker, _} =
      detail |> element("#track-use-in-set") |> render_click() |> follow_redirect(conn)

    assert has_element?(picker, "#set-proposed-track a[href='#{sheet}']", "Voltar à ficha")
    picker |> form("#compact-set-picker", %{"set_id" => set.id}) |> render_change()
    reopened = assert_patch(picker)
    {:ok, reopened, _} = live(conn, reopened)

    {:ok, returned, _} =
      reopened
      |> element("#set-proposed-track a", "Voltar à ficha")
      |> render_click()
      |> follow_redirect(conn, sheet)

    assert has_element?(returned, "#track-return[href='#{library}']")
    assert Sets.entries(set) == []
  end

  test "choosing a set preserves the explicit section and cancelling drops the proposal", %{
    conn: conn
  } do
    track = insert(:track, analyzed_at: DateTime.utc_now(:second))
    {:ok, set} = Sets.create("Secções")
    origin = %{"from" => "review", "aba" => "auditoria"}
    query = Map.merge(origin, %{"section" => "track-curation", "track_id" => track.id})
    {:ok, picker, _} = live(conn, ~p"/set?#{query}")
    picker |> form("#compact-set-picker", %{"set_id" => set.id}) |> render_change()
    assert_patch(picker, ~p"/set/#{set.id}?#{query}")
    sheet = ~p"/track/#{track.id}?#{origin}" <> "#track-curation"
    assert has_element?(picker, "#set-proposed-track a[href='#{sheet}']", "Voltar à ficha")
    picker |> element("#set-proposed-track a", "Cancelar escolha") |> render_click()
    assert_patch(picker, ~p"/set/#{set.id}")
    refute has_element?(picker, "#set-proposed-track")
    assert Sets.entries(set) == []
  end

  test "an unrecognized source or section never becomes a proposal return destination", %{
    conn: conn
  } do
    track = insert(:track, analyzed_at: DateTime.utc_now(:second))
    {:ok, set} = Sets.create("Destino")

    query = %{
      "track_id" => track.id,
      "library" => "//example.org",
      "section" => "other-panel",
      "next" => "nested"
    }

    {:ok, picker, _} = live(conn, ~p"/set/#{set.id}?#{query}")
    sheet = ~p"/track/#{track.id}?set_id=#{set.id}"
    assert has_element?(picker, "#set-proposed-track a[href='#{sheet}']", "Voltar à ficha")
    assert has_element?(picker, "#set-list-scroll a[href='/set/#{set.id}?track_id=#{track.id}']")
  end

  test "a proposal from a set member keeps its source when another set is chosen", %{conn: conn} do
    track = insert(:track, analyzed_at: DateTime.utc_now(:second))
    {:ok, source} = Sets.create_filled("Primeiro baile", [track])
    {:ok, target} = Sets.create("Outro baile")
    sheet = ~p"/track/#{track.id}?set_id=#{source.id}"
    {:ok, detail, _} = live(conn, sheet)

    {:ok, picker, _} =
      detail
      |> element("#track-use-in-set", "Usar em outro set")
      |> render_click()
      |> follow_redirect(conn)

    picker |> form("#compact-set-picker", %{"set_id" => target.id}) |> render_change()
    {:ok, picker, _} = live(conn, assert_patch(picker))
    assert has_element?(picker, "#set-proposed-track a[href='#{sheet}']", "Voltar à ficha")
    assert Sets.entries(target) == []
  end

  test "a bookmarked sheet keeps its library return while a legacy proposal keeps the chosen set",
       %{conn: conn} do
    track = insert(:track, analyzed_at: DateTime.utc_now(:second))
    {:ok, target} = Sets.create("Destino")
    sheet = ~p"/track/#{track.id}"
    {:ok, detail, _} = live(conn, sheet)

    {:ok, picker, _} =
      detail |> element("#track-use-in-set") |> render_click() |> follow_redirect(conn)

    picker |> form("#compact-set-picker", %{"set_id" => target.id}) |> render_change()
    {:ok, picker, _} = live(conn, assert_patch(picker))

    {:ok, returned, _} =
      picker
      |> element("#set-proposed-track a", "Voltar à ficha")
      |> render_click()
      |> follow_redirect(conn, sheet)

    assert has_element?(returned, "#track-return[href='/']", "Biblioteca")

    {:ok, legacy, _} = live(conn, ~p"/set/#{target.id}?track_id=#{track.id}")

    assert has_element?(
             legacy,
             "#set-proposed-track a[href='#{sheet}?set_id=#{target.id}']",
             "Voltar à ficha"
           )
  end
end
