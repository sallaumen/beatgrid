defmodule BeatgridWeb.MaintenanceLiveTest do
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Phoenix.LiveViewTest
  import Beatgrid.Factory
  import Mox

  alias Beatgrid.Library.Tracks
  alias Beatgrid.Operations

  alias Beatgrid.Workers.{
    DbBackupWorker,
    DownloadWorker,
    EnrichWorker,
    GainApplyWorker,
    LoudnessWorker,
    MarkerAnalyzeWorker,
    UndoBatchWorker,
    VocalReviewWorker
  }

  setup :set_mox_global
  setup :isolate_library_root

  test "the repertoire links to a separate maintenance workspace", %{conn: conn} do
    {:ok, repertoire, _html} = live(conn, ~p"/painel")

    assert has_element?(repertoire, "#dashboard-gaps")
    refute has_element?(repertoire, "button[phx-click=analyze_library]")

    assert {:error, {:live_redirect, %{to: "/manutencao"}}} =
             repertoire
             |> element("#repertoire-maintenance", "Manutenção da biblioteca")
             |> render_click()

    {:ok, maintenance, _html} = live(conn, ~p"/manutencao")
    assert has_element?(maintenance, "h1", "Manutenção")
    assert has_element?(maintenance, "button[phx-click=analyze_library]")
    refute has_element?(maintenance, "#dashboard-gaps")
    assert has_element?(maintenance, "header a[href='/jobs']", "Ver fila de tarefas")

    for section <-
          ~w(maintenance-audio maintenance-volume maintenance-enrichment maintenance-backup) do
      assert has_element?(
               maintenance,
               "nav a[href='##{section}'][data-maintenance-link='#{section}']"
             )

      assert has_element?(maintenance, "##{section}[data-maintenance-group][tabindex='-1']")
    end

    assert {:error, {:live_redirect, %{to: "/ajustes"}}} =
             maintenance
             |> element("#maintenance-ajustes")
             |> render_click()
  end

  test "maintenance links to the exact worker without requesting an operation", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/manutencao")

    for {id, worker} <- [
          {"maintenance-analysis", "AnalyzeWorker"},
          {"maintenance-markers", "MarkerAnalyzeWorker"},
          {"maintenance-loudness", "LoudnessWorker"},
          {"maintenance-gain", "GainApplyWorker"},
          {"maintenance-enrichment", "EnrichWorker"},
          {"maintenance-database", "DbBackupWorker"}
        ] do
      assert has_element?(
               view,
               "##{id} a[href='/jobs?worker=#{worker}']",
               "Ver tarefas"
             )
    end

    # EnrichWorker covers pending, rare and single-track enrichment; its link
    # belongs to the shared group, not an operation-specific subset.
    refute has_element?(view, "#maintenance-youtube a[href^='/jobs?worker=']")
    refute has_element?(view, "#maintenance-rare a[href^='/jobs?worker=']")

    assert {:error, {:live_redirect, %{to: "/jobs?worker=GainApplyWorker"}}} =
             view
             |> element("#maintenance-gain a", "Ver tarefas")
             |> render_click()

    refute_enqueued(worker: GainApplyWorker)
  end

  test "Mapear marcadores enqueues a worker per unmapped present track", %{conn: conn} do
    insert(:track, status: :present, rel_path: "u1.mp3", cue_points: [])
    insert(:track, status: :present, rel_path: "u2.mp3", cue_points: [])

    {:ok, view, html} = live(conn, ~p"/manutencao")
    assert html =~ "Mapear faltantes (2)"

    assert has_element?(
             view,
             "#maintenance-markers [role=progressbar][aria-valuenow='0'][aria-valuemax='2']"
           )

    assert has_element?(view, "button[phx-click=remap_markers][data-confirm]")

    html = view |> element("button", "Mapear faltantes") |> render_click()

    assert html =~ "Mapeando marcadores de 2 faixa"
    # both queued → the remap button flips to its busy state
    assert html =~ "Mapeamento em andamento…"
    assert_enqueued(worker: MarkerAnalyzeWorker)
  end

  @tag :tmp_dir
  test "Transcrever letras queues every present recording that has no lyrics yet", %{
    conn: conn,
    tmp_dir: root
  } do
    track = insert(:track, status: :present, rel_path: "voz.mp3")
    File.write!(Path.join(root, track.rel_path), "fixture")

    {:ok, view, html} = live(conn, ~p"/manutencao")
    assert html =~ "Transcrever faltantes (1)"

    html = view |> element("button[phx-click=transcribe_lyrics]") |> render_click()

    assert html =~ "1 faixa(s) na fila de letras"
    assert_enqueued(worker: VocalReviewWorker, args: %{track_id: track.id})
  end

  @tag :tmp_dir
  test "Transcrever letras says when a recording could not be queued", %{
    conn: conn,
    tmp_dir: root
  } do
    track = insert(:track, status: :present, rel_path: "voz.mp3")
    File.write!(Path.join(root, track.rel_path), "fixture")
    {:ok, view, _html} = live(conn, ~p"/manutencao")

    Mimic.stub(VocalReviewWorker, :enqueue, fn _ -> {:error, :refused} end)
    Mimic.allow(VocalReviewWorker, self(), view.pid)

    html = view |> element("button[phx-click=transcribe_lyrics]") |> render_click()

    assert html =~ "1 faixa(s) não entraram na fila de letras"
    refute html =~ "já têm letra transcrita"
  end

  @tag :tmp_dir
  test "the lyrics counter moves as each transcription is saved", %{conn: conn, tmp_dir: root} do
    track = insert(:track, status: :present, rel_path: "voz.mp3")
    File.write!(Path.join(root, track.rel_path), "fixture")
    {:ok, view, html} = live(conn, ~p"/manutencao")
    assert html =~ "Transcrever faltantes (1)"

    expect(Beatgrid.Audio.LyricTranscriberMock, :transcribe, fn _ ->
      {:ok, [%{"ms" => 1_000, "label" => "Na pista"}]}
    end)

    {:ok, _job} = Beatgrid.VocalReview.enqueue(track)
    assert %{success: 1} = Oban.drain_queue(queue: :lyrics)
    assert render(view) =~ "Transcrever faltantes (0)"
  end

  test "the maintenance workspace enqueues a library analysis", %{conn: conn} do
    insert(:track, status: :present)

    {:ok, view, html} = live(conn, ~p"/manutencao")
    assert html =~ "Preparação de áudio"
    assert html =~ "Análise de áudio local"

    assert has_element?(
             view,
             "#maintenance-analysis [role=progressbar][aria-valuenow='0'][aria-valuemax='1']"
           )

    html = view |> element("button[phx-click=analyze_library]") |> render_click()
    assert html =~ "1 faixa(s) enfileirada(s)"

    # nothing new is created while that job waits, and the note says why
    html = view |> element("button[phx-click=analyze_library]") |> render_click()
    assert html =~ "As faixas sem análise já estão na fila."
    refute html =~ "enfileirada(s)"
  end

  test "the maintenance workspace enqueues a loudness analysis", %{conn: conn} do
    insert(:track, status: :present, loudness_lufs: nil)

    {:ok, view, html} = live(conn, ~p"/manutencao")
    assert html =~ "Loudness (LUFS)"

    view |> element("button[phx-click=analyze_loudness]") |> render_click()
    assert_enqueued(worker: LoudnessWorker)
  end

  test "the maintenance workspace enqueues pending gain application", %{conn: conn} do
    eligible =
      insert(:track,
        status: :present,
        loudness_lufs: -20.0,
        true_peak_dbtp: -8.0,
        loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
      )

    _inside_tolerance =
      insert(:track,
        status: :present,
        loudness_lufs: -14.5,
        true_peak_dbtp: -6.0,
        loudness_attempted_at: ~U[2026-01-01 00:00:00Z]
      )

    {:ok, view, html} = live(conn, ~p"/manutencao")
    assert html =~ "Aplicar ganho (1)"
    assert has_element?(view, "button[phx-click=apply_gain][data-confirm*='1']")
    assert has_element?(view, "button[phx-click=apply_gain][phx-disable-with='Enfileirando…']")

    html = view |> element("button[phx-click=apply_gain]") |> render_click()

    assert html =~ "1 faixa(s) na fila para ajuste de ganho"
    assert_enqueued(worker: GainApplyWorker, args: %{track_id: eligible.id})
  end

  @tag :tmp_dir
  test "a partly retained gain batch restores the available track and reports the missing backup",
       %{conn: conn, tmp_dir: root} do
    rel_path = "_Inbox/restorable.mp3"
    backup_rel = "_Backups/Gain/batch/_Inbox/restorable.mp3"
    write_file(root, rel_path, "gain-applied-audio")
    write_file(root, backup_rel, "original-audio")

    track =
      insert(:track,
        status: :present,
        rel_path: rel_path,
        loudness_lufs: -14.0,
        true_peak_dbtp: -2.0,
        gain_applied_db: 6.0,
        gain_applied_at: ~U[2026-01-01 00:00:00Z]
      )

    batch_id = Ecto.UUID.generate()

    {:ok, _op} =
      Operations.record(%{
        track_id: track.id,
        kind: :gain,
        from: "6.0",
        to: backup_rel,
        batch_id: batch_id
      })

    missing = insert(:track, rel_path: "_Inbox/missing-backup.mp3")
    write_file(root, missing.rel_path, "keep this audio")

    assert {:ok, _} =
             Operations.record(%{
               track_id: missing.id,
               batch_id: batch_id,
               kind: :gain,
               from: "4.0",
               to: "_Backups/Gain/pruned.mp3"
             })

    expect(Beatgrid.Audio.LoudnessMock, :measure, fn path ->
      assert File.read!(path) == "original-audio"
      {:ok, %{lufs: -20.0, true_peak: -8.0, lra: 4.0}}
    end)

    {:ok, view, html} = live(conn, ~p"/manutencao")
    assert html =~ "Desfazer último ajuste de ganho"

    assert has_element?(
             view,
             "button[phx-click=restore_gain_backup][data-confirm*='ainda têm backup']"
           )

    html = view |> element("button[phx-click=restore_gain_backup]") |> render_click()

    assert html =~ "Restaurando os originais em segundo plano"
    assert File.read!(Path.join(root, rel_path)) == "gain-applied-audio"

    # another screen's undo is not this batch's result
    send(view.pid, {:batch_undone, %{batch_id: Ecto.UUID.generate(), undone: 3, failed: 0}})
    refute render(view) =~ "Áudio original restaurado"

    assert [job] = all_enqueued(worker: UndoBatchWorker)

    send(view.pid, {:batch_undo_failed, %{batch_id: job.args["batch_id"], reason: "boom"}})
    assert render(view) =~ "A restauração parou antes de terminar"
    view |> element("button[phx-click=restore_gain_backup]") |> render_click()

    assert :ok = perform_job(UndoBatchWorker, job.args)

    assert render(view) =~ "Áudio original restaurado em 1 faixa(s). Falha em 1."
    assert File.read!(Path.join(root, missing.rel_path)) == "keep this audio"
    assert File.read!(Path.join(root, rel_path)) == "original-audio"
    refute has_element?(view, "button[phx-click=restore_gain_backup]")
  end

  @tag :tmp_dir
  test "an open gain restore follows its requested batch when a newer batch appears", %{
    conn: conn,
    tmp_dir: root
  } do
    track = insert(:track)
    first = Ecto.UUID.generate()
    second = Ecto.UUID.generate()
    rel = "_Backups/Gain/#{first}/track.mp3"
    write_file(root, rel, "original")

    {:ok, earlier} =
      Operations.record(%{track_id: track.id, kind: :gain, to: rel, batch_id: first})

    earlier
    |> Ecto.Changeset.change(inserted_at: ~U[2020-01-01 00:00:00Z])
    |> Beatgrid.Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/manutencao")
    view |> element("button[phx-click=restore_gain_backup]") |> render_click()
    assert_enqueued(worker: UndoBatchWorker, args: %{batch_id: first})

    rel = "_Backups/Gain/#{second}/track.mp3"
    write_file(root, rel, "original")
    {:ok, _} = Operations.record(%{track_id: track.id, kind: :gain, to: rel, batch_id: second})
    send(view.pid, {:loudness_tick})
    Operations.broadcast_undone(%{batch_id: second, undone: 3, failed: 0})
    refute render(view) =~ "restaurado em 3 faixa(s)"
    Operations.broadcast_undone(%{batch_id: first, undone: 1, failed: 0})
    assert render(view) =~ "Áudio original restaurado em 1 faixa(s)"
  end

  test "the YouTube panel delegates download history to import review", %{conn: conn} do
    {:ok, job} = DownloadWorker.enqueue("https://youtu.be/ZvODpklNB2c")
    job |> Ecto.Changeset.change(state: "discarded") |> Beatgrid.Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/manutencao")
    assert has_element?(view, "#maintenance-youtube a[href='/importados']", "Conferir links")
    refute has_element?(view, "#maintenance-enrichment a[href*='worker=DownloadWorker']")
    refute has_element?(view, "#maintenance-youtube a[href^='/jobs']")

    assert has_element?(
             view,
             "#maintenance-enrichment a[href='/jobs?worker=EnrichWorker']",
             "Ver tarefas"
           )

    refute Map.has_key?(Beatgrid.Dashboard.maintenance_snapshot(), :youtube_failed)
    assert {:ok, %{youtube_pending: _} = assigns} = Beatgrid.Dashboard.refresh(:youtube_tick)
    refute Map.has_key?(assigns, :youtube_failed)
  end

  test "enriching pending YouTube imports enqueues an EnrichWorker batch job", %{conn: conn} do
    insert(:track, status: :present, genre_folder: nil, soundcharts_song_id: nil)

    {:ok, view, _html} = live(conn, ~p"/manutencao")
    view |> element("button[phx-click=enrich_youtube]") |> render_click()

    assert_enqueued(worker: EnrichWorker, args: %{scope: "pending"})
    # The progress bar shows while the batch is queued/running.
    assert render(view) =~ "Enriquecendo"
  end

  test "an enrich-progress :done event updates the note and pending count live",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/manutencao")
    assert has_element?(view, "#maintenance-youtube p", "Pendentes de enriquecimento: 0")

    # A still-pending track exists when the batch finishes (its count is re-read).
    insert(:track, status: :present, genre_folder: nil, soundcharts_song_id: nil)

    send(
      view.pid,
      {:enrich_progress,
       %{scope: "pending", status: :done, done: 3, total: 3, resolved: 2, budget_exhausted: false}}
    )

    html = render(view)
    assert html =~ "3 enriquecida(s) (2 com match)"
    assert has_element?(view, "#maintenance-youtube p", "Pendentes de enriquecimento: 1")
  end

  test "an enrich-progress :done event with budget exhausted notes the exhausted quota",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/manutencao")

    send(
      view.pid,
      {:enrich_progress,
       %{scope: "pending", status: :done, done: 1, total: 5, resolved: 0, budget_exhausted: true}}
    )

    assert render(view) =~ "cota esgotada"
  end

  test "done: 0 with budget exhausted reads as 'cota esgotada', NOT 'nada pendente'",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/manutencao")

    # Halted on the very first track because there was no quota — there ARE pending
    # tracks (total: 174), so it must not claim "nada pendente".
    send(
      view.pid,
      {:enrich_progress,
       %{
         scope: "pending",
         status: :done,
         done: 0,
         total: 174,
         resolved: 0,
         budget_exhausted: true
       }}
    )

    html = render(view)
    assert html =~ "Cota do Soundcharts esgotada"
    refute html =~ "Nada pendente"
  end

  test "a youtube tick refreshes the pending-enrichment count live", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/manutencao")
    assert has_element?(view, "#maintenance-youtube p", "Pendentes de enriquecimento: 0")

    insert(:track, status: :present, genre_folder: nil, soundcharts_song_id: nil)
    send(view.pid, {:youtube_tick})

    assert has_element?(view, "#maintenance-youtube p", "Pendentes de enriquecimento: 1")
  end

  test "botão das raras enfileira EnrichWorker scope rare", %{conn: conn} do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    insert(:track,
      status: :present,
      soundcharts_song_id: nil,
      genre_folder: nil,
      sc_attempted_at: now
    )

    {:ok, view, html} = live(conn, ~p"/manutencao")
    assert html =~ "Soundcharts não achou"

    view |> element("button[phx-click=enrich_rare]") |> render_click()
    assert_enqueued(worker: Beatgrid.Workers.EnrichWorker, args: %{scope: "rare"})
  end

  test "an analysis tick refreshes the progress counts live", %{conn: conn} do
    track = insert(:track, status: :present)

    {:ok, view, _html} = live(conn, ~p"/manutencao")

    assert has_element?(
             view,
             "#maintenance-analysis [role=progressbar][aria-valuenow='0'][aria-valuemax='1']"
           )

    {:ok, _} =
      Tracks.update(track, %{analyzed_at: ~U[2026-01-01 00:00:00Z], beat_times_ms: [500, 1000]})

    send(view.pid, {:analysis_tick})

    assert has_element?(
             view,
             "#maintenance-analysis [role=progressbar][aria-valuenow='1'][aria-valuemax='1']"
           )

    assert has_element?(view, "#maintenance-analysis p", "Completo")
  end

  @tag :tmp_dir
  test "the backup action queues a dump and exposes the restore command", %{
    conn: conn,
    tmp_dir: root
  } do
    {:ok, view, _html} = live(conn, ~p"/manutencao")
    assert has_element?(view, "#maintenance-database p", "Nenhum backup criado")

    view |> element("button[phx-click=db_backup]") |> render_click()
    assert_enqueued(worker: DbBackupWorker)

    write_file(root, "_Backups/DB/beatgrid-fixture.dump", "backup")
    send(view.pid, {:backup_tick})

    assert has_element?(
             view,
             "#backup-history summary[aria-label='Comando para restaurar beatgrid-fixture.dump']"
           )

    assert has_element?(
             view,
             "#maintenance-database details > .booth-panel textarea[readonly]",
             "pg_restore -W"
           )

    assert has_element?(view, "#maintenance-database details textarea", "beatgrid-fixture.dump")
    refute has_element?(view, "#maintenance-database details textarea", "PGPASSWORD=")
  end

  @tag :tmp_dir
  test "retained database copies expose their own manual commands and disappear after pruning", %{
    conn: conn,
    tmp_dir: root
  } do
    older = "_Backups/DB/beatgrid-baile d'água.dump"
    newest = "_Backups/DB/beatgrid-junho.dump"
    write_file(root, older, "older")
    write_file(root, newest, "newest")
    write_file(root, "_Backups/DB/beatgrid-empty.dump", "")
    File.mkdir!(Path.join(root, "_Backups/DB/beatgrid-directory.dump"))
    File.ln_s!("removed.dump", Path.join(root, "_Backups/DB/beatgrid-vanished.dump"))

    File.touch!(Path.join(root, older), 1_700_000_000)
    File.touch!(Path.join(root, newest), 1_700_003_600)

    {:ok, view, _} = live(conn, ~p"/manutencao")
    assert has_element?(view, "#backup-history-toggle", "2 cópias")
    assert has_element?(view, "#backup-history li:first-child summary", "beatgrid-junho.dump")
    old_row = "#backup-history li:last-child"
    assert has_element?(view, old_row <> " time[datetime='2023-11-14T22:13:20Z']")
    command = Beatgrid.Backup.restore_command(%{path: Path.join(root, older)})
    assert has_element?(view, old_row <> " textarea[readonly]", command)
    refute has_element?(view, old_row <> " textarea[readonly]", newest)
    refute_enqueued(worker: DbBackupWorker)

    File.rm!(Path.join(root, older))
    send(view.pid, {:backup_tick})
    assert has_element?(view, "#backup-history-toggle", "1 cópia")
    refute has_element?(view, "#backup-history textarea", "água.dump")
    File.rm!(Path.join(root, newest))
    send(view.pid, {:backup_tick})
    refute has_element?(view, "#backup-history")
    assert has_element?(view, "#maintenance-database", "Nenhum backup criado")
  end

  defp write_file(root, rel_path, contents) do
    path = Path.join(root, rel_path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
  end
end
