defmodule BeatgridWeb.RehearsalTransportTest do
  use BeatgridWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  test "keyboard users reach the restart control immediately after listening", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    assert has_element?(
             view,
             "#dj-rehearse-dialog [data-listen] + button[data-replay-final][hidden][disabled]",
             "Ouvir do início no fone"
           )
  end
end
