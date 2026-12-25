defmodule BeatgridWeb.SetRunningOrderTest do
  use BeatgridWeb.ConnCase, async: true

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.Sets

  describe "carrying a recording" do
    setup %{conn: conn} do
      {:ok, set} = Sets.create("Noite de sábado")

      ids =
        for {title, bpm, key} <- [
              {"Abre", 100.0, "8A"},
              {"Fecha", 108.0, "9A"},
              {"Luar", 104.0, "8A"}
            ] do
          track = insert(:track, tag_title: title, bpm_manual: bpm, camelot_manual: key)
          {:ok, _} = Sets.append_quiet(set, track)
          track.id
        end

      {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
      %{set: set, view: view, ids: ids, list: element(view, "#set-track-scroll")}
    end

    test "measures both sides without saving and ignores a different editor", %{
      set: set,
      view: view,
      list: list,
      ids: [_, _, track] = ids
    } do
      render_hook(list, "places", %{"set_id" => set.id, "track" => track})

      assert_reply view, %{
        title: "Luar",
        ids: [^track],
        bpm: 104.0,
        summary: "1 lugar casa dos dois lados.",
        places: [
          %{
            position: 2,
            fit: :good,
            best: true,
            reason: "casa dos dois lados · melhor da noite",
            detail: "entra +4 BPM, mesmo tom · sai +4 BPM, vizinho",
            enters: :calm,
            leaves: :calm,
            from_bpm: 100.0,
            to_bpm: 108.0
          }
        ]
      }

      render_hook(list, "places", %{"set_id" => Ecto.UUID.generate(), "track" => track})
      assert_reply view, stale
      assert stale == %{}
      assert order(set) == ids
      refute has_element?(view, "#set-undo-remove")
    end

    test "only an actual move offers to restore the original sequence", %{
      set: set,
      view: view,
      list: list,
      ids: [first, next, track] = ids
    } do
      drop = %{
        "set_id" => set.id,
        "track" => track,
        "anchor" => next,
        "after" => true,
        "order" => ids,
        "ids" => [track]
      }

      render_hook(list, "drop", drop)
      refute has_element?(view, "#set-undo-remove")

      render_hook(list, "drop", %{drop | "after" => false})
      assert order(set) == [first, track, next]
      assert has_element?(view, "#set-removed", "Luar foi da 3 para a 2.")
      view |> element("#set-undo-remove", "Desfazer") |> render_click()
      assert order(set) == ids
      refute has_element?(view, "#set-removed")
    end

    test "undo preserves a new pause even when the order still matches", %{
      set: set,
      view: view,
      list: list,
      ids: [first, next, last]
    } do
      render_hook(list, "drop", %{
        "set_id" => set.id,
        "track" => last,
        "anchor" => next,
        "after" => false
      })

      [_, moved, _] = Sets.entries(set)
      assert {:ok, _} = Sets.set_breather(set, moved.track, true)
      html = view |> element("#set-undo-remove") |> render_click()
      assert html =~ "Não foi possível desfazer"
      assert order(set) == [first, last, next]
      assert Enum.at(Sets.entries(set), 1).transition["breather"]
    end

    test "a drop cannot use a previous order or a selection the DJ has changed", %{
      set: set,
      view: view,
      list: list,
      ids: [first, next, track] = ids
    } do
      drop = %{
        "set_id" => set.id,
        "track" => track,
        "anchor" => first,
        "after" => false,
        "order" => [next, first, track],
        "ids" => [track]
      }

      assert render_hook(list, "drop", drop) =~ "O set mudou."
      assert order(set) == ids
      for id <- [track, next], do: view |> element("#set-select-#{id}") |> render_click()
      assert render_hook(list, "drop", %{drop | "order" => ids}) =~ "A seleção mudou."
      assert order(set) == ids
      refute has_element?(view, "#set-undo-remove")
    end

    test "nonadjacent records follow set order and undo puts them back apart", %{
      set: set,
      view: view,
      list: list,
      ids: [first, middle, last] = ids
    } do
      for id <- [last, first], do: view |> element("#set-select-#{id}") |> render_click()
      render_hook(list, "places", %{"set_id" => set.id, "track" => last})
      assert_reply view, %{title: "2 faixas", ids: [^first, ^last], bpm: 100.0}

      view |> form("#set-selection", %{position: "2"}) |> render_submit()
      assert order(set) == [middle, first, last]
      assert has_element?(view, "#set-removed", "2 faixas movidas a partir da posição 2.")
      view |> element("#set-undo-remove") |> render_click()
      assert order(set) == ids
    end

    defp order(set), do: Enum.map(Sets.entries(set), & &1.track.id)
  end

  test "the outline distinguishes a measured trio, its saved intention and incomplete evidence",
       %{
         conn: conn
       } do
    {:ok, set} = Sets.create("Frases da pista")
    first = insert(:track, bpm_manual: 92.0)
    second = insert(:track, bpm_manual: 112.0)
    third = insert(:track, bpm_manual: 96.0)
    for track <- [first, second], do: Sets.append_quiet(set, track)

    {:ok, _} =
      Sets.append_quiet(set, third, nil, %{
        "enabled" => true,
        "type" => "cut",
        "trio" => %{"intent" => "fall", "from" => [first.id, second.id]}
      })

    for _ <- 1..4, do: Sets.append_quiet(set, insert(:track))
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")

    heading = fn number ->
      "#set-running-order [data-route-group='#{number}'] [data-trio-heading]"
    end

    assert has_element?(view, heading.(1), "Intenção · Descida")
    assert has_element?(view, heading.(1), "Nas faixas · Acelera e volta")
    assert has_element?(view, heading.(2), "Sem leitura completa de andamento ou energia")
    refute has_element?(view, heading.(2), "Intenção")
    assert has_element?(view, heading.(3), "1 de 3 faixas")
    refute has_element?(view, heading.(3), "Intenção")
  end

  test "the tape carries, tears or rests between two records", %{conn: conn} do
    {:ok, set} = Sets.create("Fita da noite")

    tracks =
      for bpm <- [100.0, 102.0, 130.0, 104.0],
          do: insert(:track, bpm_manual: bpm, duration_ms: 180_000)

    for track <- tracks do
      {:ok, _} = Sets.append_quiet(set, track, nil, %{"enabled" => true, "type" => "cut"})
    end

    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    [first, calm, jump, rest] = Enum.map(tracks, &"#set-tape-#{&1.id}")

    refute has_element?(view, "#{first}[data-seam]")
    assert has_element?(view, ~s(#{calm}[data-seam="calm"][data-bpm="102"]))
    assert has_element?(view, ~s(#{jump}[data-seam="jump"]))
    # The fourth opens the second trio: the floor rests, whatever the jump.
    assert has_element?(view, ~s(#{rest}[data-seam="rest"]))
    assert has_element?(view, ~s(#set-order-toolbar ~ div [data-set-row][style="--minutes:3.0"]))
  end

  test "the arc draws each track's energy without opening anything", %{conn: conn} do
    {:ok, set} = Sets.create("Arco da noite")
    quiet = insert(:track, soundcharts_song: build(:soundcharts_song, energy: 0.2))
    loud = insert(:track, soundcharts_song: build(:soundcharts_song, energy: 0.9))
    for track <- [quiet, loud], do: Sets.append_quiet(set, track)

    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")

    assert has_element?(view, "#set-index-tick-#{quiet.id}[style*='--energy:0.2;']")
    assert has_element?(view, "#set-index-tick-#{loud.id}[style*='--energy:0.9;'][title*='90%']")
  end

  test "both versions of the running order group incoming passages by their destination trio", %{
    conn: conn
  } do
    {:ok, set} = Sets.create("Dois trios no terreiro")

    [a, b, c, d] =
      for title <- ["Abertura", "Quentão", "Despedida", "Bis"] do
        track = insert(:track, tag_title: title)
        {:ok, _} = Sets.append_quiet(set, track)
        track
      end

    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")

    for {trio, tracks} <- [{1, [a, b, c]}, {2, [d]}], track <- tracks do
      assert has_element?(
               view,
               "#set-passage-choice optgroup[label='Trio #{trio}'] option[value='#{track.id}']"
             )

      assert has_element?(
               view,
               "#set-running-order [data-route-track='#{track.id}'][data-route-trio='#{trio}']"
             )
    end

    assert has_element?(
             view,
             "#set-passage-choice optgroup[label='Trio 2'] option",
             "3 → 4 · Despedida → Bis"
           )
  end

  test "copies with the same artist and title show their library paths in the index", %{
    conn: conn
  } do
    {:ok, set} = Sets.create("As duas gravações")

    for path <- ["Ao vivo/01.mp3", "Estúdio/01.mp3"] do
      track =
        insert(:track,
          tag_artist: "Marinês",
          tag_title: "Aquarela",
          rel_path: path,
          filename: "01.mp3"
        )

      {:ok, _} = Sets.append_quiet(set, track)
    end

    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    assert has_element?(view, "#set-running-order [data-route-track]", "Ao vivo/01.mp3")
    assert has_element?(view, "#set-running-order [data-route-track]", "Estúdio/01.mp3")
  end

  test "the running order names every track and only times boundaries with known preceding audio",
       %{conn: conn} do
    {:ok, set} = Sets.create("Roteiro da varanda")
    opening = insert(:track, tag_title: "Sanfona sentida", duration_ms: 185_000)
    middle = insert(:track, tag_title: "Forró no escuro", duration_ms: nil)
    ending = insert(:track, tag_title: "Feira de Mangaio", duration_ms: 96_000)
    for track <- [opening, middle, ending], do: Sets.append_quiet(set, track)
    {:ok, _} = Sets.connect(set, middle, %{"enabled" => true, "type" => "echo"})
    {:ok, _} = Sets.set_breather(set, middle, true)

    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")

    assert has_element?(
             view,
             "#set-running-order [data-route-track='#{opening.id}']",
             "Sanfona sentida"
           )

    assert has_element?(view, "#set-running-order [data-route-track='#{middle.id}']", "ECO")
    assert has_element?(view, "#set-running-order [data-route-track='#{middle.id}']", "Respiro")

    assert has_element?(
             view,
             "#set-running-order [data-route-track='#{middle.id}'] [data-route-time]",
             "3:05"
           )

    assert has_element?(
             view,
             "#set-running-order [data-route-track='#{ending.id}'] [data-route-time]",
             "—"
           )

    assert has_element?(
             view,
             "#set-running-order [data-route-track='#{ending.id}']",
             "Em sequência"
           )

    assert has_element?(
             view,
             "#set-passage-map [data-landmark='#{ending.id}']",
             "Feira de Mangaio"
           )
  end
end
