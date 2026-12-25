defmodule BeatgridWeb.MaintenanceLiveTest do
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Phoenix.LiveViewTest
  import Beatgrid.Factory
  import Mox

  alias Beatgrid.Library.Tracks
  alias Beatgrid.Operations
  alias Beatgrid.Playback.QuietMode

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

  defp confer(view, action),
    do: view |> element("button[phx-value-action=#{action}]") |> render_click()

  defp run_action(view, action) do
    confer(view, action)
    view |> element("#maintenance-preview-commit[phx-click=#{action}]") |> render_click()
  end

  defp open_batch(view, batch_id),
    do: view |> element("#gain-batch-#{batch_id} button", "Abrir") |> render_click()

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
    assert has_element?(maintenance, "button[phx-value-action=analyze_library]")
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

    refute has_element?(view, "button[data-confirm][phx-value-action]")

    html = confer(view, "map_markers")
    assert html =~ "2 faixas sem marcador automático"
    html = view |> element("#maintenance-preview-commit", "Mapear 2 faixas") |> render_click()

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

    html = run_action(view, "transcribe_lyrics")

    assert html =~ "1 faixa(s) na fila de letras"
    refute html =~ "pausa quando algo toca"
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

    html = run_action(view, "transcribe_lyrics")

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

    html = run_action(view, "analyze_library")
    assert html =~ "1 faixa(s) enfileirada(s)"

    # nothing new is created while that job waits, and the note says why
    html = run_action(view, "analyze_library")
    assert html =~ "As faixas sem análise já estão na fila."
    refute html =~ "enfileirada(s)"
  end

  test "the maintenance workspace enqueues a loudness analysis", %{conn: conn} do
    insert(:track, status: :present, loudness_lufs: nil)

    {:ok, view, html} = live(conn, ~p"/manutencao")
    assert html =~ "Loudness (LUFS)"

    run_action(view, "analyze_loudness")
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

    # `sh` stands for an installed mp3gain. The warning only looks for the executable.
    config = Application.get_env(:beatgrid, Beatgrid.Audio.GainApplierCli)
    on_exit(fn -> Application.put_env(:beatgrid, Beatgrid.Audio.GainApplierCli, config || []) end)
    Application.put_env(:beatgrid, Beatgrid.Audio.GainApplierCli, mp3gain: "sh")
    {:ok, view, _html} = live(conn, ~p"/manutencao")
    refute has_element?(view, "#gain-mp3-loss")
    assert confer(view, "apply_gain") =~ "Ajuste sem perda nos MP3."

    Application.put_env(:beatgrid, Beatgrid.Audio.GainApplierCli, mp3gain: "mp3gain-ausente")
    {:ok, view, html} = live(conn, ~p"/manutencao")
    assert html =~ "Aplicar ganho (1)"
    assert has_element?(view, "#gain-mp3-loss", "perde um pouco de qualidade")
    html = confer(view, "apply_gain")
    assert html =~ "instale antes"
    assert html =~ "-20.0"
    assert html =~ "+6.0 dB"
    assert html =~ "_Backups/Gain"

    assert has_element?(
             view,
             "#maintenance-preview-commit[phx-click=apply_gain][phx-disable-with='Enfileirando…']",
             "Aplicar ganho em 1 faixa"
           )

    html = view |> element("#maintenance-preview-commit") |> render_click()
    refute has_element?(view, "#maintenance-preview")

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

    {:ok, view, _html} = live(conn, ~p"/manutencao")
    assert has_element?(view, "#gain-batch-#{batch_id} td", "+4.0 dB a +6.0 dB")

    html = open_batch(view, batch_id)
    assert html =~ "1 de 2 originais ainda no disco"
    assert has_element?(view, "#maintenance-preview-excluded td", "backup removido")

    html =
      view |> element("#maintenance-preview-commit", "Desfazer lote (1 faixa)") |> render_click()

    assert html =~ "Restaurando os originais em segundo plano"
    assert File.read!(Path.join(root, rel_path)) == "gain-applied-audio"

    # another screen's undo is not this batch's result
    send(view.pid, {:batch_undone, %{batch_id: Ecto.UUID.generate(), undone: 3, failed: 0}})
    refute render(view) =~ "Áudio original restaurado"

    assert [job] = all_enqueued(worker: UndoBatchWorker)

    send(view.pid, {:batch_undo_failed, %{batch_id: job.args["batch_id"], reason: "boom"}})
    assert render(view) =~ "A restauração parou antes de terminar"
    open_batch(view, batch_id)
    view |> element("#maintenance-preview-commit") |> render_click()

    assert :ok = perform_job(UndoBatchWorker, job.args)

    assert render(view) =~ "Áudio original restaurado em 1 faixa(s). Falha em 1."
    assert File.read!(Path.join(root, missing.rel_path)) == "keep this audio"
    assert File.read!(Path.join(root, rel_path)) == "original-audio"
    open_batch(view, batch_id)
    refute has_element?(view, "#maintenance-preview-commit")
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
    open_batch(view, first)
    view |> element("#maintenance-preview-commit") |> render_click()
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

  describe "a present track without a usable file" do
    test "leaves the counts and points to the rescue screen", %{conn: conn} do
      insert(:track, status: :present, tag_title: "Tem Arquivo")

      insert(:track,
        status: :present,
        integrity_status: :missing_file,
        tag_title: "Agora Vou Dançar",
        tag_artist: "Edmilson Sanfoneiro",
        rel_path: "Forró Roots/Agora Vou Dançar.mp3",
        loudness_lufs: -20.0,
        true_peak_dbtp: -8.0
      )

      {:ok, view, html} = live(conn, ~p"/manutencao")

      assert html =~ "Analisar faltantes (1)"
      assert html =~ "Medir loudness (1)"
      assert html =~ "Aplicar ganho (0)"
      assert has_element?(view, "button[phx-value-action=apply_gain][disabled]")

      assert has_element?(
               view,
               "#maintenance-analysis [role=progressbar][aria-valuenow='0'][aria-valuemax='1']"
             )

      assert has_element?(view, "#maintenance-lyrics [role=progressbar][aria-valuemax='1']")
      assert has_element?(view, "#maintenance-unplayable h2", "com arquivo ausente")
      assert has_element?(view, "#maintenance-unplayable h2 .text-coral", "1")
      assert has_element?(view, "#maintenance-unplayable", "Forró Roots/Agora Vou Dançar.mp3")

      assert has_element?(
               view,
               "#maintenance-unplayable a[href='/resgate?damaged=Agora+Vou+Dan%C3%A7ar']",
               "Abrir em Recuperação"
             )

      confer(view, "analyze_library")
      assert has_element?(view, "#maintenance-preview td a", "Tem Arquivo")
      refute has_element?(view, "#maintenance-preview [role=region] a", "Agora Vou Dançar")

      assert has_element?(view, "#maintenance-preview-excluded tr", "Agora Vou Dançar")
      assert has_element?(view, "#maintenance-preview-excluded td", "arquivo ausente")
    end

    test "nothing is announced while every file is usable", %{conn: conn} do
      insert(:track, status: :present)
      {:ok, view, _html} = live(conn, ~p"/manutencao")
      refute has_element?(view, "#maintenance-unplayable")
    end
  end

  describe "the conference before an action" do
    test "remapping lists what is recalculated and what is kept, then runs on confirmation", %{
      conn: conn
    } do
      auto = %{"ms" => 0, "type" => "intro", "source" => "auto", "label" => nil}
      manual = %{"ms" => 9000, "type" => "cue", "label" => "virada"}

      insert(:track, status: :present, tag_title: "Capoeira", cue_points: [auto, manual])
      insert(:track, status: :present, tag_title: "Baião", genre_folder: "roots", cue_points: [])

      {:ok, view, _html} = live(conn, ~p"/manutencao")
      refute has_element?(view, "#maintenance-preview")

      html = confer(view, "remap_markers")

      assert html =~ "2 faixas · 1 marcador automático será recalculado"
      assert html =~ "Marcadores manuais em 1 faixa"
      assert html =~ "Sem histórico para estimar"
      assert html =~ "Não há. Os automáticos atuais são substituídos."
      assert has_element?(view, "button[phx-value-action=remap_markers][aria-expanded=true]")
      assert has_element?(view, "#maintenance-markers #maintenance-preview td a", "Capoeira")
      refute_enqueued(worker: MarkerAnalyzeWorker)

      view |> element("#maintenance-preview button", "Cancelar") |> render_click()
      refute has_element?(view, "#maintenance-preview")
      refute_enqueued(worker: MarkerAnalyzeWorker)

      confer(view, "remap_markers")
      html = view |> element("#maintenance-preview-commit", "Remapear 2 faixas") |> render_click()

      assert html =~ "Remapeando 2 faixa(s)"
      refute has_element?(view, "#maintenance-preview")
      assert length(all_enqueued(worker: MarkerAnalyzeWorker)) == 2
    end

    test "a long list is searched by title, artist or folder", %{conn: conn} do
      for n <- 1..9, do: insert(:track, status: :present, tag_title: "Faixa #{n}")
      insert(:track, status: :present, tag_title: "Asa Branca", tag_artist: "Luiz Gonzaga")

      {:ok, view, _html} = live(conn, ~p"/manutencao")
      confer(view, "analyze_loudness")
      assert has_element?(view, "#maintenance-preview td a", "Faixa 3")

      view |> form("#maintenance-preview-search", %{q: "gonzaga"}) |> render_change()

      assert has_element?(view, "#maintenance-preview td a", "Asa Branca")
      refute has_element?(view, "#maintenance-preview td a", "Faixa 3")
      assert has_element?(view, "#maintenance-preview-commit", "Medir 10 faixas")
    end
  end

  describe "progress and result on the operation" do
    defp marker_job(attrs) do
      %{track_id: Ecto.UUID.generate()}
      |> MarkerAnalyzeWorker.new()
      |> Ecto.Changeset.change(attrs)
      |> Beatgrid.Repo.insert!()
    end

    test "markers show their coverage by kind and the last run with its failures", %{conn: conn} do
      cue = fn type -> %{"ms" => 0, "type" => type, "source" => "auto", "label" => nil} end
      insert(:track, status: :present, cue_points: [cue.("intro"), cue.("outro")])
      insert(:track, status: :present, cue_points: [cue.("intro"), %{"ms" => 5, "label" => "eu"}])

      now = DateTime.utc_now()
      marker_job(state: "completed", attempted_at: now, completed_at: DateTime.add(now, 65))

      marker_job(
        state: "cancelled",
        cancelled_at: now,
        errors: [%{"attempt" => 1, "error" => "{:cancel, :file_missing}"}]
      )

      {:ok, view, _html} = live(conn, ~p"/manutencao")

      coverage = view |> element("#marker-coverage") |> render()
      assert coverage =~ ~r/Entrada.*>2<.*Seção.*>0<.*Saída.*>1<.*Com manual.*>1</s
      refute has_element?(view, "#maintenance-markers", "Completo")

      status = view |> element("#run_markers-status") |> render()
      assert status =~ "Última execução"
      assert status =~ "1 min 5 s"
      assert status =~ "concluída"
      assert status =~ "(1 arquivo ausente)"

      assert has_element?(
               view,
               "#run_markers-status a[href='/jobs?state=failed&worker=MarkerAnalyzeWorker']",
               "Ver falhas"
             )

      refute has_element?(view, "#run_analysis-status")
    end

    test "a running operation counts its jobs and can drop the ones not started", %{conn: conn} do
      insert(:track, status: :present, cue_points: [])
      insert(:track, status: :present, cue_points: [])

      {:ok, view, _html} = live(conn, ~p"/manutencao")
      run_action(view, "map_markers")

      status = view |> element("#run_markers-status") |> render()
      assert status =~ "0/2"
      assert status =~ "feitas"

      html = view |> element("#run_markers-status button", "Cancelar restantes") |> render_click()

      assert html =~ "2 tarefa(s) cancelada(s) antes de começar."
      assert all_enqueued(worker: MarkerAnalyzeWorker) == []
      assert view |> element("#run_markers-status") |> render() =~ "2 cancelada antes de começar"

      # a reload reads the same state from the job table
      {:ok, reloaded, _html} = live(conn, ~p"/manutencao")
      assert reloaded |> element("#run_markers-status") |> render() =~ "Última execução"
    end

    test "a run whose last job fails ends on screen without a reload", %{conn: conn} do
      marker_job(state: "available")
      {:ok, view, _html} = live(conn, ~p"/manutencao")
      assert has_element?(view, "#run_markers-status", "0/1")
      assert has_element?(view, "button[disabled]", "Mapeamento em andamento…")

      assert %{cancelled: 1} = Oban.drain_queue(queue: :analysis)
      assert has_element?(view, "#run_markers-status", "Última execução")
      refute has_element?(view, "button", "Mapeamento em andamento…")
    end

    test "a cancelled run frees Remapear tudo", %{conn: conn} do
      marker_job(state: "available")
      {:ok, view, _html} = live(conn, ~p"/manutencao")

      view |> element("#run_markers-status button", "Cancelar restantes") |> render_click()
      assert has_element?(view, "button:not([disabled])", "Remapear tudo")
    end

    test "a marker run remains available while a set is playing", %{conn: conn} do
      insert(:track, status: :present, cue_points: [])
      marker_job(state: "available")
      :ok = QuietMode.activate()
      on_exit(fn -> QuietMode.deactivate() end)

      {:ok, view, _html} = live(conn, ~p"/manutencao")
      assert has_element?(view, "#run_markers-status")
      refute has_element?(view, "#run_markers-status", "Pausada")
    end
  end

  test "the volume section link counts one eligible track in the singular", %{conn: conn} do
    insert(:track, status: :present, loudness_lufs: -20.0, true_peak_dbtp: -8.0)

    {:ok, view, _html} = live(conn, ~p"/manutencao")

    assert view |> element("nav[aria-label='Seções de manutenção']") |> render() =~
             ~r/1<\/span>\s+faixa elegível para ganho/
  end

  describe "the distance to the loudness target" do
    test "draws the measured library against the target and lists each gain situation", %{
      conn: conn
    } do
      applied = [gain_applied_at: ~U[2026-01-01 00:00:00Z], gain_applied_db: 2.0]
      reading = [status: :present, true_peak_dbtp: -8.0]
      insert(:track, reading ++ applied ++ [loudness_lufs: -14.2, tag_title: "No Alvo"])
      insert(:track, reading ++ applied ++ [loudness_lufs: -18.0, tag_title: "Defasada"])

      {:ok, view, _html} = live(conn, ~p"/manutencao")

      overview = view |> element("#loudness-overview") |> render()
      assert overview =~ "-14.0 LUFS ± 1.0"
      assert overview =~ "-18 a -17 LUFS: 1 faixa<"
      assert has_element?(view, "#gain-situation-at_limit td", "1")
      assert has_element?(view, "#gain-situation-stale th", "hoje 1 subiriam e 0 desceriam")
      assert has_element?(view, "#gain-situation-no_useful_gain button[disabled]")
      # the eligibility rule is untouched: a levelled track is not offered again
      assert render(view) =~ "Aplicar ganho (0)"

      view |> element("#gain-situation-stale button", "Ver faixas") |> render_click()

      assert has_element?(view, "#maintenance-loudness #maintenance-preview td a", "Defasada")
      assert has_element?(view, "#maintenance-preview td", "+4.0 dB")
      refute has_element?(view, "#maintenance-preview td a", "No Alvo")
      refute has_element?(view, "#maintenance-preview-commit")
    end
  end

  describe "one reading of the same facts as the other screens" do
    test "Ajustes and Manutenção count the same tracks on the target", %{conn: conn} do
      reading = [status: :present, true_peak_dbtp: -6.0]
      insert(:track, reading ++ [loudness_lufs: -14.2])
      insert(:track, reading ++ [loudness_lufs: -13.8])
      insert(:track, reading ++ [loudness_lufs: -18.0])
      insert(:track, reading ++ [loudness_lufs: -14.0, integrity_status: :corrupt])
      insert(:track, reading ++ [loudness_lufs: -14.1, integrity_status: :missing_file])

      {:ok, maintenance, _html} = live(conn, ~p"/manutencao")
      {:ok, ajustes, _html} = live(conn, ~p"/ajustes")

      flat = fn html ->
        html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.replace(~r/\s+/, " ")
      end

      assert maintenance |> element("#loudness-overview") |> render() |> flat.() =~
               ~r/No alvo \(± 1.0 dB\)\s*2\s*Abaixo do alvo\s*1\s*Acima do alvo\s*0/

      assert ajustes |> element("#ajuste-reach-target_lufs dl") |> render() |> flat.() =~
               ~r/no alvo\s*2\s*abaixo, com folga\s*1\s*no teto de pico\s*0/
    end

    test "a job whose track was removed reads the same on Manutenção and on Fila", %{conn: conn} do
      now = DateTime.utc_now()

      job =
        %{track_id: Ecto.UUID.generate()}
        |> LoudnessWorker.new()
        |> Ecto.Changeset.change(
          state: "cancelled",
          cancelled_at: now,
          errors: [
            %{
              "attempt" => 1,
              "error" =>
                "** (Oban.PerformError) Beatgrid.Workers.LoudnessWorker failed with {:cancel, :track_not_found}"
            }
          ]
        )
        |> Beatgrid.Repo.insert!()

      {:ok, maintenance, _html} = live(conn, ~p"/manutencao")
      status = maintenance |> element("#run_loudness-status") |> render()
      assert status =~ "(1 faixa removida)"

      {:ok, fila, _html} =
        maintenance
        |> element("#run_loudness-status a", "Ver falhas")
        |> render_click()
        |> follow_redirect(conn)

      assert has_element?(fila, "#failure-#{job.id}", "Faixa removida.")
      refute has_element?(fila, "#failure-#{job.id}", "Erro não classificado")
      # The track row is gone, so running the job again can only cancel again.
      refute has_element?(fila, "#failure-#{job.id} button", "Tentar novamente")

      fila |> element("#failure-#{job.id} button", "Detalhes") |> render_click()
      assert has_element?(fila, "#failure-details-#{job.id} #job-#{job.id}")
      refute has_element?(fila, "#job-#{job.id} button", "Tentar esta")

      # The plain job list follows the same rule.
      {:ok, list, _html} = live(conn, ~p"/jobs?state=all&worker=LoudnessWorker")
      assert has_element?(list, "#job-#{job.id}", "Faixa removida.")
      refute has_element?(list, "#job-#{job.id} button", "Tentar novamente")
    end
  end

  describe "gain batches" do
    @tag :tmp_dir
    test "an open batch restores one track from its row", %{conn: conn, tmp_dir: root} do
      rel_path = "_Inbox/levelled.mp3"
      backup_rel = "_Backups/Gain/batch/_Inbox/levelled.mp3"
      write_file(root, rel_path, "gain-applied-audio")
      write_file(root, backup_rel, "original-audio")

      track =
        insert(:track,
          status: :present,
          rel_path: rel_path,
          tag_title: "Oh! Chuva",
          loudness_lufs: -12.4,
          true_peak_dbtp: -1.0,
          original_loudness_lufs: -9.2,
          gain_applied_db: -2.8,
          gain_applied_at: ~U[2026-01-01 00:00:00Z]
        )

      batch_id = Ecto.UUID.generate()

      {:ok, _op} =
        Operations.record(%{
          track_id: track.id,
          kind: :gain,
          from: "-2.8",
          to: backup_rel,
          batch_id: batch_id
        })

      expect(Beatgrid.Audio.LoudnessMock, :measure, fn _path ->
        {:ok, %{lufs: -9.2, true_peak: -0.5, lra: 4.0}}
      end)

      {:ok, view, _html} = live(conn, ~p"/manutencao")
      assert has_element?(view, "#gain-batches", "1 ajuste em vigor")

      html = open_batch(view, batch_id)
      assert html =~ "1 de 1 originais ainda no disco"

      row = view |> element("#maintenance-preview tbody tr", "Oh! Chuva") |> render()
      assert row =~ ~r/-9\.2.*-2\.8 dB.*-12\.4.*-1\.0/s

      html =
        view
        |> element("#maintenance-preview button", "Restaurar original")
        |> render_click()

      assert html =~ "Áudio original restaurado em 1 faixa."
      assert File.read!(Path.join(root, rel_path)) == "original-audio"
      assert has_element?(view, "#maintenance-preview-excluded td", "já desfeito")
      assert has_element?(view, "#gain-batch-#{batch_id} td", "desfeito")
      refute_enqueued(worker: UndoBatchWorker)
    end
  end
end
