defmodule BeatgridWeb.ImportsLiveTest do
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  alias Beatgrid.Library.{FileInfo, Normalize, Tracks}
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Sets
  alias Beatgrid.Workers.{DedupWorker, DownloadWorker}

  import Mox
  setup :set_mox_global
  setup :verify_on_exit!
  setup :isolate_library_root

  defp download_job(title, state, batch \\ nil) do
    url = "https://www.youtube.com/watch?v=" <> Ecto.UUID.generate()

    {:ok, job} = DownloadWorker.enqueue(url, title: title, batch_id: batch)
    job |> Ecto.Changeset.change(state: state) |> Beatgrid.Repo.update!()
  end

  defp playlist_track(title, playlist_url, index, playlist_title) do
    insert(:track,
      status: :present,
      source_playlist: "youtube",
      tag_title: title,
      norm_title: String.downcase(title),
      raw_tags: %{
        "youtube_playlist_url" => playlist_url,
        "youtube_playlist_index" => index,
        "youtube_playlist_title" => playlist_title
      }
    )
  end

  setup tags do
    if root = tags[:tmp_dir] do
      File.mkdir_p!(Path.join(root, "_Inbox"))
    end

    :ok
  end

  test "batch history shows queue and execution times while a set plays", %{
    conn: conn
  } do
    batch = Ecto.UUID.generate()
    done = download_job("No balanço", "completed", batch)
    pending = download_job("Vem morena", "available", batch)
    queued = DateTime.utc_now()
    started = DateTime.add(queued, 231)

    done
    |> Ecto.Changeset.change(
      attempt: 1,
      inserted_at: queued,
      attempted_at: started,
      completed_at: DateTime.add(started, 5)
    )
    |> Beatgrid.Repo.update!()

    {:ok, view, _} = live(conn, ~p"/importados?lote=#{batch}")
    assert has_element?(view, "#download-job-#{done.id}", "Fila 3min 51s · Importação 5s")
    QuietMode.activate()

    try do
      send(view.pid, :refresh_downloads)
      assert has_element?(view, "#download-job-#{pending.id}", "Na fila")
      refute has_element?(view, "#download-job-#{pending.id}", "Aguardando o fim da reprodução")
    after
      QuietMode.deactivate()
    end

    send(view.pid, :refresh_downloads)
    refute has_element?(view, "#download-job-#{pending.id}", "Aguardando o fim da reprodução")
  end

  test "retrying a stopped download keeps the batch and never requeues a neighbor", %{conn: conn} do
    batch = Ecto.UUID.generate()
    stopped = download_job("Cheiro de terra", "discarded", batch)
    cancelled = download_job("Frevo da tarde", "cancelled", batch)
    finished = download_job("Já importada", "completed", batch)
    outside = download_job("Outro lote", "discarded", Ecto.UUID.generate())
    {:ok, view, _} = live(conn, ~p"/importados?lote=#{batch}")

    view |> element("button", "Interrompidos 2") |> render_click()
    retry = "#retry-download-#{stopped.id}"
    assert has_element?(view, retry, "Tentar novamente")
    render_click(view, "retry_download", %{"id" => to_string(outside.id), "batch" => batch})
    render_click(view, "retry_download", %{"id" => to_string(finished.id), "batch" => batch})
    assert Beatgrid.Repo.get!(Oban.Job, outside.id).state == "discarded"
    assert Beatgrid.Repo.get!(Oban.Job, finished.id).state == "completed"

    view |> element(retry) |> render_click()
    assert Beatgrid.Repo.get!(Oban.Job, stopped.id).state == "available"
    assert has_element?(view, "#download-filter-stopped[aria-pressed=true]", "Interrompidos 1")
    refute has_element?(view, "#download-job-#{stopped.id}")
    assert has_element?(view, "#retry-download-#{cancelled.id}")
    view |> element("#download-filter-pending") |> render_click()
    assert has_element?(view, "#download-job-#{stopped.id}", "Na fila")
    refute has_element?(view, retry)
    assert {:error, %Beatgrid.Error{}} = Beatgrid.Jobs.retry_batch_download(stopped.id, batch)
    assert {:error, %Beatgrid.Error{}} = Beatgrid.Jobs.retry_batch_download(outside.id, batch)

    job =
      %{}
      |> DedupWorker.new(tags: [batch])
      |> Oban.insert!()
      |> Ecto.Changeset.change(state: "discarded")
      |> Beatgrid.Repo.update!()

    assert {:error, %Beatgrid.Error{}} = Beatgrid.Jobs.retry_batch_download(job.id, batch)
    assert Beatgrid.Repo.get!(Oban.Job, job.id).state == "discarded"
  end

  test "a waiting download says whether YouTube or yt-dlp is in the way", %{conn: conn} do
    batch = Ecto.UUID.generate()

    failed = fn title, output ->
      reason = {:error, Beatgrid.YtDlpError.from_exit(1, output)}
      error = Exception.message(Oban.PerformError.exception({DownloadWorker, reason}))

      download_job(title, "retryable", batch)
      |> Ecto.Changeset.change(errors: [%{"attempt" => 1, "error" => error}])
      |> Beatgrid.Repo.update!()
    end

    limited =
      failed.("Limitada", "ERROR: x: This content isn't available, try again later. The current")

    outdated = failed.("Sem formato", "ERROR: x: Requested format is not available.")
    held = download_job("Segura no lote", "retryable", batch)

    {:ok, view, _} = live(conn, ~p"/importados?lote=#{batch}")
    assert has_element?(view, "#download-job-#{limited.id}", "por até uma hora")
    assert has_element?(view, "#download-job-#{outdated.id}", "Atualize o yt-dlp")
    assert has_element?(view, "#download-job-#{held.id}", "Esperando o limite do YouTube")
  end

  test "batch attention filters follow job changes and reset with a new batch", %{conn: conn} do
    batch = Ecto.UUID.generate()
    next_batch = Ecto.UUID.generate()
    done = download_job("Já importada", "completed", batch)
    waiting = download_job("Ainda na fila", "retryable", batch)
    failed = download_job("Cancelada pelo DJ", "cancelled", batch)
    next = download_job("Outro lote", "completed", next_batch)
    {:ok, view, _} = live(conn, ~p"/importados?lote=#{batch}")

    assert has_element?(
             view,
             "#playlist-source-#{batch}:not([open]) summary",
             "Importar outros links"
           )

    assert has_element?(view, "#download-activity progress[value='1'][max='3']")
    view |> element("button", "Pendentes 1") |> render_click()
    assert has_element?(view, "#download-job-#{waiting.id}")
    refute has_element?(view, "#download-job-#{done.id}")
    refute has_element?(view, "#download-job-#{failed.id}")

    waiting |> Ecto.Changeset.change(state: "completed") |> Beatgrid.Repo.update!()
    send(view.pid, :refresh_downloads)
    assert has_element?(view, "#download-activity", "Nenhuma pendência neste lote.")
    assert has_element?(view, "#download-activity progress[value='2'][max='3']")
    view |> element("button", "Interrompidos 1") |> render_click()
    assert has_element?(view, "#download-job-#{failed.id}")
    refute has_element?(view, "#download-job-#{done.id}")

    render_patch(view, ~p"/importados?lote=#{next_batch}")
    assert has_element?(view, "#download-job-#{next.id}")
    assert has_element?(view, "#download-activity button[aria-pressed=true]", "Todos 1")
  end

  test "lista só faixas do youtube", %{conn: conn} do
    youtube_track =
      insert(:track,
        status: :present,
        source_playlist: "youtube",
        tag_title: "Do Tubo",
        norm_title: "do tubo"
      )

    insert(:track,
      status: :present,
      source_playlist: "import",
      tag_title: "Do Disco",
      norm_title: "do disco"
    )

    {:ok, view, html} = live(conn, ~p"/importados")
    assert html =~ "Do Tubo"
    assert has_element?(view, "a[href='/track/#{youtube_track.id}?from=imports']", "Do Tubo")
    refute html =~ "Do Disco"
  end

  test "toggle Ouro marca manual", %{conn: conn} do
    t = insert(:track, status: :present, source_playlist: "youtube", tag_title: "Marcar")

    {:ok, view, _} = live(conn, ~p"/importados")
    button = "button[phx-click=toggle_gold][phx-value-id='#{t.id}']"
    assert has_element?(view, button <> "[aria-pressed=false]")
    view |> element(button) |> render_click()

    assert Tracks.get(t.id).gold_manual == true
    assert has_element?(view, button <> "[aria-pressed=true]")

    view |> element(button) |> render_click()
    assert is_nil(Tracks.get(t.id).gold_manual)
    assert has_element?(view, button <> "[aria-pressed=false]")
  end

  test "toggle Ouro mantém o estado automático e informa faixa ausente", %{conn: conn} do
    track =
      insert(:track,
        status: :present,
        source_playlist: "youtube",
        tag_title: "Rara",
        gold_status: :candidate
      )

    {:ok, view, _} = live(conn, ~p"/importados")
    button = "button[phx-click=toggle_gold][phx-value-id='#{track.id}']"
    assert has_element?(view, button <> "[aria-pressed=true]", "Ouro?")

    view |> element(button) |> render_click()
    assert Tracks.get(track.id).gold_manual == false
    assert has_element?(view, button <> "[aria-pressed=false]")

    view |> element(button) |> render_click()
    assert is_nil(Tracks.get(track.id).gold_manual)
    assert has_element?(view, button <> "[aria-pressed=true]", "Ouro?")

    render_click(view, "toggle_gold", %{"id" => Ecto.UUID.generate()})
    assert has_element?(view, "#flash-error", "Faixa não encontrada")
    assert has_element?(view, button <> "[aria-pressed=true]", "Ouro?")
  end

  @tag :tmp_dir
  test "delete requires the online row and the revision named in the confirmation",
       %{conn: conn, tmp_dir: root} do
    t = insert(:track, source_playlist: "youtube", rel_path: "before.mp3")
    hidden = insert(:track, source_playlist: "other")
    {:ok, view, _} = live(conn, ~p"/importados")
    button = "button[phx-click=prepare_delete][phx-value-id='#{t.id}']"
    confirm = "button[phx-click=delete][phx-value-id='#{t.id}']"
    refute has_element?(view, confirm)
    old = %{"id" => t.id, "version" => Beatgrid.Library.deletion_version(t)}
    render_click(view, "delete", %{"id" => t.id})
    assert Tracks.get(t.id)

    render_click(view, "prepare_delete", %{
      "id" => hidden.id,
      "version" => Beatgrid.Library.deletion_version(hidden)
    })

    assert Tracks.get(hidden.id)
    refute has_element?(view, "[role=alertdialog]")
    view |> element(button) |> render_click()
    assert has_element?(view, "[role=alertdialog]", "before.mp3")
    File.write!(Path.join(root, "after.mp3"), "replacement")

    {:ok, _} =
      Tracks.update(t, %{
        rel_path: "after.mp3",
        content_sha256: FileInfo.sha256(Path.join(root, "after.mp3"))
      })

    view |> element(confirm) |> render_click()
    assert has_element?(view, "#flash-error", "Confira o arquivo")
    render_click(view, "prepare_delete", old)
    refute has_element?(view, "[role=alertdialog]")
    view |> element(button) |> render_click()
    assert has_element?(view, "[role=alertdialog]", "after.mp3")

    [token] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(confirm)
      |> LazyHTML.attribute("phx-value-token")

    render_patch(view, ~p"/importados?origem=local")
    render_click(view, "delete", %{"id" => t.id, "token" => token})

    assert Tracks.get(t.id).rel_path == "after.mp3"
    assert File.read!(Path.join(root, "after.mp3")) == "replacement"
  end

  @tag :tmp_dir
  test "apagar avisa quando o arquivo não pôde ser removido", %{conn: conn, tmp_dir: root} do
    # A directory at the track's path makes File.rm fail, like a locked file would.
    File.mkdir_p!(Path.join(root, "_Inbox/preso.mp3"))

    t =
      insert(:track,
        status: :present,
        source_playlist: "youtube",
        rel_path: "_Inbox/preso.mp3",
        filename: "preso.mp3"
      )

    {:ok, view, _} = live(conn, ~p"/importados")
    view |> element("#prepare-delete-#{t.id}") |> render_click()

    assert has_element?(view, "#flash-error", "Não foi possível apagar a faixa.")
    assert Tracks.get(t.id)
  end

  @tag :tmp_dir
  test "apagar remove arquivo e registro", %{conn: conn, tmp_dir: root} do
    path = Path.join(root, "_Inbox/del.mp3")
    File.write!(path, "audio")

    t =
      insert(:track,
        status: :present,
        source_playlist: "youtube",
        tag_artist: "Trio da Praça",
        tag_title: "Noite de sábado",
        rel_path: "_Inbox/del.mp3",
        content_sha256: FileInfo.sha256(path),
        filename: "del.mp3"
      )

    {:ok, view, _} = live(conn, ~p"/importados")
    view |> element("#prepare-delete-#{t.id}") |> render_click()
    assert has_element?(view, "[role=alertdialog]", "O arquivo sai do disco e não tem volta.")
    assert has_element?(view, "#delete-question", "Noite de sábado")
    assert has_element?(view, "#delete-credit", "Trio da Praça")
    assert has_element?(view, "#delete-path", "_Inbox/del.mp3")
    assert File.exists?(path)
    view |> element("button[phx-click=delete][phx-value-id='#{t.id}']") |> render_click()

    refute File.exists?(path)
    assert is_nil(Tracks.get(t.id))
  end

  test "agrupa por playlist e só mostra as faixas ao expandir", %{conn: conn} do
    p = "https://youtube.com/playlist?list=ROLE"
    playlist_track("Faixa Um", p, 1, "Meu Rolê")
    playlist_track("Faixa Dois", p, 2, "Meu Rolê")

    {:ok, view, html} = live(conn, ~p"/importados")
    assert html =~ "Meu Rolê"
    assert html =~ "2 faixas"
    refute html =~ "Faixa Um"
    list_id = "imported-playlist-" <> Base.url_encode64(p, padding: false)
    assert has_element?(view, "##{list_id}[hidden]")

    assert has_element?(
             view,
             "button[phx-click=toggle_playlist][aria-expanded=false][aria-controls='#{list_id}']",
             "Meu Rolê"
           )

    html = view |> element("button[phx-click=toggle_playlist]", "Meu Rolê") |> render_click()
    assert has_element?(view, "button[phx-click=toggle_playlist][aria-expanded=true]", "Meu Rolê")
    refute has_element?(view, "##{list_id}[hidden]")
    assert html =~ "Faixa Um"
    assert html =~ "Faixa Dois"
  end

  test "distingue playlists com o mesmo nome pela primeira faixa", %{conn: conn} do
    first = "https://youtube.com/playlist?list=ROOTS"
    second = "https://youtube.com/playlist?list=MPB"
    playlist_track("Forró de Mané Vito", first, 1, nil)
    playlist_track("O Xote das Meninas", first, 2, nil)
    playlist_track("Sina", second, 1, nil)

    {:ok, view, html} = live(conn, ~p"/importados")

    assert has_element?(
             view,
             "button[phx-click=toggle_playlist][phx-value-key='#{first}']",
             "Forró de Mané Vito"
           )

    assert has_element?(
             view,
             "button[phx-click=toggle_playlist][phx-value-key='#{second}']",
             "Sina"
           )

    refute html =~ "O Xote das Meninas"
  end

  test "vídeo avulso (sem playlist) aparece em Avulsas", %{conn: conn} do
    insert(:track,
      status: :present,
      source_playlist: "youtube",
      tag_title: "Solo",
      raw_tags: %{"youtube_url" => "https://youtu.be/x"}
    )

    {:ok, _view, html} = live(conn, ~p"/importados")
    assert html =~ "Avulsas"
    assert html =~ "Solo"
  end

  test "keeps the source title available without repeating the recording or inventing missing metrics",
       %{conn: conn} do
    url = "https://youtu.be/abcdefghijk"

    insert(:track,
      status: :present,
      source_playlist: "youtube",
      tag_artist: "Trio",
      tag_title: "Dois passos",
      raw_tags: %{"youtube_url" => url, "youtube_title" => "Trio - Dois passos"},
      youtube_views: nil,
      youtube_published_at: nil
    )

    insert(:track,
      status: :present,
      source_playlist: "youtube",
      tag_artist: "Trio",
      tag_title: "Baião",
      raw_tags: %{"youtube_title" => "Gravação do ensaio"}
    )

    insert(:track,
      status: :present,
      source_playlist: "youtube",
      tag_artist: "Nara Serpa",
      tag_title: "Xote",
      raw_tags: %{"youtube_title" => "NARA SERPA - Xote (Áudio Oficial)"}
    )

    {:ok, view, _} = live(conn, ~p"/importados")
    assert has_element?(view, "li p", ~r/^\s*NARA SERPA - Xote \(Áudio Oficial\)\s*$/)
    assert has_element?(view, ~s(a[href="#{url}"][title="Trio - Dois passos"]))
    refute has_element?(view, "li p", "Trio - Dois passos")
    assert has_element?(view, "li p", "Trio · Gravação do ensaio")
    refute has_element?(view, "li p", "— views")
  end

  test "criar set gera um RecSet na ordem da playlist e navega pra ele", %{conn: conn} do
    p = "https://youtube.com/playlist?list=SET"
    playlist_track("A", p, 1, "Festa")
    playlist_track("B", p, 2, "Festa")

    {:ok, view, _} = live(conn, ~p"/importados")

    assert {:error, {:live_redirect, %{to: to}}} = render_click(view, "create_set", %{"key" => p})
    assert to =~ ~r{^/set/}

    set = Sets.list() |> List.first()
    assert set.name == "Festa"
    assert Enum.map(Sets.entries(set), & &1.track.tag_title) == ~w(A B)
    # consecutive pairs auto-connected (the opener has no incoming transition)
    assert [%{transition: nil}, %{transition: %{"enabled" => true}}] = Sets.entries(set)
  end

  test "recent download activity exposes older terminal failures and updates after retry", %{
    conn: conn
  } do
    failed = download_job("Antiga com falha", "discarded")
    cancelled = download_job("Antiga cancelada", "cancelled")

    for i <- 1..8, do: download_job("Importada #{i}", "completed")
    download_job("Tentativa pendente", "retryable")

    %{}
    |> DedupWorker.new()
    |> Oban.insert!()
    |> Ecto.Changeset.change(state: "discarded")
    |> Beatgrid.Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/importados")
    refute has_element?(view, "#download-activity li", "Antiga com falha")
    refute has_element?(view, "#download-activity li", "Antiga cancelada")
    assert has_element?(view, "#download-failures", "Falhas e cancelamentos no histórico: 2")

    assert has_element?(
             view,
             "#download-queue-link[href='/jobs?state=failed&worker=DownloadWorker']"
           )

    refute has_element?(view, "#download-activity a[href='/jobs?worker=DownloadWorker']")

    :ok = Beatgrid.Jobs.retry(failed.id)
    send(view.pid, :refresh_downloads)
    assert has_element?(view, "#download-failures", "Falhas e cancelamentos no histórico: 1")

    :ok = Beatgrid.Jobs.retry(cancelled.id)
    send(view.pid, {:youtube_tick})
    refute has_element?(view, "#download-failures")
    assert has_element?(view, "#download-queue-link[href='/jobs?worker=DownloadWorker']")
  end

  test "a batch counts only its own terminal failures and labels the global queue destination", %{
    conn: conn
  } do
    batch = Ecto.UUID.generate()
    other_batch = Ecto.UUID.generate()
    download_job("Falha de outro lote", "discarded", other_batch)
    download_job("Faixa deste lote", "completed", batch)
    retryable = download_job("Tentativa deste lote", "retryable", batch)

    {:ok, view, _} = live(conn, ~p"/importados?lote=#{batch}")
    assert has_element?(view, "#download-activity", "Lote de downloads")
    assert has_element?(view, "#download-activity li", "Faixa deste lote")
    refute has_element?(view, "#download-activity li", "Falha de outro lote")
    refute has_element?(view, "#download-failures")
    assert has_element?(view, "#download-queue-link[href='/jobs?worker=DownloadWorker']")

    retryable |> Ecto.Changeset.change(state: "discarded") |> Beatgrid.Repo.update!()
    send(view.pid, :refresh_downloads)
    assert has_element?(view, "#download-failures", "Falhas e cancelamentos neste lote: 1")

    assert has_element?(
             view,
             "#download-queue-link[href='/jobs?state=failed&worker=DownloadWorker']",
             "Ver falhas de todos os downloads"
           )

    view |> element("#download-recent-link") |> render_click()
    assert_patch(view, ~p"/importados")
    assert has_element?(view, "#download-failures", "Falhas e cancelamentos no histórico: 2")
  end

  test "an empty batch keeps a way back to recent downloads", %{conn: conn} do
    batch = Ecto.UUID.generate()
    download_job("Falha de outro lote", "discarded")
    {:ok, view, _} = live(conn, ~p"/importados?lote=#{batch}")
    assert has_element?(view, "#download-activity", "Nenhum download encontrado neste lote")
    refute has_element?(view, "#download-failures")
    view |> element("#download-recent-link") |> render_click()
    assert_patch(view, ~p"/importados")
    assert has_element?(view, "#download-failures", "Falhas e cancelamentos no histórico: 1")
  end

  test "the video preview opens the exact existing recording and leaves it unselected", %{
    conn: conn
  } do
    id = "ZvODpklNB2c"
    url = "https://www.youtube.com/watch?v=" <> id

    exact =
      insert(:track,
        source_playlist: "youtube",
        raw_tags: %{"youtube_url" => "https://youtu.be/" <> id},
        tag_title: "A gravação já renomeada",
        genre_folder: "mpb"
      )

    other = insert(:track, source_playlist: "youtube", tag_title: "Título do vídeo")

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn ^url ->
      {:ok, [%{id: id, title: "Título do vídeo", url: url}]}
    end)

    {:ok, view, _} = live(conn, ~p"/importados")
    view |> form("#link-preview", %{urls: url}) |> render_submit()
    render_async(view)

    assert has_element?(
             view,
             "#video-preview-#{id} a[href='/track/#{exact.id}?from=imports']",
             "Abrir faixa"
           )

    refute has_element?(view, "#video-preview-#{id} a[href^='/track/#{other.id}']")
    refute has_element?(view, "#video-preview-#{id} input[checked]")
    assert has_element?(view, "#confirm-downloads button[disabled]", "Baixar 0 faixas")
    refute_enqueued(worker: DownloadWorker)

    view |> form("#confirm-downloads", %{ids: [id]}) |> render_change()
    assert has_element?(view, "#video-preview-#{id} input[checked]")
    refute_enqueued(worker: DownloadWorker)
    view |> form("#confirm-downloads") |> render_submit()
    assert_enqueued(worker: DownloadWorker, args: %{video_id: id})
  end

  test "completed download links are exact even with import filters hiding the track", %{
    conn: conn
  } do
    id = "ZvODpklNB2c"
    url = "https://www.youtube.com/watch?v=" <> id
    batch = Ecto.UUID.generate()
    {:ok, job} = DownloadWorker.enqueue(url, video_id: id, title: "Gravação", batch_id: batch)
    {:ok, view, _} = live(conn, ~p"/importados?lote=#{batch}")
    row = "#download-job-#{job.id}"
    refute has_element?(view, "#{row} a[href^='/track/']")

    exact =
      insert(:track,
        source_playlist: "youtube",
        raw_tags: %{"youtube_url" => url <> "&list=PLabc"},
        genre_folder: "mpb"
      )

    job |> Ecto.Changeset.change(state: "completed") |> Beatgrid.Repo.update!()
    send(view.pid, {:youtube_tick})

    assert has_element?(
             view,
             "#{row} a[href='/track/#{exact.id}?from=imports&lote=#{batch}']",
             "Abrir faixa"
           )

    view |> element("button[phx-value-key=unfiled]") |> render_click()
    assert has_element?(view, "#{row} a[href='/track/#{exact.id}?from=imports&lote=#{batch}']")

    insert(:track, source_playlist: "youtube", raw_tags: %{"youtube_url" => url})
    send(view.pid, :refresh_downloads)
    refute has_element?(view, "#{row} a[href^='/track/']")
    assert has_element?(view, row, "Mais de uma faixa com este vídeo")
  end

  test "reviewing a watch link with a radio only queues the confirmed video", %{conn: conn} do
    url = "https://www.youtube.com/watch?v=ZvODpklNB2c"

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn ^url ->
      {:ok, [%{id: "ZvODpklNB2c", title: "Mestre Zinho - Queijinho do amor", url: url}]}
    end)

    {:ok, view, _} = live(conn, ~p"/importados")

    view
    |> form("#link-preview", %{urls: url <> "&list=RDZvODpklNB2c&start_radio=1"})
    |> render_submit()

    assert render_async(view) =~ "Mestre Zinho - Queijinho do amor"
    refute_enqueued(worker: Beatgrid.Workers.DownloadWorker)
    refute_enqueued(worker: Beatgrid.Workers.ExpandWorker)
    view |> form("#confirm-downloads") |> render_submit()
    assert_enqueued(worker: Beatgrid.Workers.DownloadWorker, args: %{url: url, playlist_url: nil})
    assert has_element?(view, "#download-activity", "Na fila")
    batch_url = assert_patch(view)
    assert batch_url =~ "/importados?lote="

    view |> element("#import-sources a", "Pasta ou arquivo") |> render_click()
    assert_patch(view, ~p"/importados?origem=local")
    refute has_element?(view, "#download-activity")

    view |> element("#import-sources a", "YouTube e Spotify") |> render_click()
    assert_patch(view, batch_url)
    assert has_element?(view, "#download-activity", "Queijinho do amor")

    {:ok, reloaded, _} = live(conn, batch_url)
    assert has_element?(reloaded, "#download-activity", "Queijinho do amor")
  end

  test "a late confirmation cannot borrow a shared video from a newer playlist review", %{
    conn: conn
  } do
    first = "https://www.youtube.com/playlist?list=PLfirst"
    second = "https://www.youtube.com/playlist?list=PLsecond"
    shared = %{id: "aaaaaaaaaaa", title: "Xote das duas listas"}
    other = %{id: "bbbbbbbbbbb", title: "Só na segunda lista"}

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn ^first -> {:ok, [shared]} end)

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn ^second ->
      {:ok, [other, shared]}
    end)

    {:ok, view, _} = live(conn, ~p"/importados")

    view |> form("#link-preview", %{urls: first}) |> render_submit()
    render_async(view)
    old_form = download_form_data(view, [shared.id])

    view |> form("#link-preview", %{urls: second}) |> render_submit()
    render_async(view)
    render_submit(view, "confirm_downloads", old_form)
    refute_enqueued(worker: DownloadWorker)
    assert has_element?(view, "#video-preview-bbbbbbbbbbb", other.title)

    render_change(view, "select_downloads", old_form)
    refute has_element?(view, "#confirm-downloads input[checked]")
    render_click(view, "toggle_playlist_selection", Map.take(old_form, ["review_id"]))
    refute has_element?(view, "#confirm-downloads input[checked]")

    view |> form("#confirm-downloads", %{ids: [other.id]}) |> render_submit()
    assert [job] = all_enqueued(worker: DownloadWorker)

    assert %{"video_id" => "bbbbbbbbbbb", "playlist_url" => ^second, "playlist_index" => 1} =
             job.args
  end

  test "an online confirmation cannot take the DJ out of the local import tab", %{conn: conn} do
    video = "aaaaaaaaaaa"
    url = "https://www.youtube.com/watch?v=" <> video

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn ^url ->
      {:ok, [%{id: video, title: "Baião de abertura"}]}
    end)

    {:ok, view, _} = live(conn, ~p"/importados")
    view |> form("#link-preview", %{urls: url}) |> render_submit()
    render_async(view)
    confirmation = download_form_data(view, [video])

    render_patch(view, ~p"/importados?origem=local")
    render_submit(view, "confirm_downloads", confirmation)
    refute_enqueued(worker: DownloadWorker)
    render_change(view, "select_downloads", %{confirmation | "ids" => []})

    render_patch(view, ~p"/importados")
    assert has_element?(view, "#confirm-downloads input[value=aaaaaaaaaaa][checked]")
    view |> form("#confirm-downloads") |> render_submit()
    assert [job] = all_enqueued(worker: DownloadWorker)
    assert job.args["video_id"] == video
  end

  @tag :tmp_dir
  test "Spotify creates an ordered set from local audio and the missing version the DJ chooses",
       %{conn: conn, tmp_dir: root} do
    saved = insert(:track, rel_path: "local.mp3", norm_artist: "trio", norm_title: "local")
    File.write!(Path.join(root, saved.rel_path), "audio")
    url = "https://open.spotify.com/playlist/2qq0JHZ3xzT6YNlVAWIr73"

    stub(Beatgrid.Spotify.PlaylistMock, :fetch, fn _ ->
      {:ok,
       %{
         title: "Set do baile",
         tracks: [%{artist: "Trio", title: "Nova"}, %{artist: "Trio", title: "Local"}]
       }}
    end)

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn "ytsearch3:Trio Nova" ->
      {:ok, [%{id: "aaaaaaaaaaa", title: "Estúdio"}, %{id: "bbbbbbbbbbb", title: "Ao vivo"}]}
    end)

    {:ok, view, _} = live(conn, ~p"/importados")
    view |> form("#link-preview", %{urls: url}) |> render_submit()
    render_async(view)
    view |> element("#prepare-playlist-set") |> render_click()
    render_async(view)
    assert has_element?(view, "#playlist-set-versions", "Usar faixa da biblioteca")

    view
    |> form("#playlist-set-versions", %{versions: %{"0" => "bbbbbbbbbbb"}})
    |> render_submit()

    receipt = assert_patch(view)
    assert [set] = Sets.list()
    assert Enum.map(Sets.entries(set), & &1.track.id) == [saved.id]
    assert [%{args: %{"video_id" => "bbbbbbbbbbb"}}] = all_enqueued(worker: DownloadWorker)

    {:ok, reloaded, _} = live(conn, receipt)
    assert has_element?(reloaded, "#playlist-set-receipt a[href='/set/#{set.id}']", "Abrir set")
    reloaded |> form("#link-preview", %{urls: url <> "?si=shared"}) |> render_submit()
    render_async(reloaded)
    assert has_element?(reloaded, "#open-playlist-set[href='/set/#{set.id}']")
    refute has_element?(reloaded, "#prepare-playlist-set")
  end

  test "the DJ can request a specific video instead of any of the suggested versions", %{
    conn: conn
  } do
    expect(Beatgrid.Spotify.PlaylistMock, :fetch, fn _ ->
      {:ok, %{title: "Feira", tracks: [%{artist: "Trio", title: "Nova"}]}}
    end)

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn "ytsearch3:Trio Nova" ->
      {:ok, [%{id: "aaaaaaaaaaa", title: "Nova ao vivo"}]}
    end)

    {:ok, view, _} = live(conn, ~p"/importados")

    view
    |> form("#link-preview", %{urls: "spotify:playlist:2qq0JHZ3xzT6YNlVAWIr73"})
    |> render_submit()

    render_async(view)
    view |> element("#prepare-playlist-set") |> render_click()
    render_async(view)
    assert has_element?(view, "#set-version-0 option[value=link]", "Usar outro link")
    refute_enqueued(worker: DownloadWorker)

    view
    |> form("#playlist-set-versions", %{
      versions: %{"0" => "link"},
      alternatives: %{"0" => "https://youtu.be/bbbbbbbbbbb"}
    })
    |> render_submit()

    assert_patch(view)
    assert [%{args: %{"video_id" => "bbbbbbbbbbb"}}] = all_enqueued(worker: DownloadWorker)
  end

  test "leaving version review preserves the playlist filter and invalidates the confirmation",
       %{conn: conn} do
    expect(Beatgrid.Spotify.PlaylistMock, :fetch, fn _ ->
      {:ok, %{title: "Feira", tracks: [%{artist: "Trio", title: "Nova"}]}}
    end)

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn "ytsearch3:Trio Nova" ->
      {:ok, [%{id: "aaaaaaaaaaa", title: "Ao vivo", duration_s: 183}]}
    end)

    {:ok, view, _} = live(conn, ~p"/importados")

    view
    |> form("#link-preview", %{urls: "spotify:playlist:2qq0JHZ3xzT6YNlVAWIr73"})
    |> render_submit()

    render_async(view)
    view |> element("#spotify-filters [phx-value-filter=missing]") |> render_click()
    view |> element("#prepare-playlist-set") |> render_click()
    render_async(view)
    assert has_element?(view, "#set-version-0 option", "03:03")

    [token] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#playlist-set-versions input[name=review_id]")
      |> LazyHTML.attribute("value")

    view |> element("#back-to-playlist") |> render_click()
    refute has_element?(view, "#playlist-set-versions")
    assert has_element?(view, "#spotify-filters [phx-value-filter=missing][aria-pressed=true]")
    assert has_element?(view, "#spotify-tracks", "Nova")
    refute has_element?(view, "#prepare-playlist-set[phx-value-review_id='#{token}']")

    render_submit(view, "confirm_playlist_set", %{
      "review_id" => token,
      "versions" => %{"0" => "aaaaaaaaaaa"}
    })

    assert Sets.list() == []
    refute_enqueued(worker: DownloadWorker)
  end

  test "closing a playlist set receipt returns an empty, focused link field for the next playlist",
       %{conn: conn} do
    first = "https://open.spotify.com/playlist/2qq0JHZ3xzT6YNlVAWIr73"
    next = "https://open.spotify.com/playlist/3rr0JHZ3xzT6YNlVAWIr74"

    stub(Beatgrid.Spotify.PlaylistMock, :fetch, fn
      "2qq0JHZ3xzT6YNlVAWIr73" ->
        {:ok, %{title: "Set do baile", tracks: [%{artist: "Trio", title: "Nova"}]}}

      "3rr0JHZ3xzT6YNlVAWIr74" ->
        {:ok, %{title: "Segundo baile", tracks: [%{artist: "Trio", title: "Outra"}]}}
    end)

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn "ytsearch3:Trio Nova" ->
      {:ok, [%{id: "aaaaaaaaaaa", title: "Estúdio"}]}
    end)

    {:ok, view, _} = live(conn, ~p"/importados")
    view |> form("#link-preview", %{urls: first}) |> render_submit()
    render_async(view)
    view |> element("#prepare-playlist-set") |> render_click()
    render_async(view)

    view
    |> form("#playlist-set-versions", %{versions: %{"0" => "aaaaaaaaaaa"}})
    |> render_submit()

    assert_patch(view)
    assert has_element?(view, "#playlist-set-receipt", "Set do baile")

    view |> element("#close-playlist-result") |> render_click()

    assert_patch(view, ~p"/importados")
    refute has_element?(view, "#playlist-set-receipt")
    assert has_element?(view, "#playlist-source[open] #import-urls[data-focus-request='1']")
    assert view |> element("#import-urls") |> render() =~ ~r{></textarea>}
    assert [%{args: %{"video_id" => "aaaaaaaaaaa"}}] = all_enqueued(worker: DownloadWorker)

    view |> form("#link-preview", %{urls: next}) |> render_submit()
    render_async(view)
    assert has_element?(view, "#online-import-title", "Segundo baile")
    assert has_element?(view, "#prepare-playlist-set")
  end

  test "the YouTube playlist button includes every entry while ordinary downloads follow checkboxes",
       %{conn: conn} do
    url = "https://www.youtube.com/playlist?list=PLbutton"

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn ^url ->
      {:ok,
       [
         %{id: "aaaaaaaaaaa", title: "A", playlist_title: "Baile"},
         %{id: "bbbbbbbbbbb", title: "B", playlist_title: "Baile"}
       ]}
    end)

    {:ok, view, _} = live(conn, ~p"/importados")
    view |> form("#link-preview", %{urls: url}) |> render_submit()
    render_async(view)
    refute has_element?(view, "#confirm-downloads input[checked]")
    view |> element("#prepare-playlist-set") |> render_click()
    assert_patch(view)
    assert [set] = Sets.list()
    assert set.name == "Baile"
    assert length(all_enqueued(worker: DownloadWorker)) == 2
    assert has_element?(view, "#playlist-set-receipt", "0 de 2")
  end

  test "a reviewed subset preserves its original playlist positions", %{conn: conn} do
    url = "https://www.youtube.com/playlist?list=PLabc"

    entries =
      for {id, title} <- [{"aaaaaaaaaaa", "Primeira"}, {"bbbbbbbbbbb", "Segunda"}] do
        %{
          id: id,
          title: title,
          url: "https://www.youtube.com/watch?v=" <> id,
          playlist_title: "Festa"
        }
      end

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn ^url -> {:ok, entries} end)
    {:ok, view, _} = live(conn, ~p"/importados")
    view |> form("#link-preview", %{urls: url}) |> render_submit()
    assert render_async(view) =~ "Festa"
    refute has_element?(view, "#confirm-downloads input[checked]")
    assert has_element?(view, "#confirm-downloads button[type=submit][disabled]")
    view |> element("#playlist-selection", "Selecionar todas") |> render_click()
    assert has_element?(view, "#confirm-downloads input[value=aaaaaaaaaaa][checked]")
    assert has_element?(view, "#confirm-downloads input[value=bbbbbbbbbbb][checked]")
    refute_enqueued(worker: Beatgrid.Workers.DownloadWorker)
    view |> element("#playlist-selection", "Limpar seleção") |> render_click()
    refute has_element?(view, "#confirm-downloads input[checked]")

    render_submit(
      view,
      "confirm_downloads",
      download_form_data(view, ["bbbbbbbbbbb", "unreviewed"])
    )

    assert [job] = all_enqueued(worker: Beatgrid.Workers.DownloadWorker)
    assert job.args["playlist_index"] == 2
    assert job.args["video_id"] == "bbbbbbbbbbb"
  end

  test "a second batch follows an already queued video without starting another job", %{
    conn: conn
  } do
    url = "https://www.youtube.com/watch?v=ZvODpklNB2c"

    stub(Beatgrid.YouTube.DownloaderMock, :list_entries, fn ^url ->
      {:ok, [%{id: "ZvODpklNB2c", title: "Queijinho", url: url}]}
    end)

    for _ <- 1..2 do
      {:ok, view, _} = live(conn, ~p"/importados")
      view |> form("#link-preview", %{urls: url}) |> render_submit()
      render_async(view)
      view |> form("#confirm-downloads") |> render_submit()
      assert_patch(view)
      assert has_element?(view, "#download-activity", "Queijinho")
    end

    assert [_] = all_enqueued(worker: Beatgrid.Workers.DownloadWorker)
  end

  test "a shared Spotify track opens versions directly and auditions only the reviewed video", %{
    conn: conn
  } do
    spotify_id = "4uLU6hMCjMI75M1A2tKUQC"
    url = "https://open.spotify.com/intl-pt/track/#{spotify_id}?si=abc"

    expect(Beatgrid.Spotify.PlaylistMock, :fetch, fn {:track, ^spotify_id} ->
      {:ok, %{title: "Vem morena", tracks: [%{artist: "Trio", title: "Vem morena"}]}}
    end)

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn "ytsearch3:Trio Vem morena" ->
      {:ok,
       [
         %{id: "aaaaaaaaaaa", title: "Estúdio", channel: "Trio Oficial", duration_s: 198},
         %{id: "bbbbbbbbbbb", title: "Ao vivo"}
       ]}
    end)

    {:ok, view, _} = live(conn, ~p"/importados")
    view |> form("#link-preview", %{urls: url}) |> render_submit()
    render_async(view)
    render_async(view)
    assert has_element?(view, "#spotify-version-heading", "Vem morena")
    refute has_element?(view, "#back-to-spotify")
    assert has_element?(view, "#video-preview-aaaaaaaaaaa", "Trio Oficial")
    assert has_element?(view, "#video-preview-aaaaaaaaaaa", "03:18")
    refute has_element?(view, "#audition-panel iframe, #confirm-downloads input[checked]")
    render_click(view, "toggle_audition", %{"id" => "ccccccccccc"})
    refute has_element?(view, "#audition-panel iframe")
    view |> element("#audition-aaaaaaaaaaa") |> render_click()

    assert has_element?(
             view,
             "#audition-panel iframe[src^='https://www.youtube-nocookie.com/embed/aaaaaaaaaaa?']"
           )

    view |> element("#audition-bbbbbbbbbbb") |> render_click()
    refute has_element?(view, "#audition-player-aaaaaaaaaaa")
    assert has_element?(view, "#audition-player-bbbbbbbbbbb")
    refute has_element?(view, "#confirm-downloads input[checked]")
    refute_enqueued(worker: DownloadWorker)
    view |> element("#audition-aaaaaaaaaaa") |> render_click()
    assert has_element?(view, "#audition-player-aaaaaaaaaaa")
    confirmation = download_form_data(view, ["bbbbbbbbbbb"])
    render_submit(view, "confirm_downloads", confirmation)
    receipt = assert_patch(view)
    render_submit(view, "confirm_downloads", confirmation)

    assert [job] = all_enqueued(worker: DownloadWorker)
    assert job.args["video_id"] == "bbbbbbbbbbb"
    assert has_element?(view, "#download-activity", "Ao vivo")
    refute has_element?(view, "[role=alert]", "Selecione ao menos uma faixa.")
    refute has_element?(view, "#audition-panel iframe, #spotify-catalog")
    {:ok, reloaded, _html} = live(conn, receipt)
    assert has_element?(reloaded, "#download-activity", "Ao vivo")
  end

  @tag :tmp_dir
  test "Spotify keeps ambiguous local recordings in the library filter without linking either as the match",
       %{
         conn: conn,
         tmp_dir: root
       } do
    for file <- ["radio.mp3", "show.mp3"] do
      insert(:track, rel_path: file, norm_artist: "trio", norm_title: "balanco")
      File.write!(Path.join(root, file), file)
    end

    stub(Beatgrid.Spotify.PlaylistMock, :fetch, fn _ ->
      {:ok, %{title: "Balanço", tracks: [%{artist: "Trio", title: "Balanço"}]}}
    end)

    test_pid = self()

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn "ytsearch3:Trio Balanço" ->
      send(test_pid, {:finding_versions, self()})

      receive do
        :return_versions -> {:ok, [%{id: "aaaaaaaaaaa", title: "Show do Trio"}]}
      end
    end)

    {:ok, view, _} = live(conn, ~p"/importados")

    view
    |> form("#link-preview", %{urls: "spotify:track:4uLU6hMCjMI75M1A2tKUQC"})
    |> render_submit()

    assert_receive {:finding_versions, search}, 2_000
    refute has_element?(view, "#spotify-versions a[href^='/track/']")

    assert has_element?(
             view,
             "#spotify-versions",
             "2 faixas com este artista e título na biblioteca"
           )

    send(search, :return_versions)
    render_async(view, 2_000)
    assert has_element?(view, "#video-preview-aaaaaaaaaaa", "Show do Trio")

    view
    |> form("#link-preview", %{urls: "spotify:playlist:2qq0JHZ3xzT6YNlVAWIr73"})
    |> render_submit()

    render_async(view)
    view |> element("#spotify-filters button", "Na biblioteca 1") |> render_click()
    refute has_element?(view, "#spotify-tracks a[href^='/track/']")

    assert has_element?(
             view,
             "#spotify-tracks",
             "2 faixas com este artista e título na biblioteca"
           )

    assert has_element?(view, "#spotify-filters button", "Faltam 0")
  end

  test "Spotify references offer concrete video versions with no automatic selection", %{
    conn: conn
  } do
    existing =
      insert(:track,
        source_playlist: "youtube",
        raw_tags: %{"youtube_url" => "https://youtu.be/aaaaaaaaaaa"}
      )

    expect(Beatgrid.Spotify.PlaylistMock, :fetch, fn "2qq0JHZ3xzT6YNlVAWIr73" ->
      {:ok,
       %{
         title: "balanço venenoso",
         tracks: [%{artist: "Joaozinho Do Exu", title: "Queijinho do Amor"}]
       }}
    end)

    expect(
      Beatgrid.YouTube.DownloaderMock,
      :list_entries,
      fn "ytsearch3:Joaozinho Do Exu Queijinho do Amor" ->
        {:ok, [%{id: "aaaaaaaaaaa", title: "Versão ao vivo", playlist_title: "Resultados"}]}
      end
    )

    {:ok, view, _} = live(conn, ~p"/importados")

    view
    |> form("#link-preview", %{urls: "https://open.spotify.com/playlist/2qq0JHZ3xzT6YNlVAWIr73"})
    |> render_submit()

    assert render_async(view) =~ "balanço venenoso"
    view |> element("button[phx-click=find_version]") |> render_click()
    assert render_async(view) =~ "Versão ao vivo"

    assert has_element?(
             view,
             "#video-preview-aaaaaaaaaaa a[href='/track/#{existing.id}?from=imports']",
             "Abrir faixa"
           )

    assert has_element?(view, "#confirm-downloads button[disabled]", "Baixar 0 faixas")
    refute has_element?(view, "#confirm-downloads input[checked]")
    refute_enqueued(worker: Beatgrid.Workers.DownloadWorker)

    render_change(
      form(view, "#link-preview", %{urls: "https://www.youtube.com/watch?v=ZvODpklNB2c"})
    )

    refute has_element?(view, "#confirm-downloads")
    refute has_element?(view, "button[phx-click=find_version]")
  end

  test "a Spotify playlist cut short by the public preview says so before the set", %{conn: conn} do
    expect(Beatgrid.Spotify.PlaylistMock, :fetch, fn _ ->
      tracks = [%{artist: "Trio", title: "Primeira"}]
      {:ok, %{title: "Baile", tracks: tracks, partial?: true, unread: 2}}
    end)

    {:ok, view, _} = live(conn, ~p"/importados")

    view
    |> form("#link-preview", %{urls: "spotify:playlist:2qq0JHZ3xzT6YNlVAWIr73"})
    |> render_submit()

    render_async(view)

    assert has_element?(view, "#spotify-incomplete", "só mostra as 100 primeiras")
    assert has_element?(view, "#spotify-incomplete", "2 faixas vieram sem título")
  end

  @tag :tmp_dir
  test "Spotify filters retain the original track, library link and review context", %{
    conn: conn,
    tmp_dir: root
  } do
    track = insert(:track, status: :present, norm_title: "primeira", norm_artist: "trio")
    File.write!(Path.join(root, track.rel_path), "audio")
    url = "https://open.spotify.com/playlist/2qq0JHZ3xzT6YNlVAWIr73"

    expect(Beatgrid.Spotify.PlaylistMock, :fetch, fn _ ->
      {:ok,
       %{
         title: "No baile",
         tracks: [
           %{artist: "Trio", title: "Primeira"},
           %{artist: "Banda", title: "Segunda"}
         ]
       }}
    end)

    stub(Beatgrid.YouTube.DownloaderMock, :list_entries, fn "ytsearch3:Banda Segunda" ->
      {:ok, [%{id: "aaaaaaaaaaa", title: "Segunda ao vivo"}]}
    end)

    {:ok, view, _} = live(conn, ~p"/importados")
    view |> form("#link-preview", %{urls: url}) |> render_submit()
    render_async(view)
    assert has_element?(view, "#spotify-tracks a[href='/track/#{track.id}?from=imports']")
    view |> element("#spotify-filters button", "Faltam") |> render_click()
    assert has_element?(view, "#spotify-filters [aria-pressed=true]", "Faltam 1")
    refute has_element?(view, "#spotify-tracks", "Primeira")
    view |> element("#spotify-version-1") |> render_click()
    render_async(view)
    assert has_element?(view, "#spotify-version-heading", "Segunda")
    refute has_element?(view, "#spotify-tracks")
    assert has_element?(view, "#confirm-downloads input[value=aaaaaaaaaaa]:not(:checked)")

    view |> element("#back-to-spotify") |> render_click()
    refute has_element?(view, "#confirm-downloads")
    assert has_element?(view, "#spotify-filters [aria-pressed=true]", "Faltam 1")
    assert has_element?(view, "#spotify-version-1")
    refute_enqueued(worker: Beatgrid.Workers.DownloadWorker)

    view |> element("#spotify-version-1") |> render_click()
    render_async(view)
    view |> form("#confirm-downloads", %{ids: ["aaaaaaaaaaa"]}) |> render_submit()
    assert_patch(view)
    assert has_element?(view, "#spotify-version-1")
    assert has_element?(view, "#link-preview textarea", url)
    assert_enqueued(worker: Beatgrid.Workers.DownloadWorker, args: %{video_id: "aaaaaaaaaaa"})
  end

  test "patching between recommendations, normal imports and browser history follows the URL", %{
    conn: conn
  } do
    first = insert(:recommendation, song: "Primeira música", youtube_query: "primeira")
    second = insert(:recommendation, song: "Segunda música")
    {:ok, view, _} = live(conn, ~p"/importados?recomendacao=#{first.id}")
    assert has_element?(view, "#recommendation-review h2", first.song)

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn "ytsearch3:primeira" ->
      {:ok, [%{id: "aaaaaaaaaaa", title: "Gravação da primeira música"}]}
    end)

    view |> element("button[phx-click=find_recommendation]") |> render_click()
    assert render_async(view) =~ "Gravação da primeira música"

    render_patch(view, ~p"/importados?recomendacao=#{second.id}")
    refute has_element?(view, "#confirm-downloads")
    assert has_element?(view, "#recommendation-review h2", second.song)
    render_patch(view, ~p"/importados")
    refute has_element?(view, "#recommendation-review")
    render_click(view, "find_recommendation")
    render_patch(view, ~p"/importados?recomendacao=#{first.id}")
    assert has_element?(view, "#recommendation-review h2", first.song)
  end

  test "a track whose file is gone arrives with its name and answers no suggestion", %{conn: conn} do
    track =
      insert(:track,
        tag_artist: "Trio Candeeiro",
        tag_title: "Xote da serra",
        integrity_status: :missing_file
      )

    untitled = insert(:track, tag_title: nil, filename: "03 baião.mp3")

    {:ok, view, _} = live(conn, ~p"/importados?faixa=#{track.id}")
    assert has_element?(view, "#recommendation-review h2", "Xote da serra")
    assert has_element?(view, "#recommendation-review p", "Trio Candeeiro")

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn
      "ytsearch3:Trio Candeeiro Xote da serra" ->
        {:ok, [%{id: "aaaaaaaaaaa", title: "Xote da serra (estúdio)"}]}
    end)

    view |> element("button[phx-click=find_recommendation]") |> render_click()
    assert render_async(view) =~ "Xote da serra (estúdio)"

    render_patch(view, ~p"/importados?faixa=#{untitled.id}")
    assert has_element?(view, "#recommendation-review h2", "03 baião.mp3")

    render_patch(view, ~p"/importados?faixa=#{Ecto.UUID.generate()}")
    refute has_element?(view, "#recommendation-review")
  end

  test "changing recommendations cancels the previous version lookup", %{conn: conn} do
    first = insert(:recommendation, youtube_query: "primeira")
    second = insert(:recommendation, youtube_query: "segunda")
    owner = self()

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn "ytsearch3:primeira" ->
      send(owner, {:lookup_started, self()})

      receive do
        :finish -> {:ok, [%{id: "aaaaaaaaaaa", title: "Resultado antigo"}]}
      end
    end)

    {:ok, view, _html} = live(conn, ~p"/importados?recomendacao=#{first.id}")
    view |> element("button[phx-click=find_recommendation]") |> render_click()
    assert_receive {:lookup_started, lookup}
    monitor = Process.monitor(lookup)
    render_patch(view, ~p"/importados?recomendacao=#{second.id}")
    assert_receive {:DOWN, ^monitor, :process, ^lookup, _}
    assert has_element?(view, "#recommendation-review h2", second.song)
    refute has_element?(view, "#confirm-downloads")
  end

  test "previewing another link leaves the recommendation and keeps its download independent", %{
    conn: conn
  } do
    recommendation = insert(:recommendation)
    url = "https://www.youtube.com/watch?v=ZvODpklNB2c"

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn ^url ->
      {:ok, [%{id: "ZvODpklNB2c", title: "Faixa avulsa"}]}
    end)

    {:ok, view, _html} = live(conn, ~p"/importados?recomendacao=#{recommendation.id}")

    view |> form("#link-preview", %{urls: url}) |> render_submit()
    assert_patch(view, ~p"/importados")
    assert render_async(view) =~ "Faixa avulsa"
    refute has_element?(view, "#recommendation-review")
    view |> form("#confirm-downloads") |> render_submit()
    assert [job] = all_enqueued(worker: DownloadWorker)
    assert is_nil(job.args["recommendation_id"])
  end

  test "clearing an empty import search restores tracks and keeps the chosen order", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/importados")
    assert has_element?(view, "[role=status]", "Nenhuma faixa importada do YouTube.")

    track = insert(:track, source_playlist: "youtube", genre_folder: "mpb")
    send(view.pid, {:youtube_tick})
    view |> element("button[phx-value-by=views]") |> render_click()
    view |> element("button[phx-value-key=unfiled]") |> render_click()

    assert has_element?(view, "[role=status]", "Nenhuma faixa com esses filtros.")
    refute has_element?(view, "a[href^='/track/#{track.id}']")
    view |> element("button", "Limpar filtros") |> render_click()

    assert has_element?(view, "a[href^='/track/#{track.id}']")
    assert has_element?(view, "button[phx-value-by=views][aria-pressed=true]")
    assert has_element?(view, "button[phx-value-key=unfiled][aria-pressed=false]")
  end

  test "hostile sort/filter payloads are ignored, never crash the view", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/importados")

    render_click(view, "sort", %{"by" => "not_an_existing_atom_xyz"})
    render_click(view, "toggle_filter", %{"key" => "delete"})

    assert has_element?(view, "h1", "Importações")
  end

  defp download_form_data(view, ids) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#confirm-downloads input[type=hidden][name]")
    |> Enum.into(%{"ids" => ids}, fn input ->
      [name] = LazyHTML.attribute(input, "name")
      [value] = LazyHTML.attribute(input, "value")
      {name, value}
    end)
  end

  @tag :tmp_dir
  test "Spotify reuses reordered artists and reversed video credits before searching only for the missing song",
       %{conn: conn, tmp_dir: root} do
    [saved, video, reversed] =
      for {file, artist, title, source} <- [
            {"local.mp3", "Banda Sul/João Vale/Lia", "Luar Novo", nil},
            {"video.mp3", "Canal",
             "DIA AZUL - João Vale, @liaoficial e @Banda.Sul.Oficial (Disco)", "youtube"},
            {"swap.mp3", "MANHÃ / NOITE", "João Vale, @liaoficial e @Banda.Sul.Oficial (Disco)",
             "youtube"}
          ] do
        File.write!(Path.join(root, file), "audio")

        insert(:track,
          rel_path: file,
          tag_title: title,
          tag_artist: artist,
          norm_artist: Normalize.normalize(artist),
          norm_title: Normalize.normalize(title),
          source_playlist: source
        )
      end

    credits = "João Vale, Lia, Banda Sul"

    expect(Beatgrid.Spotify.PlaylistMock, :fetch, fn _ ->
      {:ok,
       %{
         title: "Ensaio",
         tracks: [
           %{artist: credits, title: "Luar Novo"},
           %{artist: credits, title: "Dia Azul"},
           %{artist: credits, title: "Manhã / Noite"},
           %{artist: "Trio", title: "Nova"}
         ]
       }}
    end)

    expect(Beatgrid.YouTube.DownloaderMock, :list_entries, fn "ytsearch3:Trio Nova" ->
      {:ok, [%{id: "bbbbbbbbbbb", title: "Trio - Nova"}]}
    end)

    {:ok, view, _} = live(conn, ~p"/importados")

    view
    |> form("#link-preview", %{urls: "spotify:playlist:2qq0JHZ3xzT6YNlVAWIr73"})
    |> render_submit()

    render_async(view)
    assert has_element?(view, "#spotify-filters", "Na biblioteca 3")
    assert has_element?(view, "#spotify-filters", "Faltam 1")

    for t <- [saved, video, reversed],
        do: assert(has_element?(view, "#spotify-tracks a[href='/track/#{t.id}?from=imports']"))

    view |> element("#prepare-playlist-set") |> render_click()
    render_async(view)
    assert has_element?(view, "#playlist-set-versions", "3 locais")

    view
    |> form("#playlist-set-versions", %{versions: %{"3" => "bbbbbbbbbbb"}})
    |> render_submit()

    [set] = Sets.list()
    assert Enum.map(Sets.entries(set), & &1.track.id) == [saved.id, video.id, reversed.id]
    assert [%{args: %{"video_id" => "bbbbbbbbbbb"}}] = all_enqueued(worker: DownloadWorker)
  end

  @tag :tmp_dir
  test "partial credits require a local choice or an explicit link", %{conn: conn, tmp_dir: root} do
    File.write!(Path.join(root, "dueto.mp3"), "audio")

    file =
      insert(:track,
        rel_path: "dueto.mp3",
        tag_artist: "Banda Sul/Lia",
        tag_title: "Dia Azul",
        norm_artist: "banda sul lia",
        norm_title: "dia azul"
      )

    expect(Beatgrid.Spotify.PlaylistMock, :fetch, fn _ ->
      {:ok, %{title: "Festa", tracks: [%{artist: "Banda Sul", title: "Dia Azul"}]}}
    end)

    {:ok, view, _} = live(conn, ~p"/importados")

    view
    |> form("#link-preview", %{urls: "spotify:playlist:2qq0JHZ3xzT6YNlVAWIr73"})
    |> render_submit()

    render_async(view)
    assert has_element?(view, "#spotify-filters", "Conferir 1")
    assert has_element?(view, "#spotify-filters", "Faltam 0")

    for filter <- ["missing", "library"] do
      view |> element("#spotify-filters [phx-value-filter=#{filter}]") |> render_click()

      refute has_element?(
               view,
               "#spotify-catalog",
               "Todas as faixas desta prévia estão na biblioteca"
             )

      refute has_element?(view, "#spotify-catalog", "Nenhuma faixa desta prévia foi encontrada")
      assert has_element?(view, "#spotify-catalog [role=status]", "1 faixa por conferir")
    end

    view |> element("#spotify-filters [phx-value-filter=review]") |> render_click()
    assert has_element?(view, "#spotify-tracks", "Dia Azul")
    view |> element("#prepare-playlist-set") |> render_click()
    render_async(view)
    assert has_element?(view, "#set-version-0 option[value='']", "Escolha")
    assert has_element?(view, "#set-alternative-0")
    view |> form("#playlist-set-versions") |> render_submit()
    assert Sets.list() == []
    view |> form("#playlist-set-versions", %{versions: %{"0" => file.id}}) |> render_submit()
    assert [set] = Sets.list()
    assert Enum.map(Sets.entries(set), & &1.track.id) == [file.id]
    assert [] = all_enqueued(worker: DownloadWorker)
  end
end
