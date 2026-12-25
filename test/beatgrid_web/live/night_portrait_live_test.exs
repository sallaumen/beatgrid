defmodule BeatgridWeb.NightPortraitLiveTest do
  # async: false — the now-playing pointer is app-wide.
  use BeatgridWeb.ConnCase, async: false

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.{Playback, SetGroups, Sets}

  setup do
    on_exit(&Playback.clear_now_playing/0)
  end

  defp night(html) do
    [json] =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query("#night-portrait")
      |> LazyHTML.attribute("data-night")

    Jason.decode!(json)
  end

  test "hands over the set in order with only what is known of each record", %{conn: conn} do
    song = build(:soundcharts_song, energy: 0.7)
    known = insert(:track, tag_title: "Xote", soundcharts_song: song, duration_ms: 180_000)

    bare =
      insert(:track, tag_title: " ", filename: "03 faixa.mp3", integrity_status: :missing_file)

    {:ok, set} = Sets.create_filled("Baile", [known, bare])

    {:ok, view, html} = live(conn, ~p"/set/#{set.id}/retrato")
    assert has_element?(view, "#night-after-open[aria-controls='night-after']", "Depois da festa")
    assert has_element?(view, "dialog#night-after[aria-labelledby='night-after-title']")

    assert %{"name" => "Baile", "playing" => %{"track_id" => nil}, "tracks" => [first, last]} =
             night(html)

    assert {first["set"], first["block"]} == {set.id, nil}
    assert %{"title" => "Xote", "energy" => 0.7, "ms" => 180_000, "gone" => false} = first
    assert %{"title" => "03 faixa.mp3", "energy" => nil, "bpm" => nil, "gone" => true} = last
  end

  test "the pause belongs to the record before it", %{conn: conn} do
    {:ok, set} = Sets.create_filled("Trios", for(_ <- 1..7, do: insert(:track)))
    entries = Sets.entries(set)

    {:ok, _view, html} = live(conn, ~p"/set/#{set.id}/retrato")

    expected = Enum.map(Enum.drop(entries, 1), &Sets.breather?/1) ++ [false]
    assert Enum.map(night(html)["tracks"], & &1["breather"]) == expected
    assert true in expected
  end

  test "follows this set's playback and ignores another's", %{conn: conn} do
    track = insert(:track)
    {:ok, set} = Sets.create_filled("Baile", [track])
    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}/retrato")

    Playback.set_now_playing(%{track_id: track.id, set_id: set.id})
    assert_push_event(view, "night:now", %{track_id: id})
    assert id == track.id

    Playback.set_now_playing(%{track_id: track.id, set_id: nil})
    assert_push_event(view, "night:now", %{track_id: nil})
  end

  test "an empty set points back to the planner, an unknown one leaves", %{conn: conn} do
    {:ok, set} = Sets.create("Vazio")
    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}/retrato")
    assert has_element?(view, "#night-empty #night-after-open", "Depois da festa")
    assert has_element?(view, "a[href='/set/#{set.id}']", "Montar o set")

    assert {:error, {:live_redirect, %{to: "/set"}}} =
             live(conn, ~p"/set/#{Ecto.UUID.generate()}/retrato")

    assert {:error, {:live_redirect, %{to: "/set"}}} = live(conn, "/set/nada/retrato")
  end

  test "a group is one night: its sets in order, each naming its first record", %{conn: conn} do
    [a, b, c] = insert_list(3, :track)
    {:ok, opening} = Sets.create_filled("Abertura", [a, b])
    {:ok, dawn} = Sets.create_filled("Madrugada", [b, c])
    {:ok, group} = SetGroups.create("Noite completa", :planner)
    {:ok, _} = SetGroups.link(group.id, opening.id, nil, :planner)
    {:ok, _} = SetGroups.link(group.id, dawn.id, nil, :planner)

    {:ok, page, _html} = live(conn, ~p"/grupos/#{group.id}")
    assert has_element?(page, "#group-portrait[href='/grupos/#{group.id}/retrato']", "Retrato")

    {:ok, view, html} = live(conn, ~p"/grupos/#{group.id}/retrato")
    assert %{"name" => "Noite completa", "tracks" => tracks} = night(html)

    assert Enum.map(tracks, &{&1["id"], &1["set"], &1["block"]}) == [
             {a.id, opening.id, "Abertura"},
             {b.id, opening.id, nil},
             {b.id, dawn.id, "Madrugada"},
             {c.id, dawn.id, nil}
           ]

    # The same record sits in both sets: the line follows the one that is playing.
    Playback.set_now_playing(%{track_id: b.id, set_id: dawn.id})
    assert_push_event(view, "night:now", %{track_id: playing, set_id: from})
    assert {playing, from} == {b.id, dawn.id}
  end

  test "an unknown group goes back to the groups", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/grupos"}}} =
             live(conn, ~p"/grupos/#{Ecto.UUID.generate()}/retrato")
  end
end
