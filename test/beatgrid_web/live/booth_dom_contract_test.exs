defmodule BeatgridWeb.BoothDomContractTest do
  # The booth's JavaScript finds its elements by id. A renamed or dropped id throws while
  # the page mounts and leaves the whole console dead, with no error on the server. The
  # ids are read from the modules themselves, so a new lookup is covered without a list.
  use BeatgridWeb.ConnCase, async: true

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  # Rendered only when the loaded record has sung lines, when a next record is armed, or
  # while the request card shows (arrival.js); the modules check for them.
  @conditional ~w(dj-lyrics-a dj-lyrics-b dj-countdown arrival-when
                  dj-next-card dj-next-kind dj-next-voices-glance)

  test "every element the booth modules look up by id is on the page", %{conn: conn} do
    # The Fila shows its search only with records in it.
    tracks = insert_list(12, :track, status: :present)
    {:ok, set} = Beatgrid.Sets.create_filled("Baile", tracks)
    {:ok, view, _html} = live(conn, ~p"/discotecagem?set=#{set.id}")

    lookups =
      for path <- Path.wildcard("assets/js/dj/*.js"), id <- ids(File.read!(path)), do: {id, path}

    # A changed lookup style would make this test pass by finding nothing.
    assert length(lookups) > 100

    missing =
      for {id, path} <- lookups, id not in @conditional, not has_element?(view, "##{id}") do
        "##{id} (#{Path.basename(path)})"
      end

    assert missing == []
  end

  defp ids(source) do
    # Direct lookups, the trip screen's `text("trip-…")` and `"#id"` selectors.
    direct = captures(~r/(?:byId|getElementById|\btext)\("([\w-]+)"[,)]/, source)
    selected = captures(~r/(?:closest|querySelector(?:All)?)\("#([\w-]+)/, source)
    by_deck = captures(~r/(?:byId|getElementById)\(`([\w-]*\$\{(?:d|deck)\}[\w-]*)`\)/, source)

    # `const find = name => doc.getElementById(`dj-${name}-${d}`)` in the per-deck modules.
    per_deck =
      if source =~ "`dj-${",
        do: ~r/\bfind\("([\w-]+)"\)/ |> captures(source) |> Enum.map(&"dj-#{&1}-${d}"),
        else: []

    for_decks =
      for id <- by_deck ++ per_deck, deck <- ~w(a b), do: String.replace(id, ~r/\$\{\w+\}/, deck)

    Enum.uniq(direct ++ selected ++ for_decks)
  end

  defp captures(regex, source),
    do: regex |> Regex.scan(source, capture: :all_but_first) |> List.flatten()
end
