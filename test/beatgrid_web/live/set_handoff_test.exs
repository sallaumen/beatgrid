defmodule BeatgridWeb.SetHandoffTest do
  use BeatgridWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias Beatgrid.Sets

  test "open the selected set in the booth without starting playback", %{conn: conn} do
    {:ok, set} = Sets.create("Set da noite")
    {:ok, editor, _} = live(conn, ~p"/set/#{set.id}")
    destination = ~p"/discotecagem?set=#{set.id}"
    assert has_element?(editor, "main a[href='#{destination}']", "Abrir na discotecagem")
    {:ok, booth, _} = live(conn, destination)
    assert has_element?(booth, "#dj-set-picker option[value='#{set.id}'][selected]")
    refute_push_event(booth, "dj_load", _)
  end

  test "a rename updates open set pickers without changing their selection or reloading a deck",
       %{
         conn: conn
       } do
    {:ok, set} = Sets.create("Set de abertura")
    {:ok, other} = Sets.create("Segundo set")
    {:ok, editor, _} = live(conn, ~p"/set/#{set.id}")
    {:ok, booth, _} = live(conn, ~p"/discotecagem?set=#{set.id}")
    {:ok, other_booth, _} = live(conn, ~p"/discotecagem?set=#{other.id}")

    {:ok, _} = Sets.rename(set, "Baile de sábado")

    assert has_element?(editor, "#set-title-input[value='Baile de sábado']")
    assert has_element?(booth, "#dj-set-picker select[title='Baile de sábado']")
    assert has_element?(booth, "option[value='#{set.id}'][selected]", "Baile de sábado")
    assert has_element?(other_booth, "option[value='#{set.id}']", "Baile de sábado")
    assert has_element?(other_booth, "option[value='#{other.id}'][selected]", "Segundo set")
    refute_push_event(booth, "dj_load", _)
    refute_push_event(booth, "dj_stop", _)
  end

  test "open pickers follow created, imported, copied and deleted sets while keeping their selection",
       %{conn: conn} do
    {:ok, current} = Sets.create("Set no ar")
    {:ok, _} = Sets.append(current, Beatgrid.Factory.insert(:track, status: :quarantined))
    {:ok, editor, _} = live(conn, ~p"/set/#{current.id}")
    {:ok, booth, _} = live(conn, ~p"/discotecagem?set=#{current.id}")

    {:ok, added} = Sets.create("Próximo baile")
    {:ok, imported} = Sets.create_filled("Da playlist", [])
    {:ok, copy} = Sets.duplicate(current)

    for {view, picker} <- [{editor, "#compact-set-picker"}, {booth, "#dj-set-picker"}] do
      for set <- [added, imported, copy] do
        assert has_element?(view, "#{picker} option[value='#{set.id}']", set.name)
      end

      assert has_element?(view, "#{picker} option[value='#{current.id}'][selected]")
    end

    # The copy inherits the quarantined record, and the picker says so in words.
    assert has_element?(
             booth,
             "#dj-set-picker option[value='#{copy.id}']",
             "1 fora da biblioteca"
           )

    refute has_element?(booth, "#dj-set-picker option[value='#{added.id}']", "fora da biblioteca")

    {:ok, _} = Sets.delete(copy)
    refute has_element?(editor, "#compact-set-picker option[value='#{copy.id}']")
    refute has_element?(booth, "#dj-set-picker option[value='#{copy.id}']")
    refute_push_event(booth, "dj_load", _)
    refute_push_event(booth, "dj_stop", _)
  end

  test "an invalid handoff opens the booth with no set selected", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/discotecagem?set=invalid")
    refute has_element?(view, "#dj-set-picker option[selected]")
    assert has_element?(view, "#dj-audio-a")
  end
end
