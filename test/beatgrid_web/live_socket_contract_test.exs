defmodule BeatgridWeb.LiveSocketContractTest do
  use ExUnit.Case, async: true

  # assets/js/keep_playing.js replaces this internal method to keep the decks alive.
  # If an upgrade renames it, a refused mount reloads the page and stops the sound.
  test "LiveView still reloads the page through the method the booth replaces" do
    js =
      Path.join(
        Mix.Project.deps_paths()[:phoenix_live_view],
        "priv/static/phoenix_live_view.esm.js"
      )

    source = File.read!(js)

    assert source =~ ~r/^\s+reloadWithJitter\(view, log\) \{/m
    assert source =~ "this.liveSocket.reloadWithJitter(this)"
    # The back gesture is refused through this event, and only LiveView's own handler asks.
    assert source =~ ~s|dispatchEvent(window, "phx:before-navigate", { detail })|

    assert source =~
             ~r/pop: true,\s+direction\s+\};\s+if \(!this\.dispatchBeforeNavigate\(detail\)\)/
  end

  # Phoenix does not reconnect a hidden page by default, and the booth plays behind other tabs.
  test "the app asks to reconnect while its page is hidden" do
    phoenix = Path.join(Mix.Project.deps_paths()[:phoenix], "priv/static/phoenix.mjs")
    assert File.read!(phoenix) =~ "this.pageHidden && !this.reconnectWhenHidden"
    assert File.read!("assets/js/app.js") =~ "reconnectWhenHidden: true"
  end
end
