defmodule BeatgridWeb.GenresLiveTest do
  # async: false — "Preencher com IA" runs a start_async task that talks to the
  # (globally stubbed) AI mock and the shared sandbox.
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Phoenix.LiveViewTest
  import Beatgrid.Factory
  import Mox

  alias Beatgrid.Library.{GenreFolders, Tracks}
  alias Beatgrid.Organization
  alias Beatgrid.Workers.{ClassifyWorker, MoveBatchWorker, UndoBatchWorker}

  setup :set_mox_global
  setup :isolate_library_root

  test "links directly to the classification queue", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/generos")
    assert has_element?(view, "a[href='/revisao?aba=classifications']", "Revisar classificações")

    {:ok, review, _html} = live(conn, ~p"/revisao?aba=classifications")
    assert has_element?(review, "a[href='/revisao?aba=classifications'][aria-current=page]")
  end

  test "lists folders and saves an edited description", %{conn: conn} do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB", description: "old")

    {:ok, view, html} = live(conn, ~p"/generos")
    assert html =~ "Gêneros"
    assert html =~ "MPB"
    assert has_element?(view, "#genre-mpb p", "old")
    refute has_element?(view, "#folder-mpb textarea")

    view
    |> element("#genre-mpb button[phx-click=edit_description]", "Editar critério")
    |> render_click()

    assert has_element?(view, "#folder-mpb textarea", "old")

    view
    |> form("#folder-mpb", %{description: "Songwriter MPB; voz+violão."})
    |> render_submit()

    assert GenreFolders.get_by_key("mpb").description == "Songwriter MPB; voz+violão."
    refute has_element?(view, "#folder-mpb textarea")
    assert has_element?(view, "#genre-mpb p", "Songwriter MPB; voz+violão.")
  end

  test "renders multiline criteria without template indentation", %{conn: conn} do
    description = "Primeira linha\n  Segunda linha"

    insert(:genre_folder,
      key: "mpb",
      display_name: "MPB",
      dir_name: "MPB",
      description: description
    )

    {:ok, _view, html} = live(conn, ~p"/generos")

    assert html =~ ">#{description}</p>"
    assert GenreFolders.get_by_key("mpb").description == description
  end

  test "creating via the form adds a folder", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/generos")

    refute has_element?(view, "#new-genre")
    view |> element("#open-new-genre") |> render_click()

    html =
      view
      |> form("#new-genre", %{display_name: "Forró Pé de Serra", color: "#abc123"})
      |> render_submit()

    assert html =~ "Forró Pé de Serra"
    refute has_element?(view, "#new-genre")

    folder = GenreFolders.get_by_key("forro_pe_de_serra")
    assert folder
    assert folder.display_name == "Forró Pé de Serra"
    assert folder.dir_name == "Forró Pé de Serra"
    assert folder.color == "#abc123"
  end

  test "deleting an empty folder removes it", %{conn: conn} do
    insert(:genre_folder, key: "samba", display_name: "Samba", dir_name: "Samba")

    {:ok, view, html} = live(conn, ~p"/generos")
    assert html =~ "Samba"

    html =
      view
      |> element(~s(button[phx-click="delete_genre"][phx-value-key="samba"]))
      |> render_click()

    refute html =~ "Samba"
    assert GenreFolders.get_by_key("samba") == nil
  end

  test "deleting an in-use folder shows the in-use toast and keeps it", %{conn: conn} do
    insert(:genre_folder, key: "samba", display_name: "Samba", dir_name: "Samba")
    insert(:track, genre_folder: "samba", status: :present)

    {:ok, view, _html} = live(conn, ~p"/generos")
    assert has_element?(view, "#genre-row-samba a[href='/?genre_folder=samba']", "1")
    assert has_element?(view, "#genre-samba a[href='/?genre_folder=samba']", "1 faixa")

    # the delete control is disabled while in use; drive the event directly
    html = render_click(view, "delete_genre", %{"key" => "samba"})

    assert html =~ "em uso"
    assert GenreFolders.get_by_key("samba")
  end

  @tag :tmp_dir
  test "returning to the genre workspace refreshes moved tracks while preserving an open draft",
       %{
         conn: conn,
         tmp_dir: root
       } do
    insert(:genre_folder, key: "baiao", display_name: "Baião", dir_name: "Baiao")
    insert(:genre_folder, key: "xote", display_name: "Xote", dir_name: "Xote")

    track =
      insert(:track, genre_folder: "baiao", filename: "ensaio.mp3", rel_path: "Baiao/ensaio.mp3")

    File.mkdir_p!(Path.join(root, "Baiao"))
    File.write!(Path.join(root, track.rel_path), "fixture")
    stub(Beatgrid.Tagging.Mock, :write_genre, fn _path, _genre -> :ok end)
    {:ok, genres, _html} = live(conn, ~p"/generos")
    assert has_element?(genres, "#genre-row-baiao a[href='/?genre_folder=baiao']", "1")
    genres |> element("#genre-baiao button[phx-click=edit_description]") |> render_click()
    genres |> form("#folder-baiao", %{description: "Meu critério em edição"}) |> render_change()

    {:ok, library, _html} = live(build_conn(), ~p"/")
    library |> element("#library-folder-trigger-#{track.id}") |> render_click()
    library |> element("#library-track-#{track.id} button[phx-value-to=xote]") |> render_click()
    assert File.exists?(Path.join(root, "Xote/ensaio.mp3"))
    genres |> element("#genres-workspace") |> render_hook("refresh_folders")
    refute has_element?(genres, "#genre-row-baiao a[href='/?genre_folder=baiao']")
    assert has_element?(genres, "#genre-row-xote a[href='/?genre_folder=xote']", "1")
    assert has_element?(genres, "#folder-baiao textarea", "Meu critério em edição")
    assert is_nil(GenreFolders.get_by_key("baiao").description)
  end

  test "a genre referenced only by an unavailable track is still protected", %{conn: conn} do
    insert(:genre_folder, key: "samba", display_name: "Samba", dir_name: "Samba")
    insert(:track, genre_folder: "samba", status: :missing)
    {:ok, view, _html} = live(conn, ~p"/generos")

    assert has_element?(view, "#genre-samba", "Em uso")
    refute has_element?(view, "#genre-samba a[href='/?genre_folder=samba']")
    refute has_element?(view, "#genre-samba button", "Excluir")
  end

  test "AI suggests a separate rubric without overwriting the typed draft", %{conn: conn} do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB", description: "")

    stub(Beatgrid.AI.Mock, :complete, fn _prompt, _schema, _opts ->
      {:ok,
       %{
         "description" => "Songwriter-driven Brazilian popular music.",
         "rationale" => "voz e violão no centro"
       }}
    end)

    {:ok, view, _html} = live(conn, ~p"/generos")

    view |> element("#genre-mpb button[phx-click=edit_description]") |> render_click()

    view |> form("#folder-mpb", %{description: "Minha proposta"}) |> render_change()

    view
    |> element(~s(button[phx-click="suggest_description"][phx-value-key="mpb"]))
    |> render_click()

    html = render_async(view)

    assert html =~ "Songwriter-driven Brazilian popular music."
    assert has_element?(view, "#folder-mpb textarea", "Minha proposta")
    assert has_element?(view, "#suggestion-mpb", "Songwriter-driven Brazilian popular music.")
    assert GenreFolders.get_by_key("mpb").description == ""

    view |> element("#apply-suggestion-mpb") |> render_click()

    assert has_element?(
             view,
             "#folder-mpb textarea",
             "Songwriter-driven Brazilian popular music."
           )

    view |> element("#folder-mpb button[phx-click=cancel_edit]", "Cancelar") |> render_click()
    refute has_element?(view, "#folder-mpb textarea")
    refute render(view) =~ "Songwriter-driven Brazilian popular music."
    view |> element("#genre-mpb button[phx-click=edit_description]") |> render_click()
    refute has_element?(view, "#folder-mpb textarea", "Minha proposta")
  end

  test "a name that cannot be a folder is refused with the reason", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/generos")

    view |> element("#open-new-genre") |> render_click()

    view
    |> form("#new-genre", %{display_name: "_Quarantine", color: "#abcdef"})
    |> render_submit()

    assert has_element?(view, "#new-genre [role=alert]", "sem barras e sem começar com ponto")
  end

  test "duplicate create retains values and cancel clears the draft", %{conn: conn} do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
    {:ok, view, _html} = live(conn, ~p"/generos")

    view |> element("#open-new-genre") |> render_click()
    view |> form("#new-genre", %{display_name: "MPB", color: "#abcdef"}) |> render_submit()

    assert has_element?(view, "#new-genre [role=alert]", "Já existe um gênero com esse nome.")

    assert has_element?(
             view,
             "#new-genre-name[aria-invalid=true][aria-describedby=new-genre-error]"
           )

    assert has_element?(view, "#new-genre-name[value='MPB']")
    assert has_element?(view, "#new-genre input[name=color][value='#abcdef']")

    view |> element("#new-genre button[phx-click=cancel_create]") |> render_click()
    refute has_element?(view, "#new-genre")
    view |> element("#open-new-genre") |> render_click()
    assert has_element?(view, "#new-genre-name[value='']")
    assert has_element?(view, "#new-genre input[name=color][value='#9498a6']")
  end

  test "AI error keeps the unsaved description and allows retry", %{conn: conn} do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB", description: "old")
    stub(Beatgrid.AI.Mock, :complete, fn _, _, _ -> {:error, :timeout} end)
    {:ok, view, _html} = live(conn, ~p"/generos")
    view |> element("#genre-mpb button[phx-click=edit_description]") |> render_click()
    view |> form("#folder-mpb", %{description: "Meu critério"}) |> render_change()
    view |> element("#folder-mpb button[phx-click=suggest_description]") |> render_click()
    render_async(view)
    assert has_element?(view, "#folder-mpb [role=alert]", "Falha ao gerar")
    assert has_element?(view, "#folder-mpb textarea", "Meu critério")
    refute has_element?(view, "#folder-mpb button[phx-click=suggest_description][disabled]")
    assert GenreFolders.get_by_key("mpb").description == "old"
  end

  test "a save failure leaves the submitted criteria in the editor", %{conn: conn} do
    folder =
      insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB", description: "old")

    {:ok, view, _html} = live(conn, ~p"/generos")
    view |> element("#genre-mpb button[phx-click=edit_description]") |> render_click()
    assert {:ok, _} = GenreFolders.delete(folder)
    view |> form("#folder-mpb", %{description: "Meu critério não salvo"}) |> render_submit()
    assert has_element?(view, "#folder-mpb [role=alert]", "Falha ao salvar")
    assert has_element?(view, "#description-mpb[aria-describedby=description-error-mpb]")
    assert has_element?(view, "#description-error-mpb[role=alert]")
    assert has_element?(view, "#folder-mpb textarea", "Meu critério não salvo")
  end

  test "a late response cannot alter a new edit after cancellation", %{conn: conn} do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB", description: "old")
    test = self()

    stub(Beatgrid.AI.Mock, :complete, fn _, _, _ ->
      send(test, {:started, self()})

      receive do
        :finish -> {:ok, %{"description" => "Obsolete suggestion", "rationale" => "Late"}}
      end
    end)

    {:ok, view, _html} = live(conn, ~p"/generos")
    view |> element("#genre-mpb button[phx-click=edit_description]") |> render_click()
    view |> element("#folder-mpb button[phx-click=suggest_description]") |> render_click()
    assert_receive {:started, worker}
    view |> element("#folder-mpb button[phx-click=cancel_edit]") |> render_click()
    view |> element("#genre-mpb button[phx-click=edit_description]") |> render_click()
    view |> form("#folder-mpb", %{description: "Novo rascunho"}) |> render_change()
    send(worker, :finish)
    render_async(view)

    refute has_element?(view, "#suggestion-mpb")
    assert has_element?(view, "#folder-mpb textarea", "Novo rascunho")
    assert GenreFolders.get_by_key("mpb").description == "old"
  end

  describe "folder table" do
    setup do
      insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB", sort_order: 1)
      insert(:genre_folder, key: "forro", display_name: "Forró", dir_name: "Forró", sort_order: 2)
      :ok
    end

    test "shows each folder's count and problems as links to the matching tracks", %{conn: conn} do
      insert(:track, genre_folder: "mpb", tag_genre: "MPB", quality_issues: [:truncated])
      insert(:track, genre_folder: "mpb", tag_genre: nil, quality_issues: [:low_bitrate])
      leaving = insert(:track, genre_folder: "mpb", tag_genre: "MPB")
      suggest(leaving, "forro", 0.74)

      {:ok, view, _html} = live(conn, ~p"/generos")

      assert has_element?(view, "#genre-row-mpb a[href='/?genre_folder=mpb']", "3")

      assert has_element?(
               view,
               "#genre-row-mpb a[href='/?genre_folder=mpb&problema=truncated']",
               "1"
             )

      assert has_element?(
               view,
               "#genre-row-mpb a[href='/?genre_folder=mpb&quality_issue=low_bitrate']",
               "1"
             )

      assert has_element?(
               view,
               "#genre-row-mpb a[href='/revisao?aba=classifications&pasta=mpb']",
               "1"
             )

      assert has_element?(view, "#genre-row-forro a[href='/revisao?aba=classifications']", "1")
      assert has_element?(view, "#genres-workspace", "3 arquivadas · 0 sem gênero · 3 faixas")

      {:ok, library, _html} = live(conn, ~p"/?genre_folder=mpb&problema=truncated")
      assert has_element?(library, "#library-active-filters", "Pendência: Mais curta")
      assert has_element?(library, "#library-rows [data-row]")

      {:ok, review, _html} = live(conn, ~p"/revisao?aba=classifications&pasta=forro")
      assert has_element?(review, "#review-origin-filter", "Só as que saem de")
      refute render(review) =~ leaving.filename
      {:ok, review, _html} = live(conn, ~p"/revisao?aba=classifications&pasta=mpb")
      assert render(review) =~ leaving.filename
    end

    test "selecting a row opens that folder's criterion", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/generos")
      assert has_element?(view, "#genre-mpb")
      assert has_element?(view, "#genre-row-mpb-link[aria-current=true]")

      view |> element("#genre-row-forro-link") |> render_click()
      assert_patch(view, ~p"/generos?pasta=forro")
      assert has_element?(view, "#genre-forro")
      refute has_element?(view, "#genre-mpb")
    end
  end

  describe "unfiled tracks" do
    setup do
      insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
      :ok
    end

    test "the detail links back to the track in the inbox and clearing returns keyboard focus", %{
      conn: conn
    } do
      track = insert(:track, genre_folder: nil)
      {:ok, view, _} = live(conn, ~p"/generos")
      path = ~p"/track/#{track.id}?from=genres"
      assert has_element?(view, "#triage-#{track.id} a[href='#{path}']")
      assert has_element?(view, "#triage-actions")
      view |> element("#triage-#{track.id} input") |> render_click()
      assert has_element?(view, "#triage-actions #move-picked")
      view |> element("#move-picked [phx-click=clear_picks]") |> render_click()
      assert_push_event(view, "genres:cleared", %{})
      refute has_element?(view, "#move-picked")

      {:ok, detail, _} =
        view |> element("#triage-#{track.id} a") |> render_click() |> follow_redirect(conn, path)

      back = ~p"/generos?pasta=_inbox&faixa=#{track.id}"
      assert has_element?(detail, "#track-return[href='#{back}']")

      {:ok, again, _} =
        detail |> element("#track-return") |> render_click() |> follow_redirect(conn, back)

      assert has_element?(again, "#triage-#{track.id} input[data-id='#{track.id}']")
      refute has_element?(again, "#move-picked")
    end

    test "open first, with what is waiting and what the AI already suggested", %{conn: conn} do
      fresh = insert(:track, genre_folder: nil, tag_title: "Carolina", tag_artist: "Seu Jorge")
      waiting = insert(:track, genre_folder: nil, tag_title: "Faroleiro")
      suggest(waiting, "mpb", 0.55)

      {:ok, view, _html} = live(conn, ~p"/generos")

      assert has_element?(view, "#genre-row-inbox a[href='/?unclassified=true']", "2")

      assert has_element?(
               view,
               "#triage",
               "2 sem pasta · 1 com sugestão · 1 nunca classificadas"
             )

      assert has_element?(view, "#triage-#{fresh.id}", "Seu Jorge")
      assert has_element?(view, "#triage-#{waiting.id}", "0,55")
      assert has_element?(view, "#classify-inbox", "Classificar 1 com IA")
      assert has_element?(view, "#triage a[href='/revisao?aba=classifications']", "Revisar 1")
    end

    test "the AI runs only from the button and never files on its own", %{conn: conn} do
      File.mkdir_p!(Path.join(Beatgrid.Library.library_root(), "_Inbox"))
      track = insert(:track, genre_folder: nil, rel_path: "_Inbox/a.mp3", filename: "a.mp3")
      File.write!(Path.join(Beatgrid.Library.library_root(), track.rel_path), "x")

      stub(Beatgrid.AI.Mock, :complete, fn _prompt, _schema, _opts ->
        {:ok,
         %{
           "classifications" => [
             %{"index" => 1, "folder" => "mpb", "confidence" => 0.99, "rationale" => "claro"}
           ]
         }}
      end)

      {:ok, view, _html} = live(conn, ~p"/generos")
      refute_enqueued(worker: ClassifyWorker)

      view |> element("#classify-inbox") |> render_click()
      assert_enqueued(worker: ClassifyWorker, queue: :ai, args: %{folder: nil})
      assert has_element?(view, "#classify-status-inbox", "Na fila da IA.")
      assert has_element?(view, "#classify-inbox[disabled]")

      assert :ok = perform_job(ClassifyWorker, %{folder: nil})

      assert has_element?(
               view,
               "#classify-status-inbox",
               "1 classificadas · 1 sugestões na Revisão"
             )

      assert is_nil(Tracks.get(track.id).genre_folder)
      assert File.exists?(Path.join(Beatgrid.Library.library_root(), track.rel_path))
      assert has_element?(view, "#triage-#{track.id}", "0,99")
      assert has_element?(view, "#classify-inbox[disabled]", "Classificar 0 com IA")
    end

    test "a different tab cannot take over a pending move or its undo button", %{conn: conn} do
      insert(:track, genre_folder: nil)
      {:ok, view, _} = live(conn, ~p"/generos")
      view |> element("#pick-all") |> render_click()
      view |> form("#move-picked", %{folder: "mpb"}) |> render_submit()
      assert [job] = all_enqueued(worker: MoveBatchWorker)
      other = Uniq.UUID.uuid7()
      ours = Uniq.UUID.uuid7()

      Beatgrid.Library.broadcast_moved(%{
        moved: 3,
        failed: 0,
        batch_id: other,
        job_id: job.id + 1
      })

      assert has_element?(view, "#move-toast", "Movimentação solicitada")
      refute has_element?(view, "#move-toast button", "Desfazer")
      Beatgrid.Library.broadcast_moved(%{moved: 1, failed: 0, batch_id: ours, job_id: job.id})
      assert has_element?(view, "#move-toast", "1 faixa movida.")
      render_click(view, "undo_move", %{"batch" => other})
      refute_enqueued(worker: UndoBatchWorker)
      view |> element("#move-toast button", "Desfazer") |> render_click()
      assert_enqueued(worker: UndoBatchWorker, args: %{batch_id: ours})
    end

    test "picked tracks move as one batch that can be undone", %{conn: conn} do
      a = insert(:track, genre_folder: nil)
      b = insert(:track, genre_folder: nil)

      {:ok, view, _html} = live(conn, ~p"/generos")
      refute has_element?(view, "#move-picked")

      view |> element("#pick-all") |> render_click()
      assert has_element?(view, "#move-picked", "2")
      view |> form("#move-picked", %{folder: "mpb"}) |> render_submit()

      assert_enqueued(worker: MoveBatchWorker, args: %{folder: "mpb"})
      assert [%{id: job_id, args: %{"ids" => ids}}] = all_enqueued(worker: MoveBatchWorker)
      assert Enum.sort(ids) == Enum.sort([a.id, b.id])
      assert has_element?(view, "#move-toast", "Movimentação solicitada · 2 faixas")

      batch_id = Uniq.UUID.uuid7()
      Beatgrid.Library.broadcast_moved(%{moved: 2, failed: 0, batch_id: batch_id, job_id: job_id})
      assert has_element?(view, "#move-toast", "2 faixas movidas.")

      view |> element("#move-toast button", "Desfazer") |> render_click()
      assert_enqueued(worker: UndoBatchWorker, args: %{batch_id: batch_id})

      Beatgrid.Operations.broadcast_undone(%{batch_id: batch_id, undone: 1, failed: 1})
      refute has_element?(view, "#move-toast")
      assert render(view) =~ "Não consegui desfazer a movimentação inteira"
    end

    test "says how many picked tracks stayed behind", %{conn: conn} do
      insert_pair(:track, genre_folder: nil)
      {:ok, view, _html} = live(conn, ~p"/generos")
      view |> element("#pick-all") |> render_click()
      view |> form("#move-picked", %{folder: "mpb"}) |> render_submit()

      [job] = all_enqueued(worker: MoveBatchWorker)

      Beatgrid.Library.broadcast_moved(%{
        moved: 1,
        failed: 1,
        batch_id: Uniq.UUID.uuid7(),
        job_id: job.id
      })

      assert has_element?(view, "#move-toast", "1 faixa movida. 1 ficou onde estava.")
    end
  end

  describe "folder check" do
    setup do
      insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB", description: "old")
      insert(:genre_folder, key: "forro", display_name: "Forró", dir_name: "Forró")
      :ok
    end

    test "saving a criterion offers to check the folder with the new text", %{conn: conn} do
      insert(:track, genre_folder: "mpb")

      {:ok, view, _html} = live(conn, ~p"/generos")
      view |> element("#edit-description-mpb") |> render_click()
      view |> form("#folder-mpb", %{description: "novo"}) |> render_submit()

      assert has_element?(view, "[role=status]", "Critério salvo.")
      assert has_element?(view, "[role=status]", "Conferir 1 faixa com o texto novo?")

      view |> element("#check-after-save") |> render_click()
      assert_enqueued(worker: ClassifyWorker, queue: :ai, args: %{folder: "mpb"})
      refute has_element?(view, "#check-after-save")
    end

    test "lists the tracks the AI would take out and leaves them where they are", %{conn: conn} do
      stays = insert(:track, genre_folder: "mpb", tag_title: "Fica")
      leaves = insert(:track, genre_folder: "mpb", tag_title: "Paraíba")

      stub(Beatgrid.AI.Mock, :complete, fn _prompt, _schema, _opts ->
        {:ok,
         %{
           "classifications" => [
             %{"index" => 1, "folder" => "mpb", "confidence" => 0.9, "rationale" => "ok"},
             %{"index" => 2, "folder" => "forro", "confidence" => 0.95, "rationale" => "sanfona"}
           ]
         }}
      end)

      {:ok, view, _html} = live(conn, ~p"/generos?pasta=mpb")
      assert has_element?(view, "#check-folder-mpb", "Conferir 2 faixas com IA")

      view |> element("#check-folder-mpb") |> render_click()
      assert_enqueued(worker: ClassifyWorker, args: %{folder: "mpb"})
      assert :ok = perform_job(ClassifyWorker, %{folder: "mpb"})

      assert has_element?(
               view,
               "#classify-status-mpb",
               "2 conferidas · 1 de acordo · 1 sugestões de saída"
             )

      assert [%{track_id: moved_id}] = Organization.list_by(status: :pending, source: :claude)
      moved = Enum.find([stays, leaves], &(&1.id == moved_id))
      assert has_element?(view, "#misfiled-mpb li", moved.tag_title)
      assert has_element?(view, "#misfiled-mpb li", "0,95")

      assert has_element?(
               view,
               "#misfiled-mpb a[href='/revisao?aba=classifications&pasta=mpb']",
               "Revisar e aplicar"
             )

      assert Enum.all?([stays, leaves], &(Tracks.get(&1.id).genre_folder == "mpb"))
    end
  end

  defp suggest(track, folder, confidence) do
    {:ok, suggestion} =
      Organization.create_suggestion(%{
        track_id: track.id,
        from_rel_path: track.rel_path,
        to_genre_folder: folder,
        source: :claude,
        confidence: confidence
      })

    suggestion
  end

  test "an empty library asks for music instead of praising its filing", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/generos")
    assert has_element?(view, "#triage #genres-import[href='/importados']")
    refute has_element?(view, "#triage", "Tudo o que está na biblioteca tem pasta")

    {:ok, library, _html} = live(conn, ~p"/")
    assert has_element?(library, "#library-empty-links[href='/importados']")
  end
end
