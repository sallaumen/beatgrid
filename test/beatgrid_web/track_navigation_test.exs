defmodule BeatgridWeb.TrackNavigationTest do
  use BeatgridWeb.ConnCase, async: true

  alias BeatgridWeb.TrackNavigation

  test "review tabs are carried through the track detail" do
    for tab <- [:renames, :classifications, :auditoria] do
      params = %{"from" => "review", "aba" => to_string(tab)}
      assert TrackNavigation.from_review("track", tab) == ~p"/track/track?#{params}"
      assert %{path: path, active: :revisao, params: carry} = TrackNavigation.origin(params)
      assert path == ~p"/revisao?aba=#{tab}"
      assert carry == params
    end

    assert TrackNavigation.origin(%{"from" => "review", "aba" => "/ajustes"}) == nil
  end

  test "imports carry the source and valid batch, but not arbitrary parameters" do
    batch = Ecto.UUID.generate()
    params = %{"from" => "imports", "origem" => "local", "lote" => batch}
    assert TrackNavigation.from_imports("track", :local, batch) == ~p"/track/track?#{params}"
    assert %{path: path, active: :importados, params: ^params} = TrackNavigation.origin(params)
    assert path == ~p"/importados?#{Map.delete(params, "from")}"

    assert %{path: "/importados", params: %{"from" => "imports"}} =
             TrackNavigation.origin(%{"from" => "imports", "lote" => "bad", "return" => "//x"})
  end

  test "rescue query and availability are normalized and round trip safely" do
    query = "Baião & xote"
    filters = %{"query" => query, "availability" => "ready"}
    params = Map.put(filters, "from", "rescue")
    assert TrackNavigation.from_rescue("track", query, "ready") == ~p"/track/track?#{params}"

    assert %{path: path, active: :resgate, params: ^params} = TrackNavigation.origin(params)
    assert path == TrackNavigation.rescue_path(query, "ready")
    assert path == ~p"/resgate?#{filters}"
    assert TrackNavigation.rescue_path("", "bad") == "/resgate"

    assert TrackNavigation.rescue_filters(%{"query" => %{}, "availability" => "bad"}) ==
             %{query: "", availability: "all", damaged_query: ""}
  end

  test "unfiled tracks return to the same row using a local UUID only" do
    id = Ecto.UUID.generate()
    assert TrackNavigation.from_genres(id) == ~p"/track/#{id}?from=genres"

    assert %{active: :generos, path: path, params: %{"from" => "genres"}} =
             TrackNavigation.origin(%{"from" => "genres", "id" => id, "return" => "/ajustes"})

    assert path == ~p"/generos?pasta=_inbox&faixa=#{id}"

    assert %{path: "/generos?pasta=_inbox"} =
             TrackNavigation.origin(%{"from" => "genres", "id" => "//somewhere"})
  end

  test "duplicate details carry only bounded search text and a known comparison type" do
    params = %{"from" => "dedup", "q" => "Baião & xote", "tipo" => "tagged"}
    assert TrackNavigation.from_dedup("track", params["q"], :tagged) == ~p"/track/track?#{params}"

    assert %{path: path, active: :dedup, params: ^params} =
             TrackNavigation.origin(Map.merge(params, %{"confirm" => "batch", "return" => "//x"}))

    assert path == ~p"/dedup?#{Map.delete(params, "from")}"

    assert %{path: "/dedup", params: %{"from" => "dedup"}} =
             TrackNavigation.origin(%{"from" => "dedup", "tipo" => "invalid", "q" => ["x"]})

    assert %{query: q} = TrackNavigation.dedup_filters(%{"q" => String.duplicate("ã", 181)})
    assert String.length(q) == 180
  end

  test "duplicate and recording origins have a fixed local destination" do
    assert %{path: "/dedup", active: :dedup} = TrackNavigation.origin(%{"from" => "dedup"})
    id = Ecto.UUID.generate()
    params = %{"from" => "recording", "mix_id" => id}
    assert TrackNavigation.from_recording("track", id) == ~p"/track/track?#{params}"
    assert %{path: path, active: :mixes, params: ^params} = TrackNavigation.origin(params)
    assert path == ~p"/sets-online/#{id}"
    assert TrackNavigation.origin(%{"from" => "recording", "mix_id" => "bad"}) == nil
    assert TrackNavigation.origin(%{"from" => "https://example.org"}) == nil
  end
end
