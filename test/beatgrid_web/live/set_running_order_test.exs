defmodule BeatgridWeb.SetRunningOrderTest do
  use BeatgridWeb.ConnCase, async: true

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.Sets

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
