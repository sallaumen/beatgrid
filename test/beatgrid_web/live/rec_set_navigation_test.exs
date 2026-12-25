defmodule BeatgridWeb.RecSetNavigationTest do
  use BeatgridWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias Beatgrid.Repo
  alias Beatgrid.Sets

  test "planning excludes the chosen namesake's recordings and preserves both source sets", %{
    conn: conn
  } do
    {:ok, target} = Sets.create("Roteiro")
    {:ok, first} = Sets.create("Baile")
    {:ok, second} = Sets.create("Baile")
    included = Beatgrid.Factory.insert(:track, tag_title: "Feira de Mangaio", bpm_manual: 102.0)
    excluded = Beatgrid.Factory.insert(:track, tag_title: "Sala de Reboco", bpm_manual: 100.0)
    {:ok, _} = Sets.append(first, included)
    {:ok, _} = Sets.append(second, excluded)
    {:ok, view, _} = live(conn, ~p"/set/#{target.id}")
    view |> element("#set-panel-toggle-plan") |> render_click()
    assert has_element?(view, "label:has(input[value='#{second.id}'])", "Abre com Sala de Reboco")

    assert has_element?(
             view,
             "select[name=reference_set_id] option[value='#{first.id}']",
             "Abre com Feira de Mangaio"
           )

    view
    |> form("#plan-set-form", %{"exclude_set_ids" => [second.id]})
    |> render_submit(%{"fill_mode" => "replace"})

    render_async(view, 10_000)
    assert Enum.map(Sets.tracks(target), & &1.id) == [included.id]
    assert Enum.map(Sets.tracks(first), & &1.id) == [included.id]
    assert Enum.map(Sets.tracks(second), & &1.id) == [excluded.id]
  end

  test "the planner form keeps what the DJ asked for from one plan to the next", %{conn: conn} do
    # The preset names "mpb". The other key is this test's own: two shared keys, inserted in
    # another order by another async test, deadlock in Postgres.
    Beatgrid.Factory.insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
    %{key: other_style} = Beatgrid.Factory.insert(:genre_folder)

    {:ok, target} = Sets.create("Bloco 2")
    {:ok, other} = Sets.create("Bloco 1")
    played = Beatgrid.Factory.insert(:track, tag_title: "Já tocada", bpm_manual: 100.0)
    free = Beatgrid.Factory.insert(:track, tag_title: "Livre", bpm_manual: 102.0)
    {:ok, _} = Sets.append(other, played)
    {:ok, view, _} = live(conn, ~p"/set/#{target.id}")
    view |> element("#set-panel-toggle-plan") |> render_click()

    kept = fn ->
      for field <- [
            "input[name=duration_minutes][value='60']",
            "input[name=bpm_min][value='90']",
            "select[name=gold_every] option[value='5'][selected]",
            "input[name=match_keys][checked]",
            "input[value='#{other.id}'][checked]"
          ],
          do: assert(has_element?(view, "#plan-set-form #{field}"), field)
    end

    view
    |> form("#plan-set-form", %{
      "duration_minutes" => "60",
      "bpm_min" => "90",
      "gold_every" => "5",
      "match_keys" => "true",
      "exclude_set_ids" => [other.id]
    })
    |> render_submit(%{"fill_mode" => "replace"})

    render_async(view, 10_000)
    kept.()
    # Nothing was there to give back.
    refute has_element?(view, "#set-removed")

    # The second plan is asked for without touching the form again.
    view |> form("#plan-set-form") |> render_submit(%{"fill_mode" => "replace"})
    render_async(view, 10_000)
    assert Enum.map(Sets.tracks(target), & &1.id) == [free.id]

    view
    |> form("#plan-set-form", %{
      "preset" => "mpb_set",
      "reference_set_id" => other.id,
      "style_tier" => %{other_style => "secondary"}
    })
    |> render_change(%{_target: ["preset"]})

    kept.()
    style = "#plan-set-form select[name='style_tier[#{other_style}]'] option"
    assert has_element?(view, "#plan-set-form option[value=mpb_set][selected]")

    assert has_element?(
             view,
             "#plan-set-form select[name='style_tier[mpb]'] option[value=primary][selected]"
           )

    assert has_element?(view, "#{style}[value=''][selected]")

    view
    |> form("#plan-set-form", %{"style_tier" => %{other_style => "secondary"}})
    |> render_change(%{_target: ["style_tier", other_style]})

    assert has_element?(view, "#{style}[value=secondary][selected]")
    reference = "#plan-set-form select[name=reference_set_id] option"
    assert has_element?(view, "#{reference}[value='#{other.id}'][selected]")

    # A set is never its own reference.
    render_patch(view, ~p"/set/#{other.id}")
    assert has_element?(view, "#{reference}[value=''][selected]")
  end

  test "a delayed plan from a namesake cannot rewrite the newly opened set", %{conn: conn} do
    {:ok, first} = Sets.create("Baile")
    {:ok, second} = Sets.create("Baile")
    Beatgrid.Factory.insert(:track, tag_title: "Feira de Mangaio", bpm_manual: 102.0)
    {:ok, view, _} = live(conn, ~p"/set/#{first.id}")
    render_patch(view, ~p"/set/#{second.id}")
    render_submit(view, "plan_set", %{"set_id" => first.id, "fill_mode" => "replace"})
    render_async(view)
    assert Sets.tracks(second) == []
    assert Sets.tracks(first) == []
  end

  test "same-name sets stay distinguishable in the list and compact picker", %{conn: conn} do
    date = ~U[2026-11-29 16:00:00Z]
    name = "Baile da praça"

    first =
      Repo.insert!(%Sets.RecSet{
        id: "01800000-0000-7000-8000-000000001234",
        name: name,
        inserted_at: date
      })

    second =
      Repo.insert!(%Sets.RecSet{
        id: "01800000-0000-7000-8000-000000005678",
        name: name,
        inserted_at: date
      })

    {:ok, single} = Sets.create("Passagem de som")
    {:ok, view, _} = live(conn, ~p"/set/#{single.id}")

    for set <- [first, second] do
      detail = "29/11/2026 · " <> String.slice(set.id, -4, 4)
      choice = element(view, "#set-list-scroll a[href='/set/#{set.id}']", detail)
      assert render(choice) =~ name
      assert has_element?(view, "#compact-set-id option[value='#{set.id}']", detail)
      render_click(choice)
      assert_patch(view, ~p"/set/#{set.id}")
      assert has_element?(view, "#set-name input[value='#{name}']")
    end

    assert has_element?(
             view,
             "#compact-set-id option[value='#{single.id}']",
             ~r/^Passagem de som$/
           )
  end

  test "an unselected namesake follows its opening track while the current editor stays put", %{
    conn: conn
  } do
    {:ok, first} = Sets.create("Baile")
    {:ok, second} = Sets.create("Baile")
    {:ok, view, _} = live(conn, ~p"/set/#{first.id}")
    opening = Beatgrid.Factory.insert(:track, tag_title: "Sala de Reboco")
    {:ok, _} = Sets.append(second, opening)
    assert has_element?(view, "#set-choice-#{second.id}", "Abre com Sala de Reboco")
    assert has_element?(view, "#set-choice-#{first.id}[aria-current=page]", "Sem faixas")
    {:ok, _} = Sets.rename(second, "Outro baile")
    refute has_element?(view, "#set-choice-#{first.id}", "Sem faixas")
    assert has_element?(view, "#set-choice-#{second.id}", "Outro baile")
  end

  test "the compact picker opens the chosen set at its own URL", %{conn: conn} do
    {:ok, first} = Sets.create("Abertura")
    {:ok, second} = Sets.create("Segundo bloco")
    {:ok, view, _html} = live(conn, ~p"/set/#{first.id}")

    view |> form("#compact-set-picker", %{set_id: second.id}) |> render_change()
    assert_patch(view, ~p"/set/#{second.id}")
    assert has_element?(view, "#compact-set-picker option[selected][value='#{second.id}']")
    assert has_element?(view, "details summary", "Mais")
    assert has_element?(view, "details button[phx-click=delete_set]")
    assert has_element?(view, "a[href='/discotecagem?set=#{second.id}']", "Abrir na cabine")
  end

  test "selecting a set updates the URL and reloads the same set", %{conn: conn} do
    {:ok, first} = Sets.create("Primeiro baile")
    {:ok, second} = Sets.create("Segundo baile")
    {:ok, view, _html} = live(conn, ~p"/set/#{first.id}")

    view |> element("a[href='/set/#{second.id}']", second.name) |> render_click()
    assert_patch(view, ~p"/set/#{second.id}")
    assert has_element?(view, "#set-name input[name=name][value='Segundo baile']")

    {:ok, refreshed, _html} = live(conn, ~p"/set/#{second.id}")
    assert has_element?(refreshed, "#set-name input[name=name][value='Segundo baile']")

    render_patch(view, ~p"/set/#{first.id}")
    assert has_element?(view, "#set-name input[name=name][value='Primeiro baile']")
  end

  test "malformed and deleted set links return to the set list", %{conn: conn} do
    {:ok, remaining} = Sets.create("Próximo baile")
    {:ok, deleted} = Sets.create("Encerrado")
    assert {:ok, _} = Sets.delete(deleted)

    for id <- ["nao-e-uuid", deleted.id] do
      assert {:error, {:live_redirect, %{to: "/set"}}} = result = live(conn, ~p"/set/#{id}")
      assert {:ok, view, _html} = follow_redirect(result, conn, ~p"/set")
      assert has_element?(view, "#set-name input[name=name][value='#{remaining.name}']")
    end
  end

  test "edits a name on its own set and ignores a delayed edit from the previous set", %{
    conn: conn
  } do
    {:ok, first} = Sets.create("Primeiro baile")
    {:ok, second} = Sets.create("Segundo baile")
    {:ok, view, _html} = live(conn, ~p"/set/#{first.id}")

    for invalid <- [" ", String.duplicate("a", 256)] do
      view |> form("#set-name", %{name: invalid}) |> render_change()
      assert has_element?(view, "#set-name input[aria-invalid=true]")
      assert Sets.get(first.id).name == first.name
    end

    view |> form("#set-name", %{name: "Baile de sexta"}) |> render_submit()
    refute has_element?(view, "#set-name input[aria-invalid=true]")
    assert Sets.get(first.id).name == "Baile de sexta"

    render_patch(view, ~p"/set/#{second.id}")
    render_change(view, "rename", %{"set_id" => first.id, "name" => "Nome atrasado"})
    assert has_element?(view, "#set-name input[name=name][value='Segundo baile']")
    assert Sets.get(second.id).name == second.name
  end

  test "deleting the selected set moves to a surviving URL or the empty editor", %{conn: conn} do
    {:ok, remaining} = Sets.create("Próximo baile")
    {:ok, deleted} = Sets.create("Encerrado")
    {:ok, view, _html} = live(conn, ~p"/set/#{deleted.id}")

    view |> element("button[phx-click=delete_set]") |> render_click()
    assert_patch(view, ~p"/set/#{remaining.id}")
    assert has_element?(view, "#set-name input[name=name][value='#{remaining.name}']")
    assert is_nil(Sets.get(deleted.id))

    view |> element("button[phx-click=delete_set]") |> render_click()
    assert_patch(view, ~p"/set")
    refute has_element?(view, "#set-name")
  end

  test "creating and duplicating a set puts the new selection in the URL", %{conn: conn} do
    {:ok, existing} = Sets.create("Baile")
    {:ok, view, _html} = live(conn, ~p"/set/#{existing.id}")

    view |> element("#set-create") |> render_click()
    assert new_path = assert_patch(view)
    assert "/set/" <> new_id = new_path
    assert %{name: "Novo set"} = Sets.get(new_id)

    view |> element("button[phx-click=duplicate_set]") |> render_click()
    assert copy_path = assert_patch(view)
    assert "/set/" <> copy_id = copy_path
    assert copy_id != new_id
    assert %{name: "Novo set (cópia)"} = Sets.get(copy_id)
  end

  test "a rename from an editor whose set was deleted opens the remaining set", %{conn: conn} do
    {:ok, remaining} = Sets.create("Próximo baile")
    {:ok, deleted} = Sets.create("Encerrado")
    {:ok, view, _html} = live(conn, ~p"/set/#{deleted.id}")
    Repo.delete!(deleted)

    view |> form("#set-name", %{name: "Nome atrasado"}) |> render_submit()
    assert_patch(view, ~p"/set/#{remaining.id}")
    assert has_element?(view, "#set-name input[name=name][value='#{remaining.name}']")
  end

  test "a stale delete event cannot delete the set selected after it", %{conn: conn} do
    {:ok, first} = Sets.create("Primeiro baile")
    {:ok, second} = Sets.create("Segundo baile")
    {:ok, view, _html} = live(conn, ~p"/set/#{second.id}")

    render_click(view, "delete_set", %{"id" => first.id})
    assert has_element?(view, "#set-name input[name=name][value='Segundo baile']")
    assert Sets.get(second.id)
  end

  test "a plan completion leaves a different selected set and its running job alone" do
    old_id = Ecto.UUID.generate()
    current_id = Ecto.UUID.generate()

    socket =
      Phoenix.Component.assign(%Phoenix.LiveView.Socket{},
        set: %{id: current_id},
        planning_sets: MapSet.new([old_id, current_id])
      )

    assert {:noreply, updated} =
             BeatgridWeb.RecSetLive.handle_async(
               {:plan, old_id, "planejado"},
               {:ok, {:ok, %{id: old_id}}},
               socket
             )

    assert updated.assigns.set.id == current_id
    assert updated.assigns.planning_sets == MapSet.new([current_id])
  end
end
