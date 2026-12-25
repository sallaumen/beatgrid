defmodule BeatgridWeb.ImportsLiveLocalTest do
  # async: false — the preview runs an async task that reads the filesystem and the
  # shared sandbox, and these tests override the global :library_root app env.
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Phoenix.LiveViewTest
  import Beatgrid.Factory
  import Mox

  alias Beatgrid.Audio.Metadata
  alias Beatgrid.Library
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Playback
  alias Beatgrid.Sets
  alias Beatgrid.Workers.ImportWorker

  # A local preview reads and hashes the source files and checks the catalog.
  @preview_timeout 2_000

  setup :set_mox_global

  setup :isolate_library_root

  setup tags do
    if root = tags[:tmp_dir] do
      File.mkdir_p!(Path.join(root, "_Inbox"))
    end

    :ok
  end

  test "the Biblioteca shortcut opens the local import page", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#import-source")

    assert {:ok, imports, html} =
             view
             |> element(~s(header a[href="/importados?origem=local"]), "Importar")
             |> render_click()
             |> follow_redirect(conn, ~p"/importados?origem=local")

    assert html =~ "Importar pasta ou arquivo"
    assert has_element?(imports, "#import-source")
    assert has_element?(imports, "#import-browser")
    refute has_element?(imports, "#link-preview")
  end

  test "the old Biblioteca import URL redirects to the local import page", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/importados?origem=local"}}} =
             live(conn, ~p"/?importar=1")
  end

  test "the source links switch modes with URL patches", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/importados")
    assert has_element?(view, "#link-preview")
    refute has_element?(view, "#import-source")

    view |> element("#import-sources a", "Pasta ou arquivo") |> render_click()
    assert_patch(view, ~p"/importados?origem=local")
    assert has_element?(view, "#import-source")
    refute has_element?(view, "#link-preview")

    view |> element("#import-sources a", "YouTube e Spotify") |> render_click()
    assert_patch(view, ~p"/importados")
    assert has_element?(view, "#link-preview")
    refute has_element?(view, "#import-source")
  end

  @tag :tmp_dir
  test "submitting a path previews proposed artist/title per file", %{conn: conn, tmp_dir: root} do
    src = Path.join(root, "src")
    File.mkdir_p!(src)
    File.write!(Path.join(src, "Djavan - Sina.mp3"), "tagged-bytes")

    stub(Beatgrid.Audio.Mock, :read_metadata, fn _path ->
      {:ok, %Metadata{title: "Sina", artist: "Djavan", duration_ms: 211_000}}
    end)

    {:ok, view, _html} = live(conn, ~p"/importados?origem=local")

    assert has_element?(view, "details#import-picker[open] #import-browser")

    view
    |> form("#import-source", %{source: src})
    |> render_submit()

    html = render_async(view, @preview_timeout)
    assert html =~ "1 nova, 0 duplicadas"

    assert has_element?(
             view,
             "details#local-source-details:not([open]) summary",
             "Alterar caminho ou opções"
           )

    assert has_element?(view, "details#local-source-details:not([open]) summary", src)
    assert has_element?(view, "details#import-picker:not([open]) summary", "Procurar no disco")
    assert has_element?(view, "#import-preview-title[tabindex='-1']")
    assert before?(html, ~s(id="import-preview-title"), ~s(id="import-picker"))
    assert html =~ "Djavan"
    assert html =~ "Sina"
    assert html =~ "Importar 1 faixa"
  end

  @tag :tmp_dir
  test "a bogus path shows the not-found error", %{conn: conn, tmp_dir: root} do
    {:ok, view, _html} = live(conn, ~p"/importados?origem=local")

    view
    |> form("#import-source", %{source: Path.join(root, "nope")})
    |> render_submit()

    html = render_async(view, @preview_timeout)
    assert html =~ "Caminho não encontrado"
  end

  @tag :tmp_dir
  test "running the import enqueues ImportWorker with the edited overrides", %{
    conn: conn,
    tmp_dir: root
  } do
    src = Path.join(root, "src")
    File.mkdir_p!(src)
    new_file = Path.join(src, "Djavan - Sina.mp3")
    File.write!(new_file, "new-bytes")

    stub(Beatgrid.Audio.Mock, :read_metadata, fn _path ->
      {:ok, %Metadata{title: "Sina", artist: "Djavan", duration_ms: 211_000}}
    end)

    {:ok, view, _html} = live(conn, ~p"/importados?origem=local")

    # Preview (with the opt-in Soundcharts box ticked) so we have rows to import.
    view
    |> form("#import-source", %{source: src, soundcharts: "on"})
    |> render_submit()

    render_async(view, @preview_timeout)

    # Edit the proposed title before committing.
    view
    |> form("#import-run", %{
      items: %{"0" => %{source_path: new_file, artist: "Djavan", title: "Sina (editado)"}}
    })
    |> render_submit()

    assert_enqueued(
      worker: ImportWorker,
      args: %{
        items: [
          %{
            source_path: new_file,
            sha256: "a81835154802d331b2e9e39908c14afbd2489b72aac0e7acc614c085bc603a86",
            artist: "Djavan",
            title: "Sina (editado)"
          }
        ],
        resolve_soundcharts: true
      }
    )

    batch_url = assert_patch(view)
    assert batch_url =~ "/importados?origem=local&lote=" or batch_url =~ "/importados?lote="
    assert render(view) =~ "Importando — na fila"
    refute has_element?(view, "#import-run")
    assert has_element?(view, "#import-source")
  end

  @tag :tmp_dir
  test "the preview flags a near-duplicate row with a 'parecida já existe' tag", %{
    conn: conn,
    tmp_dir: root
  } do
    src = Path.join(root, "src")
    File.mkdir_p!(src)
    File.write!(Path.join(src, "Djavan - Sina.mp3"), "other-bytes")

    stub(Beatgrid.Audio.Mock, :read_metadata, fn _path ->
      {:ok, %Metadata{title: "Sina", artist: "Djavan", duration_ms: 211_000}}
    end)

    # A present track with the SAME normalized artist+title but a DIFFERENT hash:
    # a fuzzy near-dup the import should warn about (still importable).
    insert(:track,
      status: :present,
      content_sha256: "a-different-hash",
      tag_artist: "Djavan",
      tag_title: "Sina",
      norm_artist: "djavan",
      norm_title: "sina",
      rel_path: "MPB/sina.mp3",
      filename: "sina.mp3"
    )

    {:ok, view, _html} = live(conn, ~p"/importados?origem=local")

    view
    |> form("#import-source", %{source: src})
    |> render_submit()

    html = render_async(view, @preview_timeout)
    assert html =~ "parecida já existe"
    # it is NOT the hard exact-skip tag — the row stays importable
    refute html =~ "duplicada — será pulada"
  end

  @tag :tmp_dir
  test "the local preview links an exact duplicate, not a different recording with the same title",
       %{
         conn: conn,
         tmp_dir: root
       } do
    file = Path.join(root, "Djavan - Sina.mp3")
    File.write!(file, "same-bytes")
    hash = :crypto.hash(:sha256, "same-bytes") |> Base.encode16(case: :lower)

    exact = insert(:track, content_sha256: hash, tag_title: "Renomeada")
    File.mkdir_p!(Path.join(root, "_Inbox"))
    File.write!(Path.join(root, exact.rel_path), "same-bytes")
    other = insert(:track, content_sha256: "other-hash", tag_artist: "Djavan", tag_title: "Sina")

    stub(Beatgrid.Audio.Mock, :read_metadata, fn _path ->
      {:ok, %Metadata{title: "Sina", artist: "Djavan", duration_ms: 211_000}}
    end)

    {:ok, view, _html} = live(conn, ~p"/importados?origem=local")
    view |> form("#import-source", %{source: file}) |> render_submit()
    render_async(view, @preview_timeout)

    assert has_element?(
             view,
             "#import-run a[href='/track/#{exact.id}?from=imports&origem=local']",
             "Abrir faixa"
           )

    refute has_element?(view, "#import-run a[href^='/track/#{other.id}']")
    refute_enqueued(worker: ImportWorker)

    insert(:track, content_sha256: hash, tag_title: "Outra cópia")
    view |> form("#import-source", %{source: file}) |> render_submit()
    render_async(view, @preview_timeout)
    assert has_element?(view, "#import-run", "Mais de uma faixa com este conteúdo")
    refute has_element?(view, "#import-run a[href^='/track/#{exact.id}']")
  end

  @tag :tmp_dir
  test "local completion links reviewed hashes and reports a concurrent duplicate honestly", %{
    conn: conn,
    tmp_dir: root
  } do
    src = Path.join(root, "src")
    File.mkdir_p!(src)
    File.write!(Path.join(src, "new.mp3"), "new-recording")
    File.write!(Path.join(src, "other.mp3"), "other-recording")
    hash = :crypto.hash(:sha256, "other-recording") |> Base.encode16(case: :lower)

    stub(Beatgrid.Audio.Mock, :read_metadata, fn _path ->
      {:ok, %Metadata{title: "Sina", artist: "Djavan", duration_ms: 211_000}}
    end)

    {:ok, view, _html} = live(conn, ~p"/importados?origem=local")
    view |> form("#import-source", %{source: src}) |> render_submit()
    render_async(view, @preview_timeout)
    view |> form("#import-run") |> render_submit()
    assert [job] = all_enqueued(worker: ImportWorker)

    existing = insert(:track, content_sha256: hash, tag_title: "Outra versão renomeada")
    File.mkdir_p!(Path.join(root, "_Inbox"))
    File.write!(Path.join(root, existing.rel_path), "other-recording")
    wrong = insert(:track, content_sha256: "different", tag_artist: "Djavan", tag_title: "Sina")

    assert %{imported: 1, skipped: 1} =
             Library.import_files(job.args["items"], job.args["batch_id"])

    [new] =
      Tracks.list_by(status: :present)
      |> Enum.filter(&(&1.source_playlist == "import"))

    assert has_element?(view, "#local-import-activity", "1 faixa importada, 1 duplicada")
    assert before?(render(view), ~s(id="local-import-receipt"), ~s(id="import-source"))

    assert has_element?(
             view,
             "#local-import-receipt a[href='/track/#{new.id}?from=imports&lote=#{job.args["batch_id"]}&origem=local']",
             "Abrir faixa"
           )

    assert has_element?(
             view,
             "#local-import-receipt a[href='/track/#{existing.id}?from=imports&lote=#{job.args["batch_id"]}&origem=local']",
             "Abrir faixa"
           )

    refute has_element?(view, "#local-import-receipt a[href^='/track/#{wrong.id}']")
  end

  @tag :tmp_dir
  test "local batch deep links survive reload and isolate a second batch with partial failure", %{
    conn: conn,
    tmp_dir: root
  } do
    first_source = Path.join(root, "first")
    File.mkdir_p!(first_source)
    File.write!(Path.join(first_source, "good.mp3"), "good bytes")
    missing = Path.join(first_source, "missing.mp3")
    File.write!(missing, "will disappear")
    second_source = Path.join(root, "next.mp3")
    File.write!(second_source, "next bytes")

    stub(Beatgrid.Audio.Mock, :read_metadata, fn _path ->
      {:ok, %Metadata{title: "Sina", artist: "Djavan", duration_ms: 211_000}}
    end)

    {:ok, original, _} = live(conn, ~p"/importados?origem=local")
    {first_job, first_path} = confirm_local_batch(original, first_source)
    {:ok, reopened, _} = live(conn, first_path)
    assert has_element?(reopened, "#local-import-batch-status", "Na fila")
    refute has_element?(reopened, "#local-import-receipt a")

    {second_job, second_path} = confirm_local_batch(original, second_source)
    refute second_path == first_path
    assert has_element?(original, "#local-import-batch-status", "Na fila")

    first_job |> Ecto.Changeset.change(state: "executing") |> Beatgrid.Repo.update!()
    send(reopened.pid, :refresh_downloads)
    assert has_element?(reopened, "#local-import-batch-status", "Em andamento")

    File.rm!(missing)

    assert %{imported: 1, failed: 1} =
             Library.import_files(first_job.args["items"], first_job.args["batch_id"])

    first_job |> Ecto.Changeset.change(state: "discarded") |> Beatgrid.Repo.update!()
    send(reopened.pid, :refresh_downloads)

    [first_track] =
      Enum.filter(Tracks.list_by(status: :present), &(&1.source_playlist == "import"))

    assert has_element?(reopened, "#local-import-batch-status", "1 faixa importada")

    assert has_element?(
             reopened,
             "#local-import-receipt a[href='/track/#{first_track.id}?from=imports&lote=#{first_job.args["batch_id"]}&origem=local']"
           )

    assert has_element?(reopened, "#local-import-receipt", "missing.mp3")
    assert has_element?(reopened, "#local-import-receipt", "Faixa não localizada")
    refute has_element?(original, "#local-import-receipt a[href^='/track/#{first_track.id}']")
    assert has_element?(original, "#local-import-batch-status", "Na fila")

    {:ok, first_reloaded, _} = live(conn, first_path)
    assert has_element?(first_reloaded, "#local-import-batch-status", "Lote com falha")
    refute has_element?(first_reloaded, "#local-import-batch-status", "1 faixa importada")

    assert has_element?(
             first_reloaded,
             "#local-import-receipt a[href='/track/#{first_track.id}?from=imports&lote=#{first_job.args["batch_id"]}&origem=local']"
           )

    assert %{imported: 1, failed: 0} =
             Library.import_files(second_job.args["items"], second_job.args["batch_id"])

    second_job |> Ecto.Changeset.change(state: "completed") |> Beatgrid.Repo.update!()
    {:ok, second_reloaded, _} = live(conn, second_path)
    [second_track] = Enum.filter(Tracks.list_by(status: :present), &(&1.id != first_track.id))
    assert has_element?(second_reloaded, "#local-import-batch-status", "Lote concluído")

    assert has_element?(
             second_reloaded,
             "#local-import-receipt a[href='/track/#{second_track.id}?from=imports&lote=#{second_job.args["batch_id"]}&origem=local']"
           )

    refute has_element?(
             second_reloaded,
             "#local-import-receipt a[href^='/track/#{first_track.id}']"
           )

    view_path = ~p"/importados?origem=local"
    original |> element("#import-sources a", "YouTube e Spotify") |> render_click()
    assert_patch(original, ~p"/importados")
    original |> element("#import-sources a", "Pasta ou arquivo") |> render_click()
    assert_patch(original, second_path)
    original |> element("#local-import-recent-link") |> render_click()
    assert_patch(original, view_path)
  end

  @tag :tmp_dir
  test "a reopened pending batch finds its exact track by polling after a missed progress event",
       %{
         conn: conn,
         tmp_dir: root
       } do
    source = Path.join(root, "encore.mp3")
    File.write!(source, "encore recording")

    stub(Beatgrid.Audio.Mock, :read_metadata, fn _ ->
      {:ok, %Metadata{title: "Encore", duration_ms: 12_000}}
    end)

    {:ok, form_view, _} = live(conn, ~p"/importados?origem=local")
    {job, path} = confirm_local_batch(form_view, source)
    {:ok, watcher, _} = live(conn, path)
    assert has_element?(watcher, "#local-import-batch-status", "Na fila")
    [item] = job.args["items"]
    track = insert(:track, status: :present, content_sha256: item["sha256"])
    job |> Ecto.Changeset.change(state: "completed") |> Beatgrid.Repo.update!()

    send(watcher.pid, :refresh_downloads)
    assert has_element?(watcher, "#local-import-batch-status", "Lote concluído")
    detail_path = "/track/#{track.id}?from=imports&lote=#{job.args["batch_id"]}&origem=local"
    return_path = "/importados?lote=#{job.args["batch_id"]}&origem=local"

    {:ok, detail, _} =
      watcher
      |> element("#local-import-receipt a[href='#{detail_path}']")
      |> render_click()
      |> follow_redirect(conn, detail_path)

    {:ok, returned, _} =
      detail |> element("#track-return") |> render_click() |> follow_redirect(conn, return_path)

    assert has_element?(returned, "#local-import-batch-status", "Lote concluído")
    assert has_element?(returned, "#local-import-receipt a[href='#{detail_path}']")
  end

  test "a pruned local batch has an exit without invented results", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/importados?origem=local&lote=#{Ecto.UUID.generate()}")
    assert has_element?(view, "#local-import-batch-status", "Lote não encontrado")
    refute has_element?(view, "#local-import-receipt")
    view |> element("#local-import-recent-link") |> render_click()
    assert_patch(view, ~p"/importados?origem=local")
    refute has_element?(view, "#local-import-batch-status")
  end

  @tag :tmp_dir
  test "a confirmed pair opens an ordered set only on request and while idle", %{
    conn: conn,
    tmp_dir: root
  } do
    {view, job} = completed_pair(conn, root)
    assert has_element?(view, "#local-first-pair", "Criar set e abrir na cabine")
    assert Sets.list() == []

    [first, second] = job.args["items"]
    hashes = [first["sha256"], second["sha256"]]
    matches = Tracks.present_track_ids_by_hashes(hashes)
    [id] = matches[first["sha256"]]

    assert :ok = Playback.activate_quiet_mode()

    try do
      assert is_nil(Playback.now_playing().track_id)
      view |> element("#local-first-pair") |> render_click()
      assert has_element?(view, "#local-pair [role=alert]", "Áudio em uso")
      assert Sets.list() == []
    after
      Playback.deactivate_quiet_mode()
    end

    Playback.set_now_playing(%{track_id: id})

    try do
      view |> element("#local-first-pair") |> render_click()
      assert has_element?(view, "#local-pair [role=alert]", "feche o player")
      assert Sets.list() == []
      assert Playback.now_playing().track_id == id
    after
      Playback.clear_now_playing()
    end

    view |> element("#local-first-pair") |> render_click()
    assert [set] = Sets.list()
    assert_redirect(view, ~p"/discotecagem?set=#{set.id}")
    assert Enum.map(Sets.tracks(set), & &1.content_sha256) == hashes
    assert [_, %{transition: %{"enabled" => true}}] = Sets.entries(set)
    assert is_nil(Playback.now_playing().track_id)
  end

  @tag :tmp_dir
  test "an ambiguous copy arriving after the receipt cannot silently replace a deck", %{
    conn: conn,
    tmp_dir: root
  } do
    {view, job} = completed_pair(conn, root)
    assert has_element?(view, "#local-first-pair")
    [first | _] = job.args["items"]
    insert(:track, content_sha256: first["sha256"])
    view |> element("#local-first-pair") |> render_click()
    assert has_element?(view, "#local-pair [role=alert]", "Confira")
    assert Sets.list() == []
  end

  @tag :tmp_dir
  test "a copied file missing on disk prevents a silent handoff to an empty deck", %{
    conn: conn,
    tmp_dir: root
  } do
    {view, job} = completed_pair(conn, root)
    assert has_element?(view, "#local-first-pair")
    last = List.last(job.args["items"])
    hash = last["sha256"]
    %{^hash => [id]} = Tracks.present_track_ids_by_hashes([hash])
    track = Tracks.get(id)
    File.rename!(Path.join(root, track.rel_path), Path.join(root, "displaced.mp3"))
    view |> element("#local-first-pair") |> render_click()
    assert has_element?(view, "#local-pair [role=alert]", "Confira")
    assert Sets.list() == []
  end

  defp completed_pair(conn, root) do
    src = Path.join(root, "pair")
    File.mkdir_p!(src)
    File.write!(Path.join(src, "primeira.mp3"), "first take")
    File.write!(Path.join(src, "segunda.mp3"), "second take")

    stub(Beatgrid.Audio.Mock, :read_metadata, fn _ ->
      {:ok, %Metadata{artist: "Trio", title: "Mesmo nome", duration_ms: 180_000}}
    end)

    {:ok, view, _} = live(conn, ~p"/importados?origem=local")
    {job, _path} = confirm_local_batch(view, src)
    assert %{imported: 2} = Library.import_files(job.args["items"], job.args["batch_id"])
    {view, job}
  end

  defp confirm_local_batch(view, source) do
    view |> form("#import-source", %{source: source}) |> render_submit()
    render_async(view, @preview_timeout)
    view |> form("#import-run") |> render_submit()
    path = assert_patch(view)
    batch = URI.parse(path).query |> URI.decode_query() |> Map.fetch!("lote")
    job = Enum.find(all_enqueued(worker: ImportWorker), &(&1.args["batch_id"] == batch))
    {job, path}
  end

  test "a running import-progress event shows a live progress bar", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/importados?origem=local")

    Library.broadcast_import(%{batch_id: "b1", status: :running, done: 1, total: 3, imported: 1})

    assert render(view) =~ "Importando 1/3"
  end

  test "a done import-progress event shows the result and clears the bar", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/importados?origem=local")

    Library.broadcast_import(%{batch_id: "b1", status: :running, done: 0, total: 1, imported: 0})

    assert render(view) =~ "Importando"

    Library.broadcast_import(%{
      batch_id: "b1",
      status: :done,
      done: 1,
      total: 1,
      imported: 1,
      skipped: 0
    })

    html = render(view)
    assert html =~ "1 faixa importada."
    refute html =~ "Importando"
  end

  test "Biblioteca refreshes after the import finishes", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    insert(:track, status: :present, tag_title: "Nova faixa")

    Library.broadcast_import(%{
      batch_id: "b1",
      status: :done,
      done: 1,
      total: 1,
      imported: 1,
      skipped: 0
    })

    assert has_element?(view, "a", "Nova faixa")
    refute has_element?(view, "#local-import-activity")
  end

  defp before?(html, first, second) do
    {start, _} = :binary.match(html, first)
    {after_start, _} = :binary.match(html, second)
    start < after_start
  end

  describe "folder browser" do
    @tag :tmp_dir
    test "lists the start directory and lets you open a subfolder", %{conn: conn, tmp_dir: root} do
      shows = Path.join(root, "shows")
      File.mkdir_p!(shows)
      File.write!(Path.join(shows, "Josy - Todo Mundo Bole.mpeg"), "x")
      File.write!(Path.join(root, "capa.jpg"), "x")

      {:ok, view, _html} = live(conn, ~p"/importados?origem=local")
      assert has_element?(view, "#import-browser")

      # Navigate to the tmp root: the subdir shows, the jpg does not.
      html = render_click(with_target(view, "#local-import"), "browse_to", %{"dir" => root})
      assert html =~ "shows"
      refute html =~ "capa.jpg"

      # Descend into the subdir: the candidate file is listed.
      html = render_click(with_target(view, "#local-import"), "browse_to", %{"dir" => shows})
      assert html =~ "Josy - Todo Mundo Bole.mpeg"
    end

    @tag :tmp_dir
    test "picking a file previews it with the current import options", %{
      conn: conn,
      tmp_dir: root
    } do
      file = Path.join(root, "Savinho - Sorrindo e Cantando.mp4")
      File.write!(file, "aac-bytes")

      stub(Beatgrid.Audio.Mock, :read_metadata, fn _path ->
        {:ok, %Metadata{format_name: "mov,mp4,m4a,3gp,3g2,mj2", duration_ms: 177_393}}
      end)

      stub(Beatgrid.AI.Mock, :complete, fn _prompt, _schema, _opts ->
        {:ok, %{"titles" => [%{"artist" => "Savinho", "title" => "Sorrindo e Cantando"}]}}
      end)

      {:ok, view, _html} = live(conn, ~p"/importados?origem=local")
      render_click(with_target(view, "#local-import"), "browse_to", %{"dir" => root})

      view |> form("#import-source", %{ai: "on", soundcharts: "on"}) |> render_change()
      render_click(with_target(view, "#local-import"), "browse_pick", %{"file" => file})
      html = render_async(view, @preview_timeout)
      assert html =~ "1 nova, 0 duplicadas"
      assert html =~ "Savinho"
      assert html =~ "+ Soundcharts"
    end

    @tag :tmp_dir
    test "the folder action previews the current directory", %{conn: conn, tmp_dir: root} do
      File.write!(Path.join(root, "a.mp3"), "a")
      File.write!(Path.join(root, "b.mp3"), "b")

      stub(Beatgrid.Audio.Mock, :read_metadata, fn _path ->
        {:ok, %Metadata{title: "T", artist: "A", duration_ms: 100_000}}
      end)

      {:ok, view, _html} = live(conn, ~p"/importados?origem=local")
      render_click(with_target(view, "#local-import"), "browse_to", %{"dir" => root})

      render_click(with_target(view, "#local-import"), "browse_import_here", %{})
      html = render_async(view, @preview_timeout)
      assert html =~ "2 novas, 0 duplicadas"
    end

    @tag :tmp_dir
    test "an empty folder says so instead of showing a bare panel", %{conn: conn, tmp_dir: root} do
      vazio = Path.join(root, "vazio")
      File.mkdir_p!(vazio)

      {:ok, view, _html} = live(conn, ~p"/importados?origem=local")

      html = render_click(with_target(view, "#local-import"), "browse_to", %{"dir" => vazio})
      assert html =~ "Nada importável aqui"
    end
  end
end
