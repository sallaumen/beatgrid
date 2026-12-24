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
  end
end
