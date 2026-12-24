defmodule BeatgridWeb.LayoutsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  test "reconnection notices keep their horizontal flex layout when revealed" do
    document =
      render_component(&BeatgridWeb.Layouts.flash_group/1, flash: %{})
      |> LazyHTML.from_fragment()

    for {id, error_class} <- [
          {"client-error", "phx-client-error"},
          {"server-error", "phx-server-error"}
        ] do
      notice = LazyHTML.query(document, "##{id}")
      [commands] = LazyHTML.attribute(notice, "phx-disconnected")
      selector = ".#{error_class} ##{id}"

      assert [["show", %{"display" => "flex", "to" => ^selector}], ["remove_attr", _]] =
               Jason.decode!(commands)

      [class] = LazyHTML.attribute(notice, "class")
      assert "booth-notice" in String.split(class)

      [connected] = LazyHTML.attribute(notice, "phx-connected")

      assert [["hide", %{"blocking" => false, "time" => 100}], ["set_attr", _]] =
               Jason.decode!(connected)
    end

    # The booth shows this line only there: the engine needs no server to keep playing.
    assert document |> LazyHTML.query("#client-error .booth-offline-note") |> LazyHTML.text() =~
             "A música não para"
  end
end
