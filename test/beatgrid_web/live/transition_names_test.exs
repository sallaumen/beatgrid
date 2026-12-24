defmodule BeatgridWeb.TransitionNamesTest do
  @moduledoc """
  A transition type lives in the engine, in `Sets`, on the booth's pads and in the
  set editor. A list that misses one falls back in silence, so this compares them.
  """
  use BeatgridWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Beatgrid.Sets
  alias BeatgridWeb.UI

  test "the engine plays, the booth fires and the editor names the same transitions", %{
    conn: conn
  } do
    types = Enum.sort(Sets.transition_types())

    [table] =
      Regex.run(~r/const TRANSITIONS = \(\) => \(\{(.*?)\n  \}\)/s, engine(),
        capture: :all_but_first
      )

    assert ~r/^    (\w+)[:,]/m
           |> Regex.scan(table, capture: :all_but_first)
           |> List.flatten()
           |> Enum.sort() == types

    {:ok, _view, html} = live(conn, ~p"/discotecagem")

    pads = html |> LazyHTML.from_document() |> LazyHTML.query("#dj-transitions [data-dj-fire]")
    assert pads |> LazyHTML.attribute("data-dj-fire") |> Enum.sort() == types

    unnamed = UI.transition_label("not a transition")
    assert Enum.filter(types, &(UI.transition_label(&1) == unnamed)) == []
  end

  defp engine, do: File.read!("assets/js/dj/engine.js")
end
