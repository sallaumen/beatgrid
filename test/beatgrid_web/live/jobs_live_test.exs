defmodule BeatgridWeb.JobsLiveTest do
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  alias Beatgrid.Workers.{
    AnalyzeWorker,
    DbBackupWorker,
    DedupWorker,
    DownloadWorker,
    EnrichWorker
  }

  alias Beatgrid.Workers.RecommendWorker

  defp insert_job(args, state) do
    args
    |> DownloadWorker.new()
    |> Oban.insert!()
    |> Ecto.Changeset.change(state: state)
    |> Beatgrid.Repo.update!()
  end

  defp raw_job(worker, attrs) do
    Beatgrid.Repo.insert!(
      struct!(
        %Oban.Job{worker: "Beatgrid.Workers.#{worker}", queue: "analysis", state: "completed"},
        attrs
      )
    )
  end

  defp failure(worker, args, reason) do
    raw_job(worker,
      args: args,
      state: "cancelled",
      errors: [
        %{
          "attempt" => 1,
          "error" => "** (Oban.PerformError) Beatgrid.Workers.#{worker} failed with #{reason}"
        }
      ]
    )
  end

  test "a backup without a separate subject shows its operation instead of a placeholder", %{
    conn: conn
  } do
    job = %{} |> DbBackupWorker.new() |> Oban.insert!()
    {:ok, view, _html} = live(conn, ~p"/jobs")

    assert has_element?(view, "#job-#{job.id}", "Salvar backup da biblioteca")
    refute has_element?(view, "#job-#{job.id}", "DbBackupWorker")
    refute has_element?(view, "#job-#{job.id}", "—")
  end

  test "local imports and recordings lead back to their own workspace", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/jobs?worker=ImportWorker")

    assert has_element?(
             view,
             "#jobs-context-link[href='/importados?origem=local']",
             "Arquivos locais"
           )

    render_patch(view, ~p"/jobs?worker=MixDownloadWorker")
    assert has_element?(view, "#jobs-context-link[href='/sets-online']", "Sets gravados")
  end

  test "maintenance worker filters return to the matching operation or shared group", %{
    conn: conn
  } do
    workers =
      ~w(AnalyzeWorker MarkerAnalyzeWorker LoudnessWorker DbBackupWorker EnrichWorker GainApplyWorker)

    # the type list only offers types that have tasks
    for worker <- workers, do: raw_job(worker, [])
    {:ok, view, _html} = live(conn, ~p"/jobs?state=failed&worker=GainApplyWorker")

    for {worker, anchor} <- [
          {"AnalyzeWorker", "maintenance-analysis"},
          {"MarkerAnalyzeWorker", "maintenance-markers"},
          {"LoudnessWorker", "maintenance-loudness"},
          {"DbBackupWorker", "maintenance-database"},
          {"EnrichWorker", "maintenance-enrichment"},
          {"GainApplyWorker", "maintenance-gain"}
        ] do
      view |> form("#task-type", worker: worker) |> render_change()
      assert_patch(view, ~p"/jobs?state=failed&worker=#{worker}")
      assert has_element?(view, "#worker-filter option[value='#{worker}'][selected]")
      assert has_element?(view, "#job-state-groups a[aria-current='true']", "Precisa de você")

      assert has_element?(
               view,
               "#jobs-context-link[href='/manutencao##{anchor}']",
               "Manutenção"
             )
    end

    assert {:error, {:live_redirect, %{to: "/manutencao#maintenance-gain"}}} =
             view |> element("#jobs-context-link") |> render_click()
  end

  test "an unknown worker does not invent a navigation destination", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/jobs?worker=UnknownWorker")
    refute has_element?(view, "#jobs-context-link")
  end

  test "choosing the task type keeps the current status in the URL", %{conn: conn} do
    insert_job(%{"url" => "https://y/any"}, "completed")
    {:ok, view, _} = live(conn, ~p"/jobs?state=failed")
    assert has_element?(view, "main h1", "Fila de tarefas")

    assert has_element?(
             view,
             "#jobs-ledger-failed-all[role=region][aria-labelledby=jobs-results-title]"
           )

    view |> form("#task-type", worker: "DownloadWorker") |> render_change()
    assert_patch(view, ~p"/jobs?state=failed&worker=DownloadWorker")
    assert has_element?(view, "#task-type option[selected]", "Baixar do YouTube")
    assert has_element?(view, "#jobs-ledger-failed-DownloadWorker[tabindex='0']")

    assert has_element?(
             view,
             "#jobs-ledger-failed-DownloadWorker > [data-jobs-context].booth-context"
           )

    refute has_element?(view, "#jobs-ledger-failed-DownloadWorker.booth-context")
    refute has_element?(view, "#jobs-ledger-failed-all")
    view |> form("#task-type", worker: "") |> render_change()
    assert_patch(view, ~p"/jobs?state=failed")
  end

  test "the active filter finds pending work hidden behind recent completed jobs", %{conn: conn} do
    active =
      for state <- ~w(available scheduled executing retryable suspended) do
        insert_job(%{"url" => "https://y/#{state}"}, state)
      end

    for index <- 1..100 do
      insert_job(%{"url" => "https://y/completed-#{index}"}, "completed")
    end

    discarded = insert_job(%{"url" => "https://y/discarded"}, "discarded")
    cancelled = insert_job(%{"url" => "https://y/cancelled"}, "cancelled")

    {:ok, view, _} = live(conn, ~p"/jobs?worker=DownloadWorker")

    # the history folds the whole insertion into one lot line
    for job <- active, do: refute(has_element?(view, "#job-#{job.id}"))
    assert has_element?(view, "#jobs-lots li", "Em andamento")
    view |> element("#job-state-groups a", "Em andamento") |> render_click()
    assert_patch(view, ~p"/jobs?state=active&worker=DownloadWorker")

    for job <- active, do: assert(has_element?(view, "#job-#{job.id}"))
    refute has_element?(view, "#job-#{discarded.id}")
    refute has_element?(view, "#job-#{cancelled.id}")
    refute has_element?(view, "#jobs-list li", "Concluída")
    assert has_element?(view, "#job-state-groups a[aria-current='true']", "Em andamento")

    view |> element("#job-state-phases a", "Executando") |> render_click()
    assert_patch(view, ~p"/jobs?state=executing&worker=DownloadWorker")
    [queued, _, executing, _, paused] = active
    assert has_element?(view, "#job-#{executing.id}")
    refute has_element?(view, "#job-#{queued.id}")
    assert has_element?(view, "#job-state-phases a[aria-current='true']", "Executando")
    assert has_element?(view, "#job-state-groups a[aria-current='true']", "Em andamento")
    assert has_element?(view, "h2", "Tarefas em execução")

    view |> element("#job-state-groups a", "Em andamento") |> render_click()
    assert_patch(view, ~p"/jobs?state=active&worker=DownloadWorker")
    assert has_element?(view, "#job-#{queued.id}")
    assert has_element?(view, "#job-#{paused.id}", "Pausada")
  end

  test "the active filter updates when a job completes", %{conn: conn} do
    job = insert_job(%{"url" => "https://y/finishes"}, "executing")
    {:ok, view, _} = live(conn, ~p"/jobs?state=active")
    assert has_element?(view, "#job-#{job.id}", "Executando")

    job |> Ecto.Changeset.change(state: "completed") |> Beatgrid.Repo.update!()
    send(view.pid, :refresh)

    refute has_element?(view, "#job-#{job.id}")
    assert has_element?(view, "main", "Nenhuma tarefa em andamento neste filtro.")
    assert has_element?(view, "#job-state-groups a[aria-current='true']", "Em andamento")
  end

  test "a paid worker's failures offer no bulk retry, only the per-job one", %{conn: conn} do
    job =
      Beatgrid.Repo.insert!(%Oban.Job{
        worker: "Beatgrid.Workers.ResolveSongWorker",
        queue: "soundcharts",
        args: %{"track_id" => Ecto.UUID.generate()},
        state: "cancelled",
        errors: [%{"attempt" => 1, "error" => "sem cota"}]
      })

    {:ok, view, _} = live(conn, ~p"/jobs?state=failed&worker=ResolveSongWorker")

    refute has_element?(view, "#failure-#{job.id} button[phx-click=retry_group]")
    view |> element("#failure-#{job.id} button[phx-click=toggle_group]") |> render_click()
    assert has_element?(view, "#job-#{job.id} button[phx-click=retry]")
    assert has_element?(view, "#bulk-retry-paid-note", "AudD, Soundcharts")
    refute has_element?(view, "button[phx-click=retry_all_failed]")
    assert has_element?(view, "button[phx-click=clear_all_failed]")
  end

  test "failed and exact discarded filters keep their distinct scope and destination", %{
    conn: conn
  } do
    discarded = insert_job(%{"url" => "https://y/discarded"}, "discarded")
    cancelled = insert_job(%{"url" => "https://y/cancelled"}, "cancelled")
    raw_job("AnalyzeWorker", [])
    {:ok, view, _} = live(conn, ~p"/jobs?state=failed&worker=DownloadWorker")

    assert has_element?(view, "#jobs-context-link[href='/importados']", "Importações")
    assert has_element?(view, "#failure-#{discarded.id}", "https://y/discarded")
    refute has_element?(view, "#failure-groups", "https://y/cancelled")
    assert has_element?(view, "#cancelled-clean", "Limpar 1 canceladas")
    assert has_element?(view, "button[phx-click=retry_all_failed][data-confirm*=canceladas]")

    view |> element("#job-state-phases a", "Descartada") |> render_click()
    assert_patch(view, ~p"/jobs?state=discarded&worker=DownloadWorker")
    assert has_element?(view, "#job-state-groups a[aria-current='true']", "Precisa de você")
    assert has_element?(view, "h2", "Tarefas descartadas")
    assert has_element?(view, "#job-#{discarded.id}")
    refute has_element?(view, "#job-#{cancelled.id}")
    refute has_element?(view, "button[phx-click=retry_all_failed]")

    view |> form("#task-type", worker: "AnalyzeWorker") |> render_change()
    assert_patch(view, ~p"/jobs?state=discarded&worker=AnalyzeWorker")

    assert has_element?(
             view,
             "#jobs-context-link[href='/manutencao#maintenance-analysis']",
             "Manutenção"
           )
  end

  test "retry provides feedback after leaving failures, while cancel warns it does not undo work",
       %{
         conn: conn
       } do
    job = insert_job(%{"url" => "https://y/retry-from-failed"}, "discarded")
    {:ok, view, _} = live(conn, ~p"/jobs?state=failed&worker=DownloadWorker")

    view |> element("#failure-#{job.id} button[phx-click=toggle_group]") |> render_click()
    view |> element("#job-#{job.id} button[phx-click=retry]") |> render_click()
    refute has_element?(view, "#job-#{job.id}")
    assert render(view) =~ "Acompanhe em andamento"

    view |> element("#job-state-groups a", "Em andamento") |> render_click()
    assert_patch(view, ~p"/jobs?state=active&worker=DownloadWorker")
    assert has_element?(view, "#job-#{job.id} button[phx-click=cancel][data-confirm*=desfaz]")

    view |> element("#job-#{job.id} button[phx-click=cancel]") |> render_click()
    refute has_element?(view, "#job-#{job.id}")
    assert Beatgrid.Repo.get(Oban.Job, job.id).state == "cancelled"
  end

  test "malformed control ids are rejected without crashing or changing jobs", %{conn: conn} do
    job = insert_job(%{"url" => "https://y/untouched"}, "discarded")
    {:ok, view, _html} = live(conn, ~p"/jobs")

    for params <- [
          %{},
          %{"id" => "oops"},
          %{"id" => "1x"},
          %{"id" => "0"},
          %{"id" => "9223372036854775808"}
        ] do
      for event <- ["retry", "cancel"] do
        html = render_click(view, event, params)
        assert html =~ "Identificador da tarefa inválido"
        refute html =~ "Pedido de nova tentativa enviado"
        refute html =~ "Pedido de cancelamento enviado"
      end

      assert render_click(view, "toggle_details", params) =~ "Fila de tarefas"
    end

    assert Beatgrid.Repo.get!(Oban.Job, job.id).state == "discarded"
  end

  test "stale retry and cancel buttons report no effect and refresh the real state", %{conn: conn} do
    retry = insert_job(%{"url" => "https://y/stale-retry"}, "discarded")
    cancel = insert_job(%{"url" => "https://y/stale-cancel"}, "available")
    {:ok, view, _html} = live(conn, ~p"/jobs?state=all")

    assert has_element?(view, "#job-#{retry.id} button[phx-click=retry]")
    assert has_element?(view, "#job-#{cancel.id} button[phx-click=cancel]")

    retry |> Ecto.Changeset.change(state: "completed") |> Beatgrid.Repo.update!()

    html = render_click(view, "retry", %{"id" => to_string(retry.id)})
    assert html =~ "A tarefa não está mais disponível para esta ação"
    refute html =~ "Pedido de nova tentativa enviado"
    assert has_element?(view, "#job-#{retry.id}", "Concluída")
    assert Beatgrid.Repo.get!(Oban.Job, retry.id).state == "completed"

    cancel |> Ecto.Changeset.change(state: "completed") |> Beatgrid.Repo.update!()

    html = render_click(view, "cancel", %{"id" => to_string(cancel.id)})
    assert html =~ "A tarefa não está mais disponível para esta ação"
    refute html =~ "Pedido de cancelamento enviado"
    assert has_element?(view, "#job-#{cancel.id}", "Concluída")
    assert Beatgrid.Repo.get!(Oban.Job, cancel.id).state == "completed"
  end

  test "control feedback shows the latest result rather than conflicting messages", %{conn: conn} do
    job = insert_job(%{"url" => "https://y/retry-twice"}, "discarded")
    {:ok, view, _html} = live(conn, ~p"/jobs")
    params = %{"id" => to_string(job.id)}

    assert render_click(view, "retry", params) =~ "Pedido de nova tentativa enviado"

    html = render_click(view, "retry", params)
    assert html =~ "A tarefa não está mais disponível para esta ação"
    refute html =~ "Pedido de nova tentativa enviado"

    html = render_click(view, "cancel", params)
    assert html =~ "Pedido de cancelamento enviado"
    refute html =~ "A tarefa não está mais disponível para esta ação"
  end

  test "lists jobs with state and args, and a retry button for failed ones", %{conn: conn} do
    insert_job(%{"url" => "https://y/bad"}, "discarded")

    {:ok, view, html} = live(conn, ~p"/jobs")

    assert html =~ "Fila de tarefas"
    # The row names the download and the operation; the module name stays out.
    assert html =~ "Baixar do YouTube"
    refute view |> element("#jobs-list") |> render() =~ "DownloadWorker"
    assert html =~ "https://y/bad"
    assert html =~ "Descartada"
    assert html =~ ~s(phx-click="retry")
  end

  test "the Painel deep-link shows only that worker's failures, with bulk actions", %{
    conn: conn
  } do
    insert_job(
      %{"url" => "https://y/dead", "title" => "Trio Nordestino - Forró Pesado"},
      "discarded"
    )

    insert_job(%{"url" => "https://y/alive"}, "available")

    %{} |> DedupWorker.new() |> Oban.insert!()

    {:ok, view, html} = live(conn, ~p"/jobs?state=failed&worker=DownloadWorker")

    # only the failed download shows — with its song title, so no more blind counts
    assert html =~ "Trio Nordestino - Forró Pesado"
    refute html =~ "https://y/alive"
    refute html =~ "biblioteca inteira"
    assert html =~ "Tentar todas novamente"

    view |> element("button[phx-click=retry_all_failed]") |> render_click()

    urls =
      Beatgrid.Jobs.list_recent(worker: "DownloadWorker", states: ["available"])
      |> Enum.map(& &1.args["url"])
      |> Enum.sort()

    assert urls == ["https://y/alive", "https://y/dead"]
  end

  test "clear_all_failed wipes the failure list", %{conn: conn} do
    insert_job(%{"url" => "https://y/dead"}, "cancelled")

    {:ok, view, _html} = live(conn, ~p"/jobs?state=failed&worker=DownloadWorker")
    view |> element("button[phx-click=clear_all_failed]") |> render_click()

    assert Beatgrid.Jobs.list_recent(worker: "DownloadWorker") == []
    refute render(view) =~ "https://y/dead"
  end

  test "retry transitions a discarded job back to available", %{conn: conn} do
    job = insert_job(%{"url" => "https://y/bad"}, "discarded")

    {:ok, view, _html} = live(conn, ~p"/jobs")
    view |> element("button[phx-value-id='#{job.id}'][phx-click='retry']") |> render_click()

    assert Beatgrid.Repo.get(Oban.Job, job.id).state == "available"
  end

  defp insert_failed_job(url, error) do
    job =
      %{"url" => url}
      |> DownloadWorker.new()
      |> Oban.insert!()

    job
    |> Ecto.Changeset.change(
      state: "discarded",
      errors: [%{"attempt" => 1, "at" => "2026-06-26T00:00:00Z", "error" => error}]
    )
    |> Beatgrid.Repo.update!()
  end

  test "renders friendly PT labels for known workers", %{conn: conn} do
    %{"scope" => "pending", "batch_id" => "b1"}
    |> EnrichWorker.new()
    |> Oban.insert!()

    {:ok, _view, html} = live(conn, ~p"/jobs")

    assert html =~ "Enriquecer metadados"
    assert html =~ "todas as pendentes"
  end

  test "RecommendWorker shows a friendly label, the real name, and a readable summary",
       %{conn: conn} do
    %{"scope" => "folder", "folder" => "forro_roots", "batch_id" => "b1"}
    |> RecommendWorker.new()
    |> Oban.insert!()

    {:ok, _view, html} = live(conn, ~p"/jobs")

    # Friendly action label (this worker was previously missing from the map and
    # rendered its bare module name).
    assert html =~ "Sugerir repertório"
    # The summary is human-readable (the folder label), not a dump of arg keys.
    assert html =~ "Forró Roots"
    refute html =~ "batch_id"
  end

  test "resolves the referenced track title in a job summary", %{conn: conn} do
    track = insert(:track, tag_title: "Asa Branca", tag_artist: "Luiz Gonzaga", status: :present)

    job = %{"track_id" => track.id} |> AnalyzeWorker.new() |> Oban.insert!()
    lyrics = raw_job("VocalReviewWorker", args: %{"track_id" => track.id}, state: "available")
    check = raw_job("IntegrityCheckWorker", args: %{"track_id" => track.id}, state: "available")

    {:ok, view, _html} = live(conn, ~p"/jobs")

    # Title first, then the artist and the operation; never a bare UUID or module.
    assert has_element?(view, "#job-#{job.id}", "Asa Branca")
    assert has_element?(view, "#job-#{job.id}", "Luiz Gonzaga")
    assert has_element?(view, "#job-#{job.id}", "Analisar áudio")
    assert has_element?(view, "#job-#{lyrics.id}", "Transcrever letra")
    assert has_element?(view, "#job-#{check.id}", "Verificar arquivo de áudio")
    refute has_element?(view, "#jobs-list", track.id)
    refute view |> element("#jobs-list") |> render() =~ "Worker"
  end

  test "expand/collapse toggle shows full error details", %{conn: conn} do
    error = "ERRO_INICIO " <> String.duplicate("x", 200) <> " ERRO_FIM_TOKEN"
    job = insert_failed_job("https://y/expand-test", error)

    {:ok, view, html} = live(conn, ~p"/jobs")

    # Collapsed: the control retains a real, hidden target but the full error is not rendered.
    refute html =~ "ERRO_FIM_TOKEN"
    assert html =~ "Erro não classificado. O erro técnico está em Detalhes."
    assert has_element?(view, "#job-details-#{job.id}[hidden]")

    assert has_element?(
             view,
             "button[aria-controls='job-details-#{job.id}'][aria-expanded='false']"
           )

    expanded_html =
      view
      |> element("button[phx-click='toggle_details'][phx-value-id='#{job.id}']")
      |> render_click()

    # Expanded: the full error, with the module and queue names
    assert expanded_html =~ "ERRO_FIM_TOKEN"
    assert has_element?(view, "#job-details-#{job.id}", "DownloadWorker · fila youtube")
    assert has_element?(view, "button[phx-click='toggle_details'][aria-expanded='true']")
    refute has_element?(view, "#job-details-#{job.id}[hidden]")

    view |> element("button[aria-controls='job-details-#{job.id}']") |> render_click()
    assert has_element?(view, "#job-details-#{job.id}[hidden]")
    refute render(view) =~ "ERRO_FIM_TOKEN"
  end

  test "completed retries keep earlier errors in history while failures show them immediately", %{
    conn: conn
  } do
    failed = insert_failed_job("https://y/failed", "Falha atual")

    recovered =
      insert_failed_job("https://y/recovered", "Falha anterior")
      |> Ecto.Changeset.change(state: "completed", attempt: 2)
      |> Beatgrid.Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/jobs")
    assert has_element?(view, "#job-#{failed.id}", "Erro não classificado")
    refute has_element?(view, "#job-#{failed.id}", "Falha atual")
    assert has_element?(view, "#job-#{recovered.id}", "Concluída")
    refute has_element?(view, "#job-#{recovered.id}", "Falha anterior")

    toggle = "#job-#{recovered.id} button[aria-controls='job-details-#{recovered.id}']"
    assert has_element?(view, toggle, "Erros anteriores")
    view |> element(toggle) |> render_click()
    assert has_element?(view, "#job-details-#{recovered.id}", "Falha anterior")
  end

  test "an executing retry puts its previous failure behind the history action", %{conn: conn} do
    retry =
      insert_failed_job("https://y/retrying", "Tentativa anterior falhou")
      |> Ecto.Changeset.change(state: "executing", attempt: 2)
      |> Beatgrid.Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/jobs")
    assert has_element?(view, "#job-#{retry.id}", "Executando")
    refute has_element?(view, "#job-#{retry.id}", "Tentativa anterior falhou")
    toggle = "#job-#{retry.id} button[aria-controls='job-details-#{retry.id}']"
    assert has_element?(view, toggle, "Erros anteriores")
    view |> element(toggle) |> render_click()
    assert has_element?(view, "#job-details-#{retry.id}", "Tentativa anterior falhou")
  end

  test "scheduled jobs show a future time and the phase beside their subject", %{conn: conn} do
    job = insert_job(%{"url" => "https://y/later"}, "scheduled")

    job
    |> Ecto.Changeset.change(scheduled_at: DateTime.add(DateTime.utc_now(), 900, :second))
    |> Beatgrid.Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/jobs")
    assert has_element?(view, "#job-#{job.id}", "Agendada")
    assert has_element?(view, "#job-#{job.id}", "daqui")
    refute has_element?(view, "#job-#{job.id}", "agora")
  end

  test "every worker has a pt-BR label, so no row falls back to a module name" do
    labels = BeatgridWeb.JobsLive.worker_labels()

    workers =
      for path <- Path.wildcard("lib/beatgrid/workers/*.ex"),
          source = File.read!(path),
          source =~ "use Oban.Worker",
          [_, name] = Regex.run(~r/defmodule Beatgrid\.Workers\.(\w+)/, source),
          do: name

    assert length(workers) > 20
    assert Enum.reject(workers, &is_map_key(labels, &1)) == []
  end

  test "an idle queue says so, and a bare /jobs stays on the history", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/jobs")
    assert has_element?(view, "#jobs-idle", "Nada rodando.")
    refute has_element?(view, "#jobs-idle", "Última tarefa")

    raw_job("AnalyzeWorker", completed_at: DateTime.add(DateTime.utc_now(), -12, :hour))
    send(view.pid, :refresh)
    assert has_element?(view, "#jobs-idle", "Última tarefa concluída há 12h.")
    assert has_element?(view, "#job-state-groups a[aria-current='true']", "Todas")
    refute render(view) =~ "Histórico local de até 100"
  end

  test "Agora names each queue with work, what it runs and how many wait", %{conn: conn} do
    track = insert(:track, tag_title: "Fato Consumado", tag_artist: "Djavan", status: :present)
    lyrics = [queue: "lyrics", args: %{"track_id" => track.id}]

    raw_job(
      "VocalReviewWorker",
      lyrics ++ [state: "executing", attempted_at: DateTime.add(DateTime.utc_now(), -14, :second)]
    )

    for _ <- 1..2, do: raw_job("VocalReviewWorker", lyrics ++ [state: "available"])

    raw_job("DownloadWorker",
      queue: "youtube",
      state: "available",
      args: %{"url" => "https://y/1"}
    )

    raw_job("AnalyzeWorker", queue: "analysis")

    {:ok, view, _html} = live(conn, ~p"/jobs")

    assert has_element?(view, "#queue-lyrics", "Letras")
    assert has_element?(view, "#queue-lyrics", "Fato Consumado")
    assert has_element?(view, "#queue-lyrics", "Djavan")
    assert has_element?(view, "#queue-lyrics", "Rodando")
    assert view |> element("#queue-lyrics") |> render() =~ ~r/>2<\/span>\s*esperando/
    assert has_element?(view, "#queue-youtube", "Aguardando a vez")
    assert has_element?(view, "#queue-youtube", "Na fila")
    refute has_element?(view, "#queue-analysis")
    refute has_element?(view, "#jobs-idle")
    assert has_element?(view, "#jobs-now", "filas com trabalho")
    # with work in flight, the page opens on it
    assert has_element?(view, "#job-state-groups a[aria-current='true']", "Em andamento")
  end

  test "failures are one line per track and cause, with the screen that resolves them", %{
    conn: conn
  } do
    track =
      insert(:track, tag_title: "Agora Vou Dançar", tag_artist: "Edmilson", status: :present)

    args = %{"track_id" => track.id}
    oldest = failure("GainApplyWorker", args, "{:error, :enoent}")
    failure("GainApplyWorker", args, "{:cancel, :file_missing}")
    marker = failure("MarkerAnalyzeWorker", args, "{:cancel, :file_missing}")

    video =
      failure(
        "DownloadWorker",
        %{"url" => "https://y/gone", "title" => "Ó Do Forró"},
        ~s({:cancel, %Beatgrid.Error{code: :video_unavailable, message: "O vídeo está privado, restrito ou indisponível.", details: %{}}})
      )

    changed = failure("VocalReviewWorker", args, "{:cancel, :preview_changed}")
    for _ <- 1..2, do: raw_job("VocalReviewWorker", args: args, state: "cancelled")

    {:ok, view, _html} = live(conn, ~p"/jobs?state=failed")

    assert has_element?(view, "h2", "Precisa de você")
    assert has_element?(view, "#job-state-groups a[aria-current='true']", "Precisa de você")
    assert view |> element("#job-state-groups a[aria-current='true']") |> render() =~ ">5<"

    missing = "#failure-#{oldest.id}"
    assert has_element?(view, "#failure-groups > li", "Agora Vou Dançar")
    assert has_element?(view, missing, "Edmilson")

    assert has_element?(
             view,
             missing,
             "Arquivo não encontrado no disco. A biblioteca ainda lista"
           )

    assert has_element?(view, missing, "Parou: Aplicar ganho ×2 · Detectar marcadores")
    assert has_element?(view, "#{missing} a[href='/resgate']", "Abrir em Recuperação de arquivos")
    refute has_element?(view, "#{missing} button[phx-click=retry_group]")
    refute render(view) =~ "Oban.PerformError"

    assert has_element?(view, "#failure-#{video.id}", "O vídeo está privado, restrito")

    assert has_element?(
             view,
             "#failure-#{video.id} a[href='/importados']",
             "Abrir em Importações"
           )

    assert has_element?(view, "#failure-#{changed.id}", "A faixa mudou durante a análise.")

    view |> element("#{missing} button[phx-click=toggle_group]") |> render_click()
    assert has_element?(view, "#job-#{marker.id}", "MarkerAnalyzeWorker · fila analysis")
    assert has_element?(view, "#job-#{marker.id}", "{:cancel, :file_missing}")

    view |> element("#failure-#{changed.id} button[phx-click=retry_group]") |> render_click()
    assert Beatgrid.Repo.get!(Oban.Job, changed.id).state == "available"
    assert Beatgrid.Repo.get!(Oban.Job, marker.id).state == "cancelled"
    refute has_element?(view, "#failure-#{changed.id}")

    assert has_element?(view, "#cancelled-clean", "Canceladas sem erro")
    assert has_element?(view, "#cancelled-clean a[href='/jobs?state=cancelled']", "Ver lista")
    view |> element("#cancelled-clean button[phx-click=clear_cancelled]") |> render_click()
    refute has_element?(view, "#cancelled-clean")
    assert has_element?(view, missing)
    assert Beatgrid.Repo.aggregate(Oban.Job, :count) == 5
  end

  test "a running batch shows progress, pace and forecast, and cancels what is left", %{
    conn: conn
  } do
    now = DateTime.utc_now()
    track = insert(:track, tag_title: "Sabiá", status: :present)
    lyrics = [queue: "lyrics", inserted_at: DateTime.add(now, -30, :minute)]

    waiting = for _ <- 1..4, do: raw_job("VocalReviewWorker", lyrics ++ [state: "available"])

    raw_job(
      "VocalReviewWorker",
      lyrics ++
        [state: "executing", attempted_at: now, args: %{"track_id" => track.id}]
    )

    for minutes <- [2, 4, 6, 20] do
      raw_job("VocalReviewWorker", lyrics ++ [completed_at: DateTime.add(now, -minutes, :minute)])
    end

    step =
      raw_job("AnalyzeWorker",
        state: "available",
        args: %{"prepare" => true, "track_id" => track.id}
      )

    {:ok, view, _html} = live(conn, ~p"/jobs")

    batch = "#batch-VocalReviewWorker"
    assert has_element?(view, batch, "Transcrever letra")
    assert view |> element(batch) |> render() =~ ~r/>4<\/span>\s*de <span[^>]*>9<\/span>\s*faixas/
    assert has_element?(view, "#{batch} [role=progressbar][aria-valuenow='4'][aria-valuemax='9']")
    assert has_element?(view, "#{batch} [data-pace]", "0,3 faixas/min")
    assert has_element?(view, "#{batch} [data-pace]", "nos últimos 10 min")
    assert has_element?(view, "#{batch} [data-pace]", "17 min")
    assert has_element?(view, batch, "Sabiá")

    # the batch folds its rows; an import step stays a row and names its place in the chain
    for job <- waiting, do: refute(has_element?(view, "#job-#{job.id}"))

    assert has_element?(
             view,
             "#job-#{step.id}",
             "Preparar faixa importada · etapa 4 de 6: Analisar áudio"
           )

    view |> element("#{batch} a", "Ver faixas") |> render_click()
    assert_patch(view, ~p"/jobs?state=active&worker=VocalReviewWorker")
    for job <- waiting, do: assert(has_element?(view, "#job-#{job.id}"))

    assert has_element?(
             view,
             "#{batch} button[phx-click=cancel_batch][data-confirm*='5 tarefas']"
           )

    view |> element("#{batch} button[phx-click=cancel_batch]") |> render_click()
    refute has_element?(view, batch)
    assert render(view) =~ "Tarefas canceladas: 5."
    assert Beatgrid.Repo.get!(Oban.Job, step.id).state == "available"
  end

  test "a young batch measures before it forecasts", %{conn: conn} do
    for _ <- 1..3, do: raw_job("MarkerAnalyzeWorker", state: "available")
    {:ok, view, _html} = live(conn, ~p"/jobs")
    assert has_element?(view, "#batch-MarkerAnalyzeWorker [data-pace]", "Medindo o ritmo.")
  end

  test "the history shows finished lots as one line and opens their tasks", %{conn: conn} do
    track = insert(:track, tag_title: "Mirele", status: :present)
    at = ~U[2026-12-01 22:17:05.000000Z]
    done = DateTime.add(at, 62, :minute)

    batch =
      for _ <- 1..3, do: raw_job("VocalReviewWorker", inserted_at: at, completed_at: done)

    for {worker, offset} <- [
          {"IntegrityCheckWorker", 0},
          {"LoudnessWorker", 90},
          {"AnalyzeWorker", 200}
        ] do
      raw_job(worker,
        args: %{"prepare" => true, "track_id" => track.id},
        inserted_at: DateTime.add(at, offset, :second),
        completed_at: DateTime.add(at, offset + 60, :second)
      )
    end

    loose = raw_job("DedupWorker", inserted_at: at, completed_at: done)

    {:ok, view, _html} = live(conn, ~p"/jobs")

    lot = "#lot-VocalReviewWorker-2026-12-01T2217"
    assert has_element?(view, lot, "Transcrever letra")
    assert has_element?(view, lot, "Concluído")
    assert has_element?(view, lot, "1h02")
    assert has_element?(view, "#lot-#{track.id}", "Mirele")
    assert has_element?(view, "#lot-#{track.id}", "Preparar faixa importada")
    assert has_element?(view, "#job-#{loose.id}", "Procurar duplicatas")
    for job <- batch, do: refute(has_element?(view, "#job-#{job.id}"))

    view |> element("#{lot} a", "Ver faixas") |> render_click()

    assert_patch(
      view,
      ~p"/jobs?#{[lote: "2026-12-01T22:17", state: "all", worker: "VocalReviewWorker"]}"
    )

    for job <- batch, do: assert(has_element?(view, "#job-#{job.id}"))
    refute has_element?(view, "#job-#{loose.id}")

    {:ok, view, _html} = live(conn, ~p"/jobs?state=all")
    view |> element("#lot-#{track.id} a", "Ver etapas") |> render_click()
    assert has_element?(view, "h2", "Mirele · tudo o que rodou nesta faixa")
    assert has_element?(view, "#jobs-list", "etapa 2 de 6: Medir loudness")
  end

  test "filters carry counts, the type list only has types with tasks, and search finds a track",
       %{conn: conn} do
    track = insert(:track, tag_title: "Sabiá", tag_artist: "Luiz Gonzaga", status: :present)
    other = insert(:track, tag_title: "Pochete", status: :present)
    measured = raw_job("LoudnessWorker", args: %{"track_id" => track.id})
    marked = raw_job("MarkerAnalyzeWorker", args: %{"track_id" => track.id})
    unrelated = raw_job("MarkerAnalyzeWorker", args: %{"track_id" => other.id})

    download =
      raw_job("DownloadWorker", args: %{"url" => "https://y/1", "title" => "Sabiá ao vivo"})

    {:ok, view, _html} = live(conn, ~p"/jobs")

    chips = view |> element("#job-state-groups") |> render()
    assert chips =~ ~r/Em andamento\s*<span[^>]*text-ink-faint[^>]*>0</
    assert chips =~ ~r/Concluídas\s*<span[^>]*>4</
    assert chips =~ ~r/Todas\s*<span[^>]*>4</

    options = view |> element("#worker-filter") |> render()
    assert options =~ ~r/Detectar marcadores · 2.*Baixar do YouTube · 1.*Medir loudness · 1/s
    refute options =~ "Escanear biblioteca"

    view |> form("#jobs-search", q: "sabiá") |> render_change()
    assert_patch(view, ~p"/jobs?q=sabi%C3%A1&state=all")
    assert has_element?(view, "h2", "Sabiá · tudo o que rodou nesta faixa")
    for job <- [measured, marked, download], do: assert(has_element?(view, "#job-#{job.id}"))
    refute has_element?(view, "#job-#{unrelated.id}")

    view |> form("#jobs-search", q: "nada disso") |> render_change()
    assert has_element?(view, "main", "Nenhuma tarefa para esta busca no histórico.")
    view |> form("#jobs-search", q: "  ") |> render_change()
    assert_patch(view, ~p"/jobs?state=all")
  end

  test "a long list loads another hundred instead of cutting silently", %{conn: conn} do
    at = ~U[2026-12-01 22:17:05.000000Z]

    Beatgrid.Repo.insert_all(
      Oban.Job,
      for index <- 1..120 do
        %{
          worker: "Beatgrid.Workers.DownloadWorker",
          queue: "youtube",
          state: "completed",
          args: %{"url" => "https://y/#{index}"},
          inserted_at: at,
          completed_at: at
        }
      end
    )

    {:ok, view, _html} = live(conn, ~p"/jobs?state=completed")
    rows = fn -> length(Regex.scan(~r/id="job-\d+"/, render(view))) end
    assert rows.() == 100

    view |> element("#jobs-load-more", "Carregar mais 100") |> render_click()
    assert rows.() == 120
    refute has_element?(view, "#jobs-load-more")
  end
end
