defmodule BeatgridWeb.AjustesLiveTest do
  # async: false — edits the global Settings overrides (persistent_term cache).
  use BeatgridWeb.ConnCase, async: false

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.Library.Tracks
  alias Beatgrid.Loudness
  alias Beatgrid.Organization.ClassificationAI
  alias Beatgrid.Settings

  setup do
    Settings.invalidate()
    on_exit(fn -> Settings.invalidate() end)
  end

  test "a maintenance operation can change its setting and return directly", %{conn: conn} do
    for {setting, key, section, value} <- [
          {"volume", "target_lufs", "maintenance-gain", "-12,5"},
          {"backup", "backup_keep", "maintenance-backup", "5"}
        ] do
      {:ok, from, _} = live(conn, ~p"/manutencao")
      link = "/ajustes?origem=#{setting}#ajuste-value-#{key}"
      assert has_element?(from, "##{section} a[href='#{link}']")
      {:ok, prefs, _} = live(conn, link)
      assert has_element?(prefs, "#ajuste-card-#{key} a[href='/manutencao##{section}']")
      refute has_element?(prefs, "#ajustes-maintenance")
      assert has_element?(prefs, "#ajuste-value-#{key}[phx-mounted]")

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

  test "every tunable is on one screen, in the DJ's wording and notation", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/ajustes")

    for key <- ~w(breather_gap_s breather_every instrumental_min target_lufs gain_tolerance_db
                  backup_keep gold_view_threshold auto_file_confidence) do
      assert has_element?(view, "#ajuste-card-#{key} label[for='ajuste-value-#{key}']")
    end

    refute has_element?(view, "nav[aria-label='Grupos de ajustes']")
    refute has_element?(view, "[phx-click=show_group]")
    assert has_element?(view, "h2", "Sets e discotecagem")
    assert has_element?(view, "h2", "Áudio e backup")
    assert has_element?(view, "h2", "Curadoria")

    assert has_element?(view, "label", "Filtro “Menos vozes”: quanto de instrumental")
    assert has_element?(view, "label", "Arquivar sem revisão a partir de")
    assert has_element?(view, "label", "Selo Ouro: faixa popular a partir de")
    assert has_element?(view, "label", "Ganho: ignorar diferença menor que")
    assert has_element?(view, "label", "Cópias diárias do banco")
    assert has_element?(view, "#ajuste-value-instrumental_min[value='10'][type=text]")
    assert has_element?(view, "#ajuste-value-auto_file_confidence[value='80']")
    assert has_element?(view, "#ajuste-value-gold_view_threshold[value='1.000.000']")
    assert has_element?(view, "#ajuste-value-target_lufs[value='-14,0']")
    assert has_element?(view, "#ajuste-value-breather_gap_s[value='3,0']")

    refute html =~ "personalizado"
    refute html =~ "dumps"
    refute html =~ "🤝"
    refute html =~ "Faixa 0"
    assert html =~ Beatgrid.Library.library_root()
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

  test "links preferences back to library maintenance", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ajustes")

    assert {:error, {:live_redirect, %{to: "/manutencao"}}} =
             view
             |> element("#ajustes-maintenance")
             |> render_click()
  end

  test "Save appears only with a draft; the default is a one-click restore", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ajustes")
    refute has_element?(view, "button[type=submit]")
    refute has_element?(view, "[id^='ajuste-default-']")

    view |> form("#ajuste-breather_gap_s", value: "4,0") |> render_change()
    assert has_element?(view, "#ajuste-save-breather_gap_s", "Salvar")
    assert has_element?(view, "#ajuste-pending-breather_gap_s", "Não salvo")
    refute has_element?(view, "#ajuste-save-target_lufs")

    view |> form("#ajuste-breather_gap_s") |> render_submit()
    assert Beatgrid.Sets.breather_gap_s() == 4.0
    assert has_element?(view, "#ajuste-card-breather_gap_s [role=status]", "Valor salvo.")
    refute has_element?(view, "#ajuste-save-breather_gap_s")

    assert has_element?(
             view,
             "#ajuste-default-breather_gap_s[aria-label='Restaurar o padrão de Respiro: silêncio entre as músicas: 3,0 s']",
             "padrão 3,0"
           )

    view |> element("#ajuste-default-breather_gap_s") |> render_click()
    assert Beatgrid.Sets.breather_gap_s() == 3.0
    assert Settings.get(:breather_gap_s, :default) == :default
    refute has_element?(view, "#ajuste-default-breather_gap_s")
  end

  test "a percentage is typed as a percentage and stored as the fraction", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ajustes")

    view |> form("#ajuste-instrumental_min", value: "60") |> render_submit()

    assert Tracks.instrumental_min() == 0.6
    assert has_element?(view, "#ajuste-value-instrumental_min[value='60']")
    assert has_element?(view, "#ajuste-default-instrumental_min", "padrão 10")
  end

  test "each setting shows what its value catches, recomputed for a draft before saving", %{
    conn: conn
  } do
    song = &build(:soundcharts_song, instrumentalness: &1)
    insert(:track, soundcharts_song: song.(0.7))
    insert(:track, soundcharts_song: song.(0.3))
    insert(:track, soundcharts_song: song.(0.05))
    insert(:track)

    {:ok, view, _html} = live(conn, ~p"/ajustes")
    effect = "#ajuste-effect-instrumental_min"

    assert has_element?(
             view,
             effect,
             "2 de 3 faixas com análise passam; 1 sem análise fica de fora"
           )

    assert has_element?(
             view,
             "#ajuste-value-instrumental_min[aria-describedby~='ajuste-effect-instrumental_min']"
           )

    assert has_element?(view, "#ajuste-value-instrumental_min[phx-debounce='300']")
    assert has_element?(view, "#ajuste-effect-breather_every", "0 respiros em 0 sets")
    assert has_element?(view, "#ajuste-effect-gold_view_threshold", "0 faixas populares")
    assert has_element?(view, "#ajuste-effect-gain_tolerance_db", "0 faixas na fila do ganho")
    assert has_element?(view, "#ajuste-effect-auto_file_confidence", "0 de 0 sugestões pendentes")
    assert has_element?(view, "#ajuste-effect-backup_keep", "em disco")

    assert has_element?(
             view,
             "#ajuste-effect-breather_gap_s",
             "Num set de 40 músicas: 13 respiros"
           )

    view |> form("#ajuste-instrumental_min", value: "50") |> render_change()
    assert has_element?(view, effect, "1 de 3 faixas com análise passa")
    assert has_element?(view, effect, "−1")
    assert has_element?(view, effect, "em vigor 2")
    assert Tracks.instrumental_min() == 0.1

    view |> form("#ajuste-instrumental_min", value: "abc") |> render_change()
    assert has_element?(view, effect, "2 de 3 faixas com análise passam")
    refute has_element?(view, effect, "em vigor")
  end

  describe "loudness target reach" do
    setup do
      applied = [gain_applied_at: ~U[2026-01-01 00:00:01Z], gain_applied_db: 1.0]
      # Against the default target (-14 LUFS, tolerance 1 dB):
      insert(:track, [loudness_lufs: -14.2, true_peak_dbtp: -1.0] ++ applied)
      below = insert(:track, [loudness_lufs: -18.0, true_peak_dbtp: -6.0] ++ applied)
      insert(:track, [loudness_lufs: -18.0, true_peak_dbtp: -1.2] ++ applied)
      %{below: below}
    end

    test "shows who is off the target and links the reachable ones to the Library", %{
      conn: conn,
      below: below
    } do
      {:ok, view, _html} = live(conn, ~p"/ajustes")
      reach = "#ajuste-reach-target_lufs"

      assert view |> element(reach <> " dl") |> render() |> text() =~
               ~r/no alvo\s+1\s+abaixo, com folga\s+1\s+no teto de pico\s+1\s/

      refute has_element?(view, reach, "acima do alvo")
      assert has_element?(view, reach, "já receberam ganho")
      assert has_element?(view, "#ajuste-card-target_lufs", "As já ajustadas ficam no nível")

      # Already-gained tracks stay out of the gain queue: this screen only reports them.
      assert Loudness.gain_pending_count() == 0
      assert has_element?(view, "#ajuste-effect-gain_tolerance_db", "0 faixas na fila do ganho")

      {:ok, library, _html} =
        view |> element("#ajuste-reach-library") |> render_click() |> follow_redirect(conn)

      assert has_element?(library, "#library-remove-gain")
      assert has_element?(library, "[id$='#{below.id}']")
      assert Loudness.gain_pending_count() == 0
      assert Tracks.get(below.id).gain_applied_db == 1.0
    end

    test "recomputes while a target is typed, without the Library link or a write", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/ajustes")

      view |> form("#ajuste-target_lufs", value: "-18") |> render_change()

      assert view |> element("#ajuste-reach-target_lufs dl") |> render() |> text() =~
               ~r/no alvo\s+2\s+acima do alvo\s+1\s+abaixo, com folga\s+0\s/

      refute has_element?(view, "#ajuste-reach-library")
      assert Loudness.target_lufs() == -14.0
    end
  end

  describe "confirmation before a save that reaches files or sets" do
    test "a cadence change names the sets it moves and waits for the yes", %{conn: conn} do
      {:ok, _} = Beatgrid.Sets.create_filled("Baile", for(_ <- 1..6, do: insert(:track)))
      {:ok, view, _html} = live(conn, ~p"/ajustes")

      view |> form("#ajuste-breather_every", value: "4") |> render_submit()

      confirm = "#ajuste-confirm-breather_every"
      assert has_element?(view, confirm <> " [role=alert]", "Move os respiros de 1 set salvo")
      assert has_element?(view, confirm <> " button[phx-click=confirm]", "Confirmar")
      refute has_element?(view, "#ajuste-save-breather_every")
      assert Beatgrid.Sets.breather_every() == 3

      view |> element(confirm <> " button[phx-click=cancel_confirm]") |> render_click()
      refute has_element?(view, confirm)
      assert has_element?(view, "#ajuste-value-breather_every[value='4']")
      assert has_element?(view, "#ajuste-save-breather_every")
      assert Beatgrid.Sets.breather_every() == 3

      view |> form("#ajuste-breather_every") |> render_submit()
      view |> element(confirm <> " button[phx-click=confirm]") |> render_click()
      assert Beatgrid.Sets.breather_every() == 4
      refute has_element?(view, confirm)
      assert has_element?(view, "#ajuste-feedback-breather_every[role=status]", "Valor salvo.")

      # Restoring the default moves the same sets: it asks too.
      view |> element("#ajuste-default-breather_every") |> render_click()
      assert has_element?(view, confirm <> " [role=alert]", "Move os respiros")
      assert Beatgrid.Sets.breather_every() == 4
      view |> element(confirm <> " button[phx-click=confirm]") |> render_click()
      assert Beatgrid.Sets.breather_every() == 3
    end

    test "typing again withdraws a pending confirmation", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/ajustes")

      view |> form("#ajuste-auto_file_confidence", value: "60") |> render_submit()
      confirm = "#ajuste-confirm-auto_file_confidence"
      assert has_element?(view, confirm, "com 60 % de confiança ou mais passam a mover arquivos")

      view |> form("#ajuste-auto_file_confidence", value: "90") |> render_change()
      refute has_element?(view, confirm)
      render_click(view, "confirm", %{"key" => "auto_file_confidence"})
      assert Settings.get(:auto_file_confidence, :default) == :default

      # Raising the bar sends less past review: no question asked.
      view |> form("#ajuste-auto_file_confidence") |> render_submit()
      assert ClassificationAI.auto_file_confidence() == 0.9
    end

    test "a target that changes the next gain run says how many files it rewrites", %{conn: conn} do
      insert(:track, loudness_lufs: -14.3, true_peak_dbtp: -6.0)
      {:ok, view, _html} = live(conn, ~p"/ajustes")

      view |> form("#ajuste-target_lufs", value: "-10") |> render_submit()

      assert has_element?(
               view,
               "#ajuste-confirm-target_lufs",
               "passa a reescrever 1 arquivo de áudio (hoje 0)"
             )

      assert Loudness.target_lufs() == -14.0
    end
  end

  test "saving an unchanged value leaves the default in effect", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ajustes")
    value = to_string(Beatgrid.Backup.keep())

    view |> form("#ajuste-backup_keep", value: value) |> render_submit()
    assert Settings.get(:backup_keep, :default) == :default
    refute has_element?(view, "#ajuste-save-backup_keep")
    refute has_element?(view, "#ajuste-feedback-backup_keep", "Valor salvo.")

    view |> form("#ajuste-backup_keep", value: "5") |> render_change()
    assert has_element?(view, "#ajuste-save-backup_keep")
    view |> form("#ajuste-backup_keep", value: value) |> render_change()
    refute has_element?(view, "#ajuste-save-backup_keep")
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

  test "an out-of-range value is rejected with the allowed range and changes nothing", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/ajustes")

    view |> form("#ajuste-instrumental_min") |> render_submit(%{"value" => "150"})

    assert has_element?(
             view,
             "#ajuste-feedback-instrumental_min[role=alert]",
             "Valor inválido. Use de 0 a 100."
           )

    assert has_element?(view, "#ajuste-instrumental_min input[aria-invalid=true]")

    assert has_element?(
             view,
             "#ajuste-value-instrumental_min[aria-describedby~='ajuste-feedback-instrumental_min']"
           )

    assert Tracks.instrumental_min() == 0.1

    # The narrowed ranges: values with no real use are refused.
    view |> form("#ajuste-target_lufs") |> render_submit(%{"value" => "0"})
    assert has_element?(view, "#ajuste-feedback-target_lufs", "Use de -18,0 a -8,0.")
    view |> form("#ajuste-auto_file_confidence") |> render_submit(%{"value" => "0"})
    assert has_element?(view, "#ajuste-feedback-auto_file_confidence", "Use de 50 a 100.")
    view |> form("#ajuste-gain_tolerance_db") |> render_submit(%{"value" => "12"})
    assert has_element?(view, "#ajuste-feedback-gain_tolerance_db", "Use de 0,1 a 3,0.")
    assert Loudness.target_lufs() == -14.0
  end

  test "drafts are independent: saving or discarding one leaves the others", %{conn: conn} do
    original_tolerance = Loudness.gain_tolerance_db()
    {:ok, view, _html} = live(conn, ~p"/ajustes")

    view |> form("#ajuste-breather_gap_s", value: "7,5") |> render_change()
    view |> form("#ajuste-gain_tolerance_db", value: "2,25") |> render_change()

    assert has_element?(view, ~s(#ajuste-value-breather_gap_s[value="7,5"]))
    assert has_element?(view, ~s(#ajuste-value-gain_tolerance_db[value="2,25"]))
    assert has_element?(view, "#ajuste-pending-breather_gap_s", "Não salvo")
    assert Beatgrid.Sets.breather_gap_s() == 3.0

    view |> form("#ajuste-breather_gap_s") |> render_submit()
    assert Beatgrid.Sets.breather_gap_s() == 7.5
    refute has_element?(view, "#ajuste-pending-breather_gap_s", "Não salvo")
    assert has_element?(view, ~s(#ajuste-value-gain_tolerance_db[value="2,25"]))

    view |> element("#ajuste-discard-gain_tolerance_db") |> render_click()
    assert has_element?(view, ~s(#ajuste-value-gain_tolerance_db[value="1,0"]))
    assert Loudness.gain_tolerance_db() == original_tolerance
    refute has_element?(view, "button[type=submit]")
  end

  test "an invalid draft and its feedback survive another field's save", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ajustes")

    view |> form("#ajuste-instrumental_min", value: "150") |> render_submit()
    view |> form("#ajuste-gold_view_threshold", value: "500.000") |> render_submit()

    assert has_element?(view, ~s(#ajuste-value-instrumental_min[value="150"][aria-invalid=true]))
    assert has_element?(view, "#ajuste-pending-instrumental_min", "Não salvo")
    assert has_element?(view, "#ajuste-feedback-instrumental_min[role=alert]", "inválido")
    assert Tracks.instrumental_min() == 0.1
    assert Beatgrid.Gold.view_threshold() == 500_000

    view |> form("#ajuste-instrumental_min", value: "20") |> render_change()
    assert has_element?(view, ~s(#ajuste-value-instrumental_min[value="20"][aria-invalid=false]))
    refute has_element?(view, "#ajuste-feedback-instrumental_min")
    view |> element("#ajuste-discard-instrumental_min") |> render_click()
    assert has_element?(view, ~s(#ajuste-value-instrumental_min[value="10"]))
    assert Tracks.instrumental_min() == 0.1
  end

  test "an empty draft stays pending and returning to the effective number clears it", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/ajustes")
    original = Beatgrid.Backup.keep()

    view |> form("#ajuste-backup_keep", value: "") |> render_change()
    assert has_element?(view, ~s(#ajuste-value-backup_keep[value=""]))
    assert has_element?(view, "#ajuste-pending-backup_keep", "Não salvo")

    view |> form("#ajuste-backup_keep", value: to_string(original)) |> render_change()
    refute has_element?(view, "#ajuste-discard-backup_keep")
    assert Beatgrid.Backup.keep() == original
  end

  test "hostile payloads are ignored, never crash the view or write a setting", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/ajustes")

    render_submit(view, "save", %{"key" => "os:cmd", "value" => "1"})
    render_click(view, "reset", %{"key" => "delete"})
    render_click(view, "confirm", %{"key" => "breather_every"})
    render_click(view, "confirm", %{"key" => "unknown"})
    render_click(view, "cancel_confirm", %{"key" => ["x"]})
    render_change(view, "draft", %{"key" => "unknown", "value" => "42"})
    render_change(view, "draft", %{"key" => "target_lufs", "value" => ["-12"]})
    render_click(view, "discard_draft", %{"key" => "unknown"})

    assert render(view) =~ "Ajustes"
    refute has_element?(view, "[id^='ajuste-discard-']")
    assert Beatgrid.Sets.breather_every() == 3
  end

  defp text(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text()
end
