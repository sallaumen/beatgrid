defmodule BeatgridWeb.WhatsNewTest do
  # The guide checks the global player and quiet mode across windows.
  use BeatgridWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Beatgrid.Playback

  setup %{conn: conn} do
    Playback.clear_now_playing()
    on_exit(&Playback.clear_now_playing/0)
    {:ok, page, _} = live(conn, ~p"/importados")
    %{page: page, guide: find_live_child(page, "find-view")}
  end

  test "a closed guide with eight gestures can be reopened from the rail", %{
    page: page,
    guide: guide
  } do
    assert has_element?(page, "#guide-open[aria-controls=whats-new]", "O que mudou")
    assert has_element?(guide, "#whats-new[hidden][phx-hook=WhatsNew]")
    rows = guide |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#whats-new li kbd")
    assert Enum.count(rows) == 8
    assert has_element?(guide, "#whats-new a[href='/?view=mix']", "Mixagem")
    render_hook(guide, "guide_check", %{})
    assert_reply(guide, %{quiet: true})
  end

  test "another booth starting dismisses an open guide and refuses a late request", %{
    guide: guide
  } do
    Playback.activate_quiet_mode()

    try do
      assert_push_event(guide, "guide_hide", %{})
      render_hook(guide, "guide_check", %{})
      assert_reply(guide, %{quiet: false})
    after
      Playback.deactivate_quiet_mode()
    end
  end

  test "a single record outside a set also suppresses the guide", %{guide: guide} do
    Playback.set_now_playing(%{track_id: Ecto.UUID.generate(), set_id: nil})
    assert_push_event(guide, "guide_hide", %{})
    render_hook(guide, "guide_check", %{})
    assert_reply(guide, %{quiet: false})
  end
end
