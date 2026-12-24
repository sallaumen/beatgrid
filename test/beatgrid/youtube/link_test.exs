defmodule Beatgrid.YouTube.LinkTest do
  use ExUnit.Case, async: true

  alias Beatgrid.YouTube.Link

  test "a search keeps the whole artist and title when they hold reserved characters" do
    query =
      ["Caju & Castanha", nil, "Embolada #2 + Bis?"]
      |> Link.search_url()
      |> URI.parse()
      |> Map.fetch!(:query)

    assert URI.decode_query(query) == %{"search_query" => "Caju & Castanha Embolada #2 + Bis?"}
  end
end
