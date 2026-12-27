defmodule BeatgridWeb.TrackDeletionTest do
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Beatgrid.Factory
  import Mox
  import Phoenix.LiveViewTest

  alias Beatgrid.Audio.Metadata
  alias Beatgrid.Library.{FileInfo, Tracks}

  @moduletag :tmp_dir
  setup :isolate_library_root
  setup :set_mox_global

  for screen <- [:detail, :imports] do
    test "#{screen} preserves a same-size replacement made after the warning without a scan", %{
      conn: conn,
      tmp_dir: root
    } do
      path = Path.join(root, "take.mp3")
      File.write!(path, "AAAA")

      track =
        insert(:track,
          source_playlist: "youtube",
          rel_path: "take.mp3",
          filename: "take.mp3",
          file_size_bytes: 4,
          duration_ms: 180_000,
          content_sha256: FileInfo.sha256(path),
          analyzed_at: ~U[2026-01-01 00:00:00Z]
        )

      {route, event} = screen_path(unquote(screen), track)
      {:ok, view, _} = live(conn, route)
      prepare = "button[phx-click=prepare_delete]"
      confirm = "button[phx-click=#{event}]"

      if has_element?(view, prepare) do
        view |> element(prepare) |> render_click()
        assert has_element?(view, "[role=alertdialog]", "take.mp3")
      else
        assert has_element?(view, "#{confirm}[data-confirm*='take.mp3']")
      end

      # An external writer keeps the path, inode and byte count. Only the bytes change.
      File.write!(path, "BBBB")
      view |> element(confirm) |> render_click()

      assert {File.read(path), Tracks.get(track.id) != nil} == {{:ok, "BBBB"}, true}
      assert render(view) =~ "Nada foi apagado"

      # A retry must not turn the stale title into consent for a file of another length.
      stub(Beatgrid.Audio.Mock, :read_metadata, fn _ -> {:ok, %Metadata{duration_ms: 240_000}} end)

      view |> element(prepare) |> render_click()
      refute has_element?(view, "[role=alertdialog]")
      assert render(view) =~ "Nada foi apagado"
      assert render(view) =~ "pode ser outra gravação"
      assert File.read!(path) == "BBBB"
      assert Tracks.get(track.id)
    end

    test "#{screen} rejects a cancelled confirmation even when the same warning is open again", %{
      conn: conn,
      tmp_dir: root
    } do
      path = Path.join(root, "take.mp3")
      File.write!(path, "AAAA")

      track =
        insert(:track,
          source_playlist: "youtube",
          rel_path: "take.mp3",
          filename: "take.mp3",
          content_sha256: FileInfo.sha256(path)
        )

      {route, event} = screen_path(unquote(screen), track)
      {:ok, view, _} = live(conn, route)
      prepare = "#prepare-delete-#{track.id}"
      view |> element(prepare) |> render_click()

      [token] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("button[phx-click=#{event}]")
        |> LazyHTML.attribute("phx-value-token")

      view |> element("#cancel-delete") |> render_click()
      refute has_element?(view, "[role=alertdialog]")
      view |> element(prepare) |> render_click()
      assert has_element?(view, "[role=alertdialog]")
      render_click(view, event, %{"id" => track.id, "token" => token})
      refute has_element?(view, "[role=alertdialog]")
      assert Tracks.get(track.id)
      assert File.read(path) == {:ok, "AAAA"}
    end
  end

  test "the warning says the app does not recognize the file, and the DJ can delete it", %{
    conn: conn,
    tmp_dir: root
  } do
    path = Path.join(root, "take.mp3")
    File.write!(path, "AAAA")

    track =
      insert(:track,
        rel_path: "take.mp3",
        filename: "take.mp3",
        duration_ms: 180_000,
        content_sha256: FileInfo.sha256(path)
      )

    stub(Beatgrid.Audio.Mock, :read_metadata, fn _ -> {:ok, %Metadata{duration_ms: 180_000}} end)
    {:ok, view, _} = live(conn, ~p"/track/#{track.id}")
    prepare = "#prepare-delete-#{track.id}"
    view |> element(prepare) |> render_click()
    assert has_element?(view, "[role=alertdialog]", "take.mp3")
    refute has_element?(view, "[role=alertdialog]", "pode ter mudado fora do app")
    view |> element("#cancel-delete") |> render_click()

    File.write!(path, "tagged")
    view |> element(prepare) |> render_click()
    assert has_element?(view, "[role=alertdialog]", "pode ter mudado fora do app")
    view |> element("button[phx-click=delete_track]") |> render_click()
    refute File.exists?(path)
  end

  test "the DJ reads a file another program changed, and the warning loses its doubt", %{
    conn: conn,
    tmp_dir: root
  } do
    path = Path.join(root, "take.mp3")
    File.write!(path, "AAAA")

    track =
      insert(:track,
        rel_path: "take.mp3",
        filename: "take.mp3",
        duration_ms: 180_000,
        content_sha256: FileInfo.sha256(path)
      )

    File.write!(path, "tagged")
    {:ok, view, _} = live(conn, ~p"/track/#{track.id}")
    prepare = "#prepare-delete-#{track.id}"

    stub(Beatgrid.Audio.IntegrityCheckerMock, :check, fn _ -> :ok end)
    stub(Beatgrid.Audio.Mock, :read_metadata, fn _ -> {:ok, %Metadata{duration_ms: 240_000}} end)
    view |> element("#reread-file", "Ler este arquivo de novo") |> render_click()
    assert render(view) =~ "pode ser outra gravação"
    view |> element(prepare) |> render_click()
    refute has_element?(view, "[role=alertdialog]")

    stub(Beatgrid.Audio.Mock, :read_metadata, fn _ -> {:ok, %Metadata{duration_ms: 180_000}} end)
    view |> element("#reread-file") |> render_click()
    assert render(view) =~ "Arquivo lido"
    view |> element(prepare) |> render_click()
    assert has_element?(view, "[role=alertdialog]", "take.mp3")
    refute has_element?(view, "[role=alertdialog]", "pode ter mudado fora do app")
    view |> element("button[phx-click=delete_track]") |> render_click()
    refute File.exists?(path)
  end

  defp screen_path(:detail, track), do: {~p"/track/#{track.id}", "delete_track"}
  defp screen_path(:imports, _track), do: {~p"/importados", "delete"}
end
