defmodule BeatgridWeb.AjustesLiveTest do
  # async: false — edits the global Settings overrides (persistent_term cache).
  use BeatgridWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Beatgrid.Library.Tracks
  alias Beatgrid.Settings

  setup do
    Settings.invalidate()
    on_exit(fn -> Settings.invalidate() end)
  end

  test "a maintenance operation can change its setting and return directly", %{conn: conn} do
    for {setting, key, section, value} <- [
          {"volume", "target_lufs", "maintenance-gain", "-12.5"},
          {"backup", "backup_keep", "5"}
        ] do
      {:ok, from, _} = live(conn, ~p"/manutencao")
      link = "/ajustes?origem=#{setting}#ajuste-value-#{key}"
      assert has_element?(from, "##{section} a[href='#{link}']")
      {:ok, prefs, _} = live(conn, link)
      assert has_element?(prefs, "#ajuste-card-#{key} a[href='/manutencao##{section}']")
      refute has_element?(prefs, "#ajustes-maintenance")
      assert has_element?(prefs, "#ajuste-value-#{key}[phx-mounted]")
      assert has_element?(prefs, "#ajustes-select-audio[aria-pressed=true]")

      prefs |> form("#ajuste-#{key}") |> render_submit(%{"value" => value})
      assert has_element?(prefs, "#ajuste-card-#{key} [role=status]", "Valor salvo.")

      assert {:error, {:live_redirect, %{to: "/manutencao#" <> ^section}}} =
               prefs |> element("#ajuste-return-#{key}") |> render_click()
    end
  end

  test "unknown origins fall back to the general maintenance entry", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ajustes?origem=arbitraria")
    assert has_element?(view, "#ajustes-maintenance[href='/manutencao']")
    refute has_element?(view, "[id^='ajuste-return-']")
  end

  test "renders every tunable with the default badge and the library root", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/ajustes")

    assert html =~ "Ajustes"
    assert html =~ "Alvo de loudness"
    assert html =~ "Tolerância de ganho"
    assert html =~ "Selo Ouro"
    assert html =~ "Menos vozes"
    assert html =~ "auto-arquivar"
    assert html =~ "padrão"
    assert html =~ Beatgrid.Library.library_root()
    assert has_element?(view, "h2", "Sets e discotecagem")
    assert has_element?(view, "h2", "Áudio e backup")
    assert has_element?(view, "h2", "Curadoria")
    assert has_element?(view, "#ajuste-target_lufs button[phx-disable-with='Salvando…']")
  end

  test "audio controls are adjacent and precede backup retention", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/ajustes")

    expected = ~w(ajuste-card-target_lufs ajuste-card-gain_tolerance_db ajuste-card-backup_keep)

    cards =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[id^='ajuste-card-']")
      |> LazyHTML.attribute("id")

    assert Enum.filter(cards, &(&1 in expected)) == expected
  end

  test "notebook group navigation selects a preference group without saving anything", %{
    conn: conn
  } do
    original = Beatgrid.Loudness.target_lufs()
    {:ok, view, _html} = live(conn, ~p"/ajustes")
    assert has_element?(view, "#ajustes-select-sets[aria-pressed=true]")
    refute has_element?(view, "[data-settings-body].booth-context")

    view |> element("#ajustes-select-curation") |> render_click()
    assert has_element?(view, "#ajustes-select-curation[aria-pressed=true]")
    assert has_element?(view, "#ajustes-select-sets[aria-pressed=false]")
    assert has_element?(view, "#ajustes-group-curation form#ajuste-gold_view_threshold")
    assert has_element?(view, "#ajustes-group-curation [data-settings-body].booth-context")
    refute has_element?(view, "#ajustes-group-sets [data-settings-body].booth-context")

    render_click(view, "show_group", %{"group" => "unknown"})
    assert has_element?(view, "#ajustes-select-curation[aria-pressed=true]")
    assert Beatgrid.Loudness.target_lufs() == original
  end

  test "the original maintenance return stays reachable from another preference group", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/ajustes?origem=volume")
    assert has_element?(view, "#ajustes-select-audio[aria-pressed=true]")
    view |> element("#ajustes-select-curation") |> render_click()
    assert has_element?(view, "#ajustes-context-return[href='/manutencao#maintenance-gain']")
  end

  test "links preferences back to library maintenance", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ajustes")

    assert {:error, {:live_redirect, %{to: "/manutencao"}}} =
             view
             |> element("#ajustes-maintenance")
             |> render_click()
  end

  test "saving an override takes effect immediately and can be restored", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ajustes")

    view
    |> form("#ajuste-target_lufs")
    |> render_submit(%{"value" => "-12.5"})

    assert Beatgrid.Loudness.target_lufs() == -12.5
    assert render(view) =~ "personalizado"
    assert has_element?(view, "#ajuste-card-target_lufs [role=status]", "salvo")

    view
    |> element("#ajuste-card-target_lufs button[phx-click=reset]")
    |> render_click()

    assert Beatgrid.Loudness.target_lufs() == -14.0
    refute render(view) =~ "personalizado"
  end

  test "saving an unchanged value leaves the default in effect", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ajustes")
    save = "#ajuste-backup_keep button[type=submit]"
    value = to_string(Beatgrid.Backup.keep())

    view |> form("#ajuste-backup_keep", value: value) |> render_submit()
    assert Settings.get(:backup_keep, :default) == :default
    assert has_element?(view, "#{save}[aria-disabled=true][tabindex='-1']")
    refute has_element?(view, "#ajuste-feedback-backup_keep", "Valor salvo.")

    view |> form("#ajuste-backup_keep", value: "5") |> render_change()
    assert has_element?(view, "#{save}[aria-disabled=false]:not([tabindex])")
    view |> form("#ajuste-backup_keep", value: value) |> render_change()
    assert has_element?(view, "#{save}[aria-disabled=true]")
  end

  test "an untouched form in an older tab preserves a concurrent change", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ajustes")
    original = Beatgrid.Backup.keep()
    {:ok, _} = Settings.put(:backup_keep, 5)

    view |> form("#ajuste-backup_keep", value: to_string(original)) |> render_submit()

    assert Beatgrid.Backup.keep() == 5
    assert has_element?(view, "#ajuste-value-backup_keep[value='5']")
    refute has_element?(view, "#ajuste-feedback-backup_keep", "Valor salvo.")
  end

  test "an out-of-range value is rejected and changes nothing", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ajustes")

    html =
      view
      |> form("#ajuste-instrumental_min")
      |> render_submit(%{"value" => "1.5"})

    assert html =~ "inválido"
    assert has_element?(view, "#ajuste-card-instrumental_min [role=alert]", "inválido")
    assert has_element?(view, "#ajuste-instrumental_min input[aria-invalid=true]")

    assert has_element?(
             view,
             "#ajuste-value-instrumental_min[aria-describedby~='ajuste-feedback-instrumental_min']"
           )

    assert has_element?(view, "#ajuste-feedback-instrumental_min[role=alert]")
    assert Tracks.instrumental_min() == 0.1
  end

  test "group changes preserve independent drafts and saving or discarding one leaves the others",
       %{conn: conn} do
    original_lufs = Beatgrid.Loudness.target_lufs()
    original_tolerance = Beatgrid.Loudness.gain_tolerance_db()
    {:ok, view, _html} = live(conn, ~p"/ajustes")

    view |> element("#ajustes-select-audio") |> render_click()
    view |> form("#ajuste-target_lufs", value: "-12.75") |> render_change()
    view |> form("#ajuste-gain_tolerance_db", value: "2.25") |> render_change()
    view |> element("#ajustes-select-curation") |> render_click()
    view |> element("#ajustes-select-audio") |> render_click()

    assert has_element?(view, ~s(#ajuste-value-target_lufs[value="-12.75"]))
    assert has_element?(view, ~s(#ajuste-value-gain_tolerance_db[value="2.25"]))
    assert has_element?(view, "#ajuste-pending-target_lufs", "Não salvo")
    assert has_element?(view, "#ajustes-drafts-audio", "2 não salvos")
    assert Beatgrid.Loudness.target_lufs() == original_lufs
    assert Beatgrid.Loudness.gain_tolerance_db() == original_tolerance

    view |> form("#ajuste-target_lufs") |> render_submit()
    assert Beatgrid.Loudness.target_lufs() == -12.75
    assert has_element?(view, "#ajuste-feedback-target_lufs[role=status]", "Valor salvo.")
    refute has_element?(view, "#ajuste-pending-target_lufs", "Não salvo")
    assert has_element?(view, ~s(#ajuste-value-gain_tolerance_db[value="2.25"]))

    view |> form("#ajuste-target_lufs", value: "-13.5") |> render_change()
    view |> element("#ajuste-card-target_lufs button[phx-click=reset]") |> render_click()
    assert Beatgrid.Loudness.target_lufs() == -14.0
    assert has_element?(view, ~s(#ajuste-value-target_lufs[value="-14.0"]))
    refute has_element?(view, "#ajuste-pending-target_lufs", "Não salvo")
    assert has_element?(view, ~s(#ajuste-value-gain_tolerance_db[value="2.25"]))
    assert has_element?(view, "#ajustes-drafts-audio", "1 não salvo")

    view |> element("#ajuste-discard-gain_tolerance_db") |> render_click()
    assert has_element?(view, ~s(#ajuste-value-gain_tolerance_db[value="#{original_tolerance}"]))
    assert Beatgrid.Loudness.gain_tolerance_db() == original_tolerance
    refute has_element?(view, "#ajustes-drafts-audio")
  end

  test "an invalid draft and its feedback survive another field's save and group switch", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/ajustes")

    view |> form("#ajuste-instrumental_min", value: "1.5") |> render_submit()
    view |> element("#ajustes-select-audio") |> render_click()
    view |> form("#ajuste-backup_keep", value: "5") |> render_submit()
    view |> element("#ajustes-select-sets") |> render_click()

    assert has_element?(view, ~s(#ajuste-value-instrumental_min[value="1.5"][aria-invalid=true]))
    assert has_element?(view, "#ajuste-pending-instrumental_min", "Não salvo")
    assert has_element?(view, "#ajuste-feedback-instrumental_min[role=alert]", "inválido")
    assert Tracks.instrumental_min() == 0.1
    assert Beatgrid.Backup.keep() == 5

    view |> form("#ajuste-instrumental_min", value: "0.2") |> render_change()
    assert has_element?(view, ~s(#ajuste-value-instrumental_min[value="0.2"][aria-invalid=false]))
    refute has_element?(view, "#ajuste-feedback-instrumental_min")
    assert has_element?(view, "#ajuste-pending-instrumental_min", "Não salvo")
    view |> element("#ajuste-discard-instrumental_min") |> render_click()
    assert has_element?(view, ~s(#ajuste-value-instrumental_min[value="0.1"]))
    assert Tracks.instrumental_min() == 0.1
  end

  test "empty drafts survive group changes and returning to the effective number clears pending",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ajustes")
    original = Beatgrid.Backup.keep()

    view |> element("#ajustes-select-audio") |> render_click()
    view |> form("#ajuste-backup_keep", value: "") |> render_change()
    view |> element("#ajustes-select-sets") |> render_click()
    view |> element("#ajustes-select-audio") |> render_click()

    assert has_element?(view, ~s(#ajuste-value-backup_keep[value=""]))
    assert has_element?(view, "#ajuste-pending-backup_keep", "Não salvo")
    assert Beatgrid.Backup.keep() == original

    view |> form("#ajuste-backup_keep", value: to_string(original)) |> render_change()
    refute has_element?(view, "#ajuste-discard-backup_keep")
    refute has_element?(view, "#ajustes-drafts-audio")
    assert Beatgrid.Backup.keep() == original
  end

  test "hostile save/reset payloads are ignored, never crash the view", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ajustes")

    render_submit(view, "save", %{"key" => "os:cmd", "value" => "1"})
    render_click(view, "reset", %{"key" => "delete"})
    render_change(view, "draft", %{"key" => "unknown", "value" => "42"})
    render_change(view, "draft", %{"key" => "target_lufs", "value" => ["-12"]})
    render_click(view, "discard_draft", %{"key" => "unknown"})

    assert render(view) =~ "Ajustes"
    refute has_element?(view, "[id^='ajuste-discard-']")
  end
end
