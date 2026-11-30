defmodule BeatgridWeb.RatingSyncTest do
  use BeatgridWeb.ConnCase, async: true, oban: true

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.Library.Tracks
  alias Beatgrid.Workers.MoveBatchWorker
  alias BeatgridWeb.LibraryNavigation

  test "a single score in another tab updates the filtered selection and the detail's next track",
       %{conn: conn} do
    target = track(10)
    next = track(9)
    last = track(8)
    path = "/?dir=desc&rating_min=8&sort=rating"
    {:ok, library, _} = live(conn, path)
    render_click(library, "toggle_select_mode")
    render_click(library, "toggle_select", %{"id" => next.id})
    assert has_element?(library, "#library-batch-bar")

    {:ok, observer, _} = live(conn, detail(path, target.id))
    assert has_element?(observer, "#track-library-next[href='#{detail(path, next.id)}']")
    {:ok, editor, _} = live(conn, ~p"/track/#{next.id}")
    editor |> element("#track-score button[phx-value-n='4']") |> render_click()

    refute has_element?(library, "#library-track-#{next.id}")
    refute has_element?(library, "#library-batch-bar")
    assert has_element?(observer, "#track-library-next[href='#{detail(path, last.id)}']")
  end

  test "a bulk rating refreshes another open sheet and reads the latest score on delayed ticks",
       %{conn: conn} do
    current = track(8)
    other = track(1)
    {:ok, observer, _} = live(conn, ~p"/track/#{current.id}")
    {:ok, editor, _} = live(conn, "/")
    render_click(editor, "toggle_select_mode")
    render_click(editor, "select_all")
    render_click(editor, "rate_selected", %{"rating" => "10"})
    assert has_element?(observer, "#track-score button[phx-value-n='10'][aria-pressed=true]")

    {:ok, nil} = Tracks.set_rating(current.id, nil, origin: :library)
    send(observer.pid, {:ratings_changed, [current.id, other.id]})
    assert has_element?(observer, "#track-score button[phx-value-n='clear'][aria-pressed=true]")
    assert Tracks.get(other.id).rating == 10
  end

  test "batch operations recheck filters even when the score notification has not arrived", %{
    conn: conn
  } do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
    a = track(9)
    b = track(8)
    {:ok, rater, _} = live(conn, ~p"/?rating_min=8")
    {:ok, mover, _} = live(conn, ~p"/?rating_min=8")

    for view <- [rater, mover] do
      render_click(view, "toggle_select_mode")
      render_click(view, "select_all")
      assert has_element?(view, "#library-batch-bar", "2 selecionadas")
    end

    # Commit the score before either view receives its invalidation.
    {:ok, _} = Tracks.update(a, %{rating: 4})
    mover |> form("#batch-move", %{folder: "mpb"}) |> render_submit()
    assert_enqueued(worker: MoveBatchWorker, args: %{"ids" => [b.id], "folder" => "mpb"})
    render_click(rater, "rate_selected", %{"rating" => "10"})
    assert Tracks.get(a.id).rating == 4
    assert Tracks.get(b.id).rating == 10
  end

  test "an open action or folder menu survives unrelated scores but stays closed after its row leaves and returns",
       %{conn: conn} do
    target = track(8)
    other = track(9)

    for menu <- ["row", "folder"] do
      {:ok, view, _} = live(conn, ~p"/?rating_min=8")
      trigger = "#library-#{menu}-trigger-#{target.id}"
      view |> element(trigger) |> render_click()
      {:ok, _} = Tracks.set_rating(other.id, 10, origin: :library)
      assert has_element?(view, "#{trigger}[aria-expanded=true]")

      {:ok, _} = Tracks.set_rating(target.id, 1, origin: :library)
      refute has_element?(view, trigger)
      {:ok, _} = Tracks.set_rating(target.id, 8, origin: :library)
      assert has_element?(view, "#{trigger}[aria-expanded=false]")
      refute has_element?(view, "#library-#{menu}-actions-#{target.id}")
    end
  end

  defp track(rating), do: insert(:track, rating: rating, analyzed_at: DateTime.utc_now(:second))
  defp detail(path, id), do: ~p"/track/#{id}?library=#{LibraryNavigation.focus_path(path, id)}"
end
