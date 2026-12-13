defmodule BeatgridWeb.DiscotecagemFxProfileTest do
  use BeatgridWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Beatgrid.{Sets, Settings}

  setup do
    on_exit(&Settings.invalidate/0)
    {:ok, set} = Sets.create("Baile")
    %{set: set}
  end

  test "explicit save and clear survive a remount without reloading the deck", %{
    conn: conn,
    set: set
  } do
    {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{set.id}")
    assert_profile(view, set.id, "")
    render_hook(view, "save_fx_profile", %{"set_id" => set.id, "profile" => "roots"})
    assert_reply view, %{ok: true}
    assert_profile(view, set.id, "roots")
    refute_push_event view, "dj_load", _, 0

    {:ok, remount, _} = live(conn, ~p"/discotecagem?set=#{set.id}")
    assert_profile(remount, set.id, "roots")
    render_hook(remount, "save_fx_profile", %{"set_id" => set.id, "profile" => ""})
    assert_reply remount, %{ok: true}
    assert_profile(remount, set.id, "")
    assert is_nil(Sets.fx_profile(set))
  end

  test "a stale or malformed request cannot edit either set", %{conn: conn, set: set} do
    {:ok, other} = Sets.create("Outra festa")
    {:ok, _} = Sets.set_fx_profile(set, "voice", :booth)
    {:ok, view, _} = live(conn, ~p"/discotecagem")
    assert_profile(view, "", "")
    render_hook(view, "save_fx_profile", %{"set_id" => set.id, "profile" => "space"})
    assert_reply view, %{ok: false}

    render_hook(view, "console_resync", %{"set_id" => set.id})
    assert_profile(view, set.id, "voice")
    render_change(view, "select_set", %{"set_id" => other.id})
    assert_profile(view, other.id, "")
    render_hook(view, "save_fx_profile", %{"set_id" => set.id, "profile" => "space"})
    assert_reply view, %{ok: false}
    render_change(view, "select_set", %{"set_id" => set.id})

    for profile <- ["unknown", nil, %{"id" => "roots"}] do
      render_hook(view, "save_fx_profile", %{"set_id" => set.id, "profile" => profile})
      assert_reply view, %{ok: false}
    end

    assert_profile(view, set.id, "voice")
    assert Sets.fx_profile(set) == "voice"
    assert is_nil(Sets.fx_profile(other))
    render_change(view, "select_set", %{"set_id" => ""})
    assert_profile(view, "", "")
  end

  defp assert_profile(view, id, profile) do
    assert has_element?(
             view,
             "#dj-console[data-fx-set-id='#{id}'][data-fx-set-profile='#{profile}']"
           )
  end
end
