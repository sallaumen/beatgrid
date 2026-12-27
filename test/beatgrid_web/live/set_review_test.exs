defmodule BeatgridWeb.SetReviewTest do
  # async: false — readiness checks files under an isolated :library_root.
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  alias Beatgrid.Library
  alias Beatgrid.Sets
  alias Beatgrid.Workers.{AnalyzeWorker, GainApplyWorker}

  @moduletag :tmp_dir

  setup :isolate_library_root

  defp on_disk(attrs) do
    track = insert(:track, Keyword.merge([status: :present, duration_ms: 180_000], attrs))
    path = Path.join(Library.library_root(), track.rel_path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "x")
    track
  end

  defp open_set(conn, tracks) do
    {:ok, set} = Sets.create_filled("Baile", tracks)
    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}")
    {set, view}
  end

  defp order(set), do: set |> Sets.tracks() |> Enum.map(& &1.id)

  describe "readiness (sets-1)" do
    test "each row says what is pending and the bar filters by reason", %{conn: conn} do
      ready = on_disk(tag_title: "Pronta", bpm_detected: 100.0)
      no_bpm = on_disk(tag_title: "Sem andamento", bpm_detected: nil)
      gone = insert(:track, status: :quarantined, tag_title: "Quarentena", bpm_detected: 100.0)
      {_set, view} = open_set(conn, [ready, no_bpm, gone])

      assert has_element?(view, "#set-health-#{no_bpm.id} [data-problem=no_bpm]")
      refute has_element?(view, "#set-health-#{ready.id} [data-problem=no_bpm]")
      assert has_element?(view, "#set-health-#{gone.id} [data-severity=blocking]")
      assert has_element?(view, "#set-track-#{ready.id}", "3:00")

      assert has_element?(view, "#set-problem-no_bpm", "1")
      assert has_element?(view, "#set-readiness-state", "1 bloqueia")
      assert has_element?(view, "#set-open-booth[data-confirm*='Quarentena']")

      view |> element("#set-problem-no_bpm") |> render_click()

      assert has_element?(view, "#set-problem-no_bpm[aria-pressed=true]")
      assert has_element?(view, "#set-track-#{ready.id}[hidden]")
      assert has_element?(view, "#set-track-#{no_bpm.id}[data-position='2']:not([hidden])")
      assert has_element?(view, "#set-filter-status", "Mostrando 1 de 3")

      view |> element("#set-filter-status button") |> render_click()
      refute has_element?(view, "#set-track-#{ready.id}[hidden]")
    end

    test "a range under a filter takes only the records on screen", %{conn: conn} do
      gone = &insert(:track, integrity_status: :missing_file, tag_title: &1)
      [first, last] = [gone.("Sem arquivo 1"), gone.("Sem arquivo 6")]
      healthy = for n <- 2..5, do: on_disk(tag_title: "Faixa #{n}")
      {set, view} = open_set(conn, [first] ++ healthy ++ [last])

      view |> element("#set-problem-missing_file") |> render_click()

      render_hook(element(view, "#set-track-scroll"), "select_range", %{
        "from" => first.id,
        "to" => last.id
      })

      assert has_element?(view, "#set-selection", "2 selecionadas")
      view |> element("#set-remove-selected") |> render_click()
      assert order(set) == Enum.map(healthy, & &1.id)
    end

    test "a set without blocked records opens the booth without asking", %{conn: conn} do
      {set, view} = open_set(conn, [on_disk(bpm_detected: 100.0)])

      assert has_element?(view, "#set-open-booth[href='/discotecagem?set=#{set.id}']")
      refute has_element?(view, "#set-open-booth[data-confirm]")
    end
  end

  describe "fixes in bulk (sets-2)" do
    test "missing BPM queues the analysis of the affected tracks only", %{conn: conn} do
      ready = on_disk(bpm_detected: 100.0)
      no_bpm = on_disk(bpm_detected: nil)
      {_set, view} = open_set(conn, [ready, no_bpm])

      view |> element("#set-problem-no_bpm") |> render_click()
      html = view |> element("#set-fix", "Detectar BPM (1)") |> render_click()

      assert html =~ "1 faixa(s) na fila de BPM e tom."
      assert_enqueued(worker: AnalyzeWorker, args: %{track_id: no_bpm.id})
      refute_enqueued(worker: AnalyzeWorker, args: %{track_id: ready.id})
    end

    test "pending gain asks before writing and goes through the backed-up worker", %{conn: conn} do
      quiet = on_disk(bpm_detected: 100.0, loudness_lufs: -20.0, true_peak_dbtp: -9.0)
      {_set, view} = open_set(conn, [quiet])

      view |> element("#set-problem-gain_pending") |> render_click()
      assert has_element?(view, "#set-fix[data-confirm*='_Backups/Gain']", "Aplicar ganho (1)")
      view |> element("#set-fix") |> render_click()

      assert [%{args: %{"track_id" => id, "batch_id" => batch}}] =
               all_enqueued(worker: GainApplyWorker)

      assert id == quiet.id
      assert is_binary(batch)
    end

    test "gain is never queued for a file that is gone", %{conn: conn} do
      quiet = [bpm_detected: 100.0, loudness_lufs: -20.0, true_peak_dbtp: -9.0]
      here = on_disk(quiet)
      gone = insert(:track, [status: :present, integrity_status: :missing_file] ++ quiet)
      {_set, view} = open_set(conn, [here, gone])

      view |> element("#set-problem-gain_pending") |> render_click()
      view |> element("#set-fix") |> render_click()

      assert [%{args: %{"track_id" => id}}] = all_enqueued(worker: GainApplyWorker)
      assert id == here.id
    end

    test "a recording is replaced in its seat from the search", %{conn: conn} do
      a = on_disk(tag_title: "Abre")
      broken = insert(:track, status: :quarantined, tag_title: "Quebrada")
      c = on_disk(tag_title: "Fecha")
      better = on_disk(tag_title: "Gravação boa")
      {set, view} = open_set(conn, [a, broken, c])

      view
      |> element("#set-row-menu-#{broken.id} button[phx-click=replace_start]")
      |> render_click()

      assert has_element?(view, "#set-replacing", "posição 2")
      view |> form("#track-search", %{q: "Gravação"}) |> render_change()
      assert has_element?(view, "#set-search-action-#{a.id}") == false

      html =
        view |> element("#set-search-action-#{better.id}", "Trocar por esta") |> render_click()

      assert html =~ "Gravação trocada"
      assert order(set) == [a.id, better.id, c.id]
      refute has_element?(view, "#set-replacing")
    end

    test "a recording already in the set cannot take another seat", %{conn: conn} do
      [a, b] = [on_disk(tag_title: "Uma"), on_disk(tag_title: "Outra")]
      {set, view} = open_set(conn, [a, b])

      render_click(view, "replace_start", %{"set_id" => set.id, "track" => a.id})
      html = render_click(view, "replace", %{"set_id" => set.id, "track" => b.id})

      assert html =~ "já está neste set"
      assert order(set) == [a.id, b.id]
    end
  end

  describe "order (sets-3)" do
    setup %{conn: conn} do
      tracks = for n <- 1..6, do: on_disk(tag_title: "Faixa #{n}")
      {set, view} = open_set(conn, tracks)
      %{set: set, view: view, ids: Enum.map(tracks, & &1.id)}
    end

    test "a dropped row lands on the drop line", %{set: set, view: view, ids: [a, b, c, d, e, f]} do
      drop = %{"set_id" => set.id, "track" => e, "anchor" => b, "after" => false}
      render_hook(element(view, "#set-track-scroll"), "drop", drop)
      assert order(set) == [a, e, b, c, d, f]

      render_hook(element(view, "#set-track-scroll"), "drop", %{
        drop
        | "track" => a,
          "anchor" => f,
          "after" => true
      })

      assert order(set) == [e, b, c, d, f, a]
    end

    test "a selection moves as a block, by drop or by position", %{
      set: set,
      view: view,
      ids: [a, b, c, d, e, f]
    } do
      view |> element("#set-select-#{b}") |> render_click()
      render_hook(element(view, "#set-track-scroll"), "select_range", %{"from" => b, "to" => c})
      assert has_element?(view, "#set-selection", "2 selecionadas")
      assert has_element?(view, "#set-select-#{c}[checked]")

      drop = %{"set_id" => set.id, "track" => c, "anchor" => f, "after" => true}
      render_hook(element(view, "#set-track-scroll"), "drop", drop)
      assert order(set) == [a, d, e, f, b, c]

      view |> form("#set-selection", %{position: "1"}) |> render_submit()
      assert order(set) == [b, c, a, d, e, f]
      assert has_element?(view, "#set-selection", "2 selecionadas")

      html = view |> form("#set-selection", %{position: "9"}) |> render_submit()
      assert html =~ "Escolha uma posição de 1 a 5."
      assert order(set) == [b, c, a, d, e, f]
    end

    test "the trio header selects its three records", %{view: view, ids: [a, b, c, d | _]} do
      view |> element("#set-trio-1 button[phx-click=select_trio]") |> render_click()

      for id <- [a, b, c], do: assert(has_element?(view, "#set-select-#{id}[checked]"))
      refute has_element?(view, "#set-select-#{d}[checked]")
    end

    test "removing asks nothing and can be undone in place", %{
      set: set,
      view: view,
      ids: [a, b, c, d, e, f] = ids
    } do
      view |> element("#set-row-menu-#{b} button[phx-click=remove]") |> render_click()
      assert order(set) == [a, c, d, e, f]
      assert has_element?(view, "#set-removed", "Faixa removida do set.")

      view |> element("#set-undo-remove") |> render_click()
      assert order(set) == ids
      refute has_element?(view, "#set-removed")

      for id <- [c, e], do: view |> element("#set-select-#{id}") |> render_click()
      view |> element("#set-remove-selected") |> render_click()
      assert order(set) == [a, b, d, f]
      assert has_element?(view, "#set-removed", "2 faixas removidas do set.")
      refute has_element?(view, "#set-selection")

      view |> element("#set-undo-remove") |> render_click()
      assert order(set) == ids
    end

    test "an earlier undo or dismissal cannot consume the next removal of the same track", %{
      set: set,
      view: view,
      ids: [a, b, c, d, e, f] = ids
    } do
      remove = "#set-row-menu-#{b} button[phx-click=remove]"
      view |> element(remove) |> render_click()

      token =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#set-undo-remove")
        |> LazyHTML.attribute("phx-value-token")
        |> List.first()

      stale = %{"set_id" => set.id, "token" => token}
      view |> element("#set-undo-remove") |> render_click()
      view |> element(remove) |> render_click()
      render_click(view, "undo_remove", stale)
      assert order(set) == [a, c, d, e, f]
      assert is_binary(token)
      render_click(view, "dismiss_removed", stale)
      assert has_element?(view, "#set-undo-remove")

      view |> element("#set-undo-remove") |> render_click()
      assert order(set) == ids
    end

    test "undo restores only the seats this batch actually removed, including the latest transition",
         %{
           set: set,
           view: view,
           ids: [a, b, c, d, e, f]
         } do
      for id <- [b, d], do: view |> element("#set-select-#{id}") |> render_click()

      # Another writer removed B and moved D before its broadcast reached the editor.
      tracks = Map.new(Sets.tracks(set), &{&1.id, &1})
      Sets.clear_quiet(set)
      for id <- [a, c, e, f], do: {:ok, _} = Sets.append_quiet(set, tracks[id])
      learned = %{"enabled" => true, "type" => "echo", "learned_from_ms" => 110_000}
      {:ok, _} = Sets.append_quiet(set, tracks[d], "pico", learned)
      expected = Sets.entries(set)

      view |> element("#set-remove-selected") |> render_click()
      assert order(set) == [a, c, e, f]
      assert has_element?(view, "#set-removed", "Faixa removida do set.")
      view |> element("#set-undo-remove") |> render_click()
      assert order(set) == [a, c, e, f, d]
      assert Sets.entries(set) == expected
    end

    test "undo refuses a newer order before its notification arrives", %{
      set: set,
      view: view,
      ids: [a, b, c, d, e, f]
    } do
      view |> element("#set-row-menu-#{b} button[phx-click=remove]") |> render_click()
      tracks = Map.new(Sets.tracks(set), &{&1.id, &1})
      Sets.clear_quiet(set)
      for id <- [c, a, d, e, f], do: {:ok, _} = Sets.append_quiet(set, tracks[id])
      Sets.subscribe_set(set.id)

      html = view |> element("#set-undo-remove") |> render_click()
      assert order(set) == [c, a, d, e, f]
      assert html =~ "A ordem do set mudou"
      assert has_element?(view, "#set-track-#{c}[data-position='1']")
      refute has_element?(view, "#set-undo-remove")
      refute_received {:set_changed, _}
    end

    test "duplicate notifications preserve undo until another tab changes the order", %{
      conn: conn,
      set: set,
      view: view,
      ids: [a, b, c, d, e, f]
    } do
      {:ok, booth, _} = live(conn, ~p"/discotecagem?set=#{set.id}")
      render_click(booth, "play_set", %{})
      assert_push_event(booth, "dj_load", %{deck: "a"})

      view |> element("#set-row-menu-#{b} button[phx-click=remove]") |> render_click()
      send(view.pid, {:set_changed, set.id})
      assert has_element?(view, "#set-undo-remove")
      assert has_element?(booth, "#dj-queue-track-#{c} [data-queue-state=next]")

      render_hook(booth, "queue_move", %{"set_id" => set.id, "track_id" => d, "to" => "2"})
      assert order(set) == [a, d, c, e, f]
      assert has_element?(view, "#set-track-#{d}[data-position='2']")
      refute has_element?(view, "#set-undo-remove")
      assert has_element?(booth, "#dj-queue-track-#{a}[aria-current=step]")
      assert has_element?(booth, "#dj-queue-track-#{d} [data-queue-state=next]")
      refute_push_event(booth, "dj_load", %{})
    end

    test "the keyboard moves a row one place and the menu sends it to the ends", %{
      set: set,
      view: view,
      ids: [a, b, c, d, e, f]
    } do
      move = %{"set_id" => set.id, "track" => c, "dir" => "up"}
      render_hook(element(view, "#set-track-scroll"), "move", move)
      assert order(set) == [a, c, b, d, e, f]

      view |> element("#set-row-menu-#{c} button[phx-value-dir=bottom]") |> render_click()
      assert order(set) == [a, b, d, e, f, c]
      assert has_element?(view, "#set-row-menu-#{c} button[phx-value-dir=bottom][disabled]")
      refute has_element?(view, "#set-track-#{c} button[phx-value-dir=up]")
    end
  end

  describe "passages (sets-4)" do
    test "a passage reads its jumps and the risky ones can be isolated", %{conn: conn} do
      calm =
        on_disk(tag_title: "Calma", bpm_manual: 100.0, camelot_manual: "8A", loudness_lufs: -10.0)

      near =
        on_disk(
          tag_title: "Vizinha",
          bpm_manual: 102.0,
          camelot_manual: "9A",
          loudness_lufs: -10.5
        )

      loud =
        on_disk(tag_title: "Alta", bpm_manual: 126.0, camelot_manual: "3B", loudness_lufs: -6.0)

      tail =
        on_disk(tag_title: "Fim", bpm_manual: 126.0, camelot_manual: "3B", loudness_lufs: -6.0)

      {_set, view} = open_set(conn, [calm, near, loud, tail])

      calm_pair = "[data-passage-controls='#{near.id}']"
      # A calm passage says nothing the rows and the tape already show, until it is opened.
      assert has_element?(view, "#{calm_pair}:not([data-risk])")
      refute has_element?(view, calm_pair, "BPM")
      refute has_element?(view, calm_pair, "LU")

      risky_pair = "[data-passage-controls='#{loud.id}'][data-risk]"
      assert has_element?(view, risky_pair, "+24 BPM")
      assert has_element?(view, risky_pair, "salto · +4.5 LU")
      refute has_element?(view, risky_pair, "tom fora")

      view |> element("#set-risky-passages", "1 de atenção") |> render_click()

      assert has_element?(view, "#set-track-#{calm.id}[hidden]")
      assert has_element?(view, "#set-track-#{tail.id}[hidden]")
      refute has_element?(view, "#set-track-#{near.id}[hidden]")
      refute has_element?(view, "#set-track-#{loud.id}[hidden]")
    end
  end

  describe "Meus sets (sets-5)" do
    test "each set shows its size and pending seats; empty ones are grouped", %{conn: conn} do
      {:ok, big} = Sets.create_filled("Forró grande", [on_disk([]), on_disk([])])
      gone = insert(:track, status: :quarantined, duration_ms: 60_000)
      {:ok, sick} = Sets.create_filled("Água doente", [gone])
      {:ok, empty} = Sets.create("Rascunho")
      {:ok, view, _html} = live(conn, ~p"/set/#{big.id}")

      assert has_element?(view, "#set-choice-#{big.id} [data-set-size]", "2 · 6 min")
      assert has_element?(view, "#set-choice-#{sick.id} [data-set-pending=blocking]", "1")
      assert has_element?(view, "#set-empties-toggle[aria-expanded=false]", "Vazios · 1")
      assert has_element?(view, "#set-empties-list[hidden] #set-choice-#{empty.id}")

      view |> form("#set-filter", %{q: "agua"}) |> render_change()
      assert has_element?(view, "#set-choice-#{sick.id}")
      refute has_element?(view, "#set-choice-#{big.id}")

      view |> form("#set-filter", %{q: ""}) |> render_change()
      html = view |> element("button[phx-click=sort_sets][phx-value-by=name]") |> render_click()
      at = fn set -> html |> :binary.match("set-choice-#{set.id}") |> elem(0) end
      assert at.(sick) < at.(big)
    end

    test "a set filled in another window is listed with its tracks, not as empty", %{conn: conn} do
      {:ok, open} = Sets.create_filled("Aberto", [on_disk([])])
      {:ok, view, _html} = live(conn, ~p"/set/#{open.id}")

      {:ok, other} = Sets.create_filled("De outra janela", [on_disk([]), on_disk([])])

      assert has_element?(view, "#set-choice-#{other.id} [data-set-size]", "2 · 6 min")
      refute has_element?(view, "#set-empties-toggle")
    end

    test "a listed set is duplicated or deleted without opening it", %{conn: conn} do
      {:ok, open} = Sets.create_filled("Aberto", [on_disk([])])
      {:ok, other} = Sets.create_filled("Outro", [on_disk([])])
      {:ok, view, _html} = live(conn, ~p"/set/#{open.id}")

      html = render_click(view, "duplicate_listed", %{"id" => other.id})
      assert html =~ "Cópia criada"
      assert length(Sets.list()) == 3
      assert has_element?(view, "#set-choice-#{open.id}[aria-current=page]")

      view
      |> element("#set-choice-#{other.id} + div button[phx-click=delete_listed]")
      |> render_click()

      assert Sets.get(other.id) == nil
      refute has_element?(view, "#set-choice-#{other.id}")
      assert has_element?(view, "#set-choice-#{open.id}[aria-current=page]")
    end

    test "empty cleanup only touches the filtered empty group and keeps the open draft", %{
      conn: conn
    } do
      {:ok, active} = Sets.create("Ensaio aberto")
      {:ok, visible} = Sets.create("Ensaio de sábado")
      {:ok, hidden} = Sets.create("Sexta-feira")
      {:ok, view, _} = live(conn, ~p"/set/#{active.id}")
      view |> form("#set-filter", %{q: "ensaio"}) |> render_change()
      view |> element("#set-empties-toggle") |> render_click()
      assert has_element?(view, "#set-empties-toggle", "Vazios · 1")
      assert has_element?(view, "#set-empties-list #set-choice-#{visible.id}")

      view |> element("#set-delete-empties") |> render_click()

      refute Sets.get(visible.id)
      assert Sets.get(active.id)
      assert Sets.get(hidden.id)
      assert has_element?(view, "#set-choice-#{active.id}[aria-current=page]")
    end

    test "a delayed cleanup cannot delete a draft absent from the confirmed list", %{conn: conn} do
      {:ok, current} = Sets.create_filled("Aberto", [on_disk([])])
      {:ok, confirmed} = Sets.create("Ensaio")
      {:ok, later} = Sets.create("Outro dia")
      {:ok, view, _} = live(conn, ~p"/set/#{current.id}")
      view |> element("#set-empties-toggle") |> render_click()

      render_click(view, "delete_empty_sets", %{"ids" => confirmed.id})
      refute Sets.get(confirmed.id)
      assert Sets.get(later.id)
    end

    test "cleanup checks for a new member after acquiring the set lock", %{conn: conn} do
      {:ok, keep} = Sets.create_filled("Em uso", [on_disk([])])
      {:ok, late} = Sets.create("Último pedido")
      requested = on_disk([])
      {:ok, view, _} = live(conn, ~p"/set/#{keep.id}")
      view |> element("#set-empties-toggle") |> render_click()

      # Inject the result of a competing append exactly at lock acquisition,
      # using the sandbox connection rather than timing a second process.
      handler = {__MODULE__, make_ref()}
      opts = {view.pid, handler, late, requested, self()}
      :ok = :telemetry.attach(handler, [:beatgrid, :repo, :query], &fill_at_lock/4, opts)
      on_exit(fn -> :telemetry.detach(handler) end)

      view |> element("#set-delete-empties") |> render_click()
      assert_received :added
      assert order(late) == [requested.id]
    end

    test "Excluir vazios keeps a set that got tracks in the meantime", %{conn: conn} do
      {:ok, keep} = Sets.create_filled("Com faixas", [on_disk([])])
      {:ok, empty} = Sets.create("Vazio")
      {:ok, late} = Sets.create("Encheu depois")
      {:ok, view, _html} = live(conn, ~p"/set/#{keep.id}")
      {:ok, _} = Sets.append_quiet(late, on_disk([]))

      view |> element("#set-empties-toggle") |> render_click()
      view |> element("#set-delete-empties") |> render_click()

      assert Sets.get(empty.id) == nil
      assert Sets.get(late.id)
      assert Sets.get(keep.id)
    end
  end

  defp fill_at_lock(_, _, %{query: query}, {owner, handler, set, track, test}) do
    if self() == owner and query =~ ~s(FROM "rec_sets") and query =~ "FOR UPDATE" do
      :telemetry.detach(handler)
      {:ok, _} = Sets.append_quiet(set, track)
      send(test, :added)
    end
  end

  describe "header and rail (sets-6)" do
    test "the closed rail is a strip of named icons that opens a panel", %{conn: conn} do
      {_set, view} = open_set(conn, [on_disk([])])

      assert has_element?(
               view,
               "#set-panel-toggle-plan[aria-expanded=false][title='Planejar set']"
             )

      refute has_element?(view, "#set-workbench form#track-search")

      view |> element("#set-panel-toggle-search") |> render_click()
      assert has_element?(view, "#set-panel-toggle-search[aria-expanded=true]")
      assert has_element?(view, "#track-search")
    end

    test "Mais groups the set actions and keeps Excluir apart", %{conn: conn} do
      {set, view} = open_set(conn, [on_disk([]), on_disk([])])
      tools = "#set-tools-#{set.id}"

      assert has_element?(view, "#{tools} summary", "Mais")
      assert has_element?(view, "#{tools} [role=group][aria-label=Ordem] button", "Remixar")

      assert has_element?(
               view,
               "#{tools} [role=group][aria-label=Arquivo] button",
               "Exportar M3U"
             )

      refute has_element?(view, "#{tools} [role=group] button[phx-click=delete_set]")

      assert has_element?(
               view,
               "#{tools} button[phx-click=delete_set][data-confirm]",
               "Excluir set"
             )
    end
  end
end
