defmodule BeatgridWeb.LibraryLiveMoveTest do
  # async: false — the row ⋯ menu and batch bar drive real on-disk moves
  # (override :library_root) and the move's Tagging write goes through the global
  # Mox stub, so the LiveView process must see it (set_mox_global).
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Phoenix.LiveViewTest
  import Mox
  import Beatgrid.Factory

  alias Beatgrid.Library.Tracks
  alias Beatgrid.Workers.{MoveBatchWorker, UndoBatchWorker}

  setup :set_mox_global
  setup :isolate_library_root

  setup tags do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
    insert(:genre_folder, key: "forro", display_name: "Forró", dir_name: "Forró")

    if root = tags[:tmp_dir] do
      File.mkdir_p!(Path.join(root, "_Inbox"))
    end

    # The genre tag write goes through the Tagging.Writer port (mocked, 2-arity).
    stub(Beatgrid.Tagging.Mock, :write_genre, fn _path, _genre -> :ok end)
    :ok
  end

  describe "row ⋯ menu" do
    @tag :tmp_dir
    test "Mover para moves the track on disk, updates the row, and shows an undo toast", %{
      conn: conn,
      tmp_dir: root
    } do
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/x.mp3"), "bytes")

      track =
        insert(:track,
          status: :present,
          rel_path: "MPB/x.mp3",
          filename: "x.mp3",
          genre_folder: "mpb",
          tag_title: "Mover-me",
          tag_artist: "Artista"
        )

      {:ok, view, _html} = live(conn, ~p"/")

      view
      |> element("button[phx-value-id='#{track.id}'][phx-click='row_menu_toggle']")
      |> render_click()

      html =
        view
        |> element("button[phx-click='move_track'][phx-value-to='forro']")
        |> render_click()

      assert Tracks.get(track.id).genre_folder == "forro"
      assert File.exists?(Path.join(root, "Forró/x.mp3"))
      refute File.exists?(Path.join(root, "MPB/x.mp3"))
      # the undo affordance appears
      assert html =~ "Desfazer"
    end

    @tag :tmp_dir
    test "Mover para says so when the file cannot be moved", %{conn: conn} do
      # The row exists but its file is gone from disk, so the rename fails.
      track =
        insert(:track,
          status: :present,
          rel_path: "MPB/sumiu.mp3",
          filename: "sumiu.mp3",
          genre_folder: "mpb"
        )

      {:ok, view, _html} = live(conn, ~p"/")

      view
      |> element("button[phx-value-id='#{track.id}'][phx-click='row_menu_toggle']")
      |> render_click()

      view
      |> element("button[phx-click='move_track'][phx-value-to='forro']")
      |> render_click()

      assert Tracks.get(track.id).genre_folder == "mpb"
      assert has_element?(view, "#flash-error", "Não foi possível mover o arquivo.")
    end

    test "Parecidas pre-fills the filters around a track and narrows the list", %{conn: conn} do
      ref =
        insert(:track,
          status: :present,
          genre_folder: "mpb",
          tag_title: "Referência",
          tag_artist: "Ref",
          norm_artist: "ref",
          soundcharts_song: build(:soundcharts_song, camelot: "8A", energy: 0.6)
        )

      insert(:track,
        status: :present,
        genre_folder: "mpb",
        tag_title: "Vizinha",
        tag_artist: "Viz",
        norm_artist: "viz",
        soundcharts_song: build(:soundcharts_song, camelot: "9A", energy: 0.6)
      )

      insert(:track,
        status: :present,
        genre_folder: "mpb",
        tag_title: "Distante",
        tag_artist: "Dist",
        norm_artist: "dist",
        soundcharts_song: build(:soundcharts_song, camelot: "3B", energy: 0.1)
      )

      {:ok, view, _html} = live(conn, ~p"/")

      view
      |> element("button[phx-value-id='#{ref.id}'][phx-click='row_menu_toggle']")
      |> render_click()

      html =
        view
        |> element("button[phx-click='similar_to'][phx-value-track_id='#{ref.id}']")
        |> render_click()

      # the reference + its harmonic neighbor stay; the far/low-energy one drops
      assert html =~ "Referência"
      assert html =~ "Vizinha"
      refute html =~ "Distante"
      assert has_element?(view, "#library-remove-energy", "Energia 48–72")
      assert has_element?(view, "#library-remove-camelot", "Tom 8A + compatíveis")
      assert has_element?(view, "#library-remove-genre_folder", "MPB")
    end
  end

  describe "Pasta column inline picker" do
    @tag :tmp_dir
    test "clicking the folder badge opens a picker that moves the track on disk", %{
      conn: conn,
      tmp_dir: root
    } do
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/x.mp3"), "bytes")

      track =
        insert(:track,
          status: :present,
          rel_path: "MPB/x.mp3",
          filename: "x.mp3",
          genre_folder: "mpb",
          tag_title: "Pasta-inline",
          tag_artist: "Art"
        )

      {:ok, view, _html} = live(conn, ~p"/")

      # the picker's move buttons stay hidden until the badge is clicked
      refute has_element?(view, "button[phx-click='move_track'][phx-value-to='forro']")

      view
      |> element("button[phx-click='folder_menu_toggle'][phx-value-id='#{track.id}']")
      |> render_click()

      html =
        view
        |> element("button[phx-click='move_track'][phx-value-to='forro']")
        |> render_click()

      assert Tracks.get(track.id).genre_folder == "forro"
      assert File.exists?(Path.join(root, "Forró/x.mp3"))
      refute File.exists?(Path.join(root, "MPB/x.mp3"))
      assert html =~ "Desfazer"
    end

    test "an unfiled track keeps an empty folder cell that still opens the picker", %{
      conn: conn
    } do
      track =
        insert(:track, status: :present, genre_folder: nil, tag_title: "Sem", tag_artist: "P")

      {:ok, view, html} = live(conn, ~p"/")
      refute html =~ "sem pasta"

      assert has_element?(
               view,
               "#library-folder-trigger-#{track.id}[title='Sem pasta. Escolher uma.']"
             )

      view
      |> element("button[phx-click='folder_menu_toggle'][phx-value-id='#{track.id}']")
      |> render_click()

      assert has_element?(view, "button[phx-click='move_track'][phx-value-to='mpb']")
    end
  end

  describe "batch select mode" do
    @tag :tmp_dir
    test "Mover N moves every selected track under one undoable batch", %{
      conn: conn,
      tmp_dir: root
    } do
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/a.mp3"), "a")
      File.write!(Path.join(root, "MPB/b.mp3"), "b")

      a =
        insert(:track,
          status: :present,
          rel_path: "MPB/a.mp3",
          filename: "a.mp3",
          genre_folder: "mpb",
          tag_title: "A",
          tag_artist: "AA"
        )

      b =
        insert(:track,
          status: :present,
          rel_path: "MPB/b.mp3",
          filename: "b.mp3",
          genre_folder: "mpb",
          tag_title: "B",
          tag_artist: "BB"
        )

      {:ok, view, _html} = live(conn, ~p"/")

      view
      |> element("button[phx-click='toggle_select'][phx-value-id='#{a.id}']")
      |> render_click()

      view
      |> element("button[phx-click='toggle_select'][phx-value-id='#{b.id}']")
      |> render_click()

      assert has_element?(view, "#batch-move button[type=submit]", "Mover 2 faixas")
      refute has_element?(view, "#batch-move[phx-change=move_selected]")
      refute_enqueued(worker: MoveBatchWorker)

      html =
        view
        |> form("#batch-move", %{folder: "forro"})
        |> render_submit()

      assert html =~ "Movimentação solicitada · 2 faixas"
      refute has_element?(view, "#batch-move")
      render_submit(view, "move_selected", %{"folder" => "forro"})
      assert [job] = all_enqueued(worker: MoveBatchWorker)
      assert :ok = perform_job(MoveBatchWorker, job.args)

      assert Tracks.get(a.id).genre_folder == "forro"
      assert Tracks.get(b.id).genre_folder == "forro"

      # The completion broadcast swaps the toast for the undoable one.
      assert render(view) =~ "Desfazer"
    end

    test "Avaliar N rates every selected track", %{conn: conn} do
      a = insert(:track, status: :present, tag_title: "A", tag_artist: "AA", rating: nil)
      b = insert(:track, status: :present, tag_title: "B", tag_artist: "BB", rating: nil)

      {:ok, view, _html} = live(conn, ~p"/")

      view
      |> element("button[phx-click='toggle_select'][phx-value-id='#{a.id}']")
      |> render_click()

      view
      |> element("button[phx-click='toggle_select'][phx-value-id='#{b.id}']")
      |> render_click()

      view |> form("#batch-rate", %{rating: "8"}) |> render_change()

      assert Tracks.get(a.id).rating == 8
      assert Tracks.get(b.id).rating == 8
    end

    @tag :tmp_dir
    test "Desfazer reverts the last batch move", %{conn: conn, tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/x.mp3"), "bytes")

      track =
        insert(:track,
          status: :present,
          rel_path: "MPB/x.mp3",
          filename: "x.mp3",
          genre_folder: "mpb",
          tag_title: "X",
          tag_artist: "XX"
        )

      {:ok, view, _html} = live(conn, ~p"/")

      view
      |> element("button[phx-value-id='#{track.id}'][phx-click='row_menu_toggle']")
      |> render_click()

      view
      |> element("button[phx-click='move_track'][phx-value-to='forro']")
      |> render_click()

      assert Tracks.get(track.id).genre_folder == "forro"

      other_batch = Ecto.UUID.generate()
      Beatgrid.Operations.broadcast_undone(%{batch_id: other_batch, undone: 2, failed: 0})
      assert has_element?(view, "button[phx-click='undo_move']")

      # Desfazer only enqueues; unrelated work cannot dismiss its progress.
      view |> element("button[phx-click='undo_move']") |> render_click()
      Beatgrid.Operations.broadcast_undo_failed(%{batch_id: other_batch, reason: "cancelled"})
      assert render(view) =~ "Desfazendo o último lote"
      refute render(view) =~ "Não consegui desfazer"

      assert [job] = all_enqueued(worker: UndoBatchWorker)
      assert :ok = perform_job(UndoBatchWorker, job.args)

      assert Tracks.get(track.id).genre_folder == "mpb"
      assert File.exists?(Path.join(root, "MPB/x.mp3"))
      refute File.exists?(Path.join(root, "Forró/x.mp3"))
    end
  end

  describe "batch move result" do
    test "the toast counts the tracks that stayed behind", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")

      for {moved, failed, label} <- [
            {3, 2, "3 faixas movidas. 2 ficaram onde estavam."},
            {1, 1, "1 faixa movida. 1 ficou onde estava."},
            {0, 2, "Nada foi movido. 2 ficaram onde estavam."},
            {2, 0, "2 faixas movidas."}
          ] do
        result = %{moved: moved, failed: failed, batch_id: Ecto.UUID.generate()}
        send(view.pid, {:tracks_moved, result})
        html = render(view)
        assert html =~ label
        refute failed == 0 and html =~ "onde estava"
      end
    end
  end

  test "the selection enters a set in the order on screen; a new set opens to be named", %{
    conn: conn
  } do
    [a, b, c] =
      for bpm <- [90.0, 100.0, 110.0], do: insert(:track, status: :present, bpm_manual: bpm)

    {:ok, set} = Beatgrid.Sets.create("Sexta")
    {:ok, _} = Beatgrid.Sets.append(set, b)
    {:ok, view, _html} = live(conn, ~p"/?sort=bpm&dir=desc")

    pick = fn tracks ->
      for t <- tracks,
          do:
            view
            |> element("button[phx-click='toggle_select'][phx-value-id='#{t.id}']")
            |> render_click()
    end

    pick.([a, b, c])
    view |> form("#batch-set", %{set: set.id}) |> render_submit()
    assert Enum.map(Beatgrid.Sets.tracks(set), & &1.id) == [b.id, c.id, a.id]
    assert has_element?(view, "#library-set-toast", "2 faixas em “Sexta”.")
    assert has_element?(view, "#library-set-toast", "1 faixa já estava lá.")
    assert has_element?(view, "#library-set-toast a[href='/set/#{set.id}']", "Abrir set")
    refute has_element?(view, "#batch-set")

    view |> element("#library-set-toast button", "Desfazer") |> render_click()
    assert Enum.map(Beatgrid.Sets.tracks(set), & &1.id) == [b.id]
    assert has_element?(view, "#library-set-toast", "2 faixas fora de “Sexta”.")
    refute has_element?(view, "#library-set-toast button", "Desfazer")

    pick.([a, c])
    view |> form("#batch-set", %{set: "new"}) |> render_submit()
    {"/set/" <> new_id, _flash} = assert_redirect(view)

    assert Enum.map(Beatgrid.Sets.tracks(%Beatgrid.Sets.RecSet{id: new_id}), & &1.id) == [
             c.id,
             a.id
           ]
  end

  test "a set deleted meanwhile keeps the selection and says so", %{conn: conn} do
    track = insert(:track, status: :present)
    {:ok, view, _html} = live(conn, ~p"/")

    view
    |> element("button[phx-click='toggle_select'][phx-value-id='#{track.id}']")
    |> render_click()

    render_hook(view, "set_selected", %{"set" => Ecto.UUID.generate()})
    assert render(view) =~ "Esse set não existe mais. Escolha outro."
    assert has_element?(view, "#batch-set")
  end
end
