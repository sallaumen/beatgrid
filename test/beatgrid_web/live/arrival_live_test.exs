defmodule BeatgridWeb.ArrivalLiveTest do
  # The playing pointer is global and file checks use the isolated library.
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.Library
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Playback
  alias Beatgrid.Workers.DownloadWorker
  alias Beatgrid.YouTube

  @moduletag :tmp_dir
  setup :isolate_library_root

  setup %{conn: conn} do
    Playback.clear_now_playing()
    on_exit(&Playback.clear_now_playing/0)
    {:ok, page, _html} = live(conn, ~p"/importados")
    %{view: find_live_child(page, "arrival-view")}
  end

  defp recording(title, attrs \\ []) do
    track = insert(:track, [tag_title: title, duration_ms: 204_000] ++ attrs)
    path = Path.join(Library.library_root(), track.rel_path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "audio fixture")
    track
  end

  defp arrival(id, track) do
    {:track_arrived, %{job_id: id, track_id: track.id, alone?: true, reused?: false}}
  end

  test "the recording is ready before analysis finishes and updates in place", %{view: view} do
    source = recording("Primeira", bpm_manual: 120.0, camelot_manual: "8B")
    Playback.set_now_playing(%{track_id: source.id})
    request = recording("Xote na varanda", tag_artist: "Trio do Baile")

    refute has_element?(view, ".arrival-card")
    send(view.pid, arrival(10, request))
    assert has_element?(view, "#arrival[data-track='#{request.id}']", "Xote na varanda")
    assert has_element?(view, ".arrival-status", "Medindo BPM e tom. Já pode tocar.")
    assert has_element?(view, ".arrival-facts", "3:24")
    assert has_element?(view, "canvas[data-wave^='/audio/#{request.id}/waveform']")
    assert has_element?(view, "button[data-action=next]")

    assert {:ok, _} = Tracks.update(request, %{bpm_detected: 104.0, camelot_detected: "7B"})

    Phoenix.PubSub.broadcast(
      Beatgrid.PubSub,
      "analysis:#{request.id}",
      {:analysis_finished, request.id, 11, :done}
    )

    assert has_element?(view, ".arrival-facts", "104 BPM")
    assert has_element?(view, ".arrival-facts", "7B")
    assert has_element?(view, ".arrival-relation [data-jump=true]", "−16 BPM")
    assert has_element?(view, ".arrival-relation", "tom vizinho")
    refute has_element?(view, ".arrival-status", "Medindo")
  end

  test "a second arrival waits its turn instead of taking the card under the DJ's hand",
       %{view: view} do
    first = recording("Primeira")
    next = recording("Segunda")
    send(view.pid, arrival(20, first))
    send(view.pid, arrival(21, next))
    send(view.pid, arrival(20, first))
    send(view.pid, arrival(21, next))
    assert has_element?(view, ".arrival-title", "Primeira")
    assert has_element?(view, ".arrival-more", "Mais 1 depois desta: Segunda")
    assert has_element?(view, "#arrival[data-waiting='Segunda']")

    # The measurement of a waiting request ends before its card opens.
    send(view.pid, {:analysis_finished, next.id, 22, :failed})
    assert has_element?(view, ".arrival-status", "Medindo")

    view |> element(".arrival-dismiss") |> render_click()
    assert has_element?(view, ".arrival-title", "Segunda")
    assert has_element?(view, ".arrival-status", "Sem BPM")
    refute has_element?(view, ".arrival-more")

    send(view.pid, arrival(20, first))
    send(view.pid, {:analysis_finished, first.id, 23, :file_missing})
    render_hook(element(view, "#arrival"), "dismiss", %{"job" => 20})
    assert has_element?(view, ".arrival-title", "Segunda")
    refute has_element?(view, ".arrival-status", "Arquivo ausente")

    view |> element(".arrival-dismiss") |> render_click()
    send(view.pid, arrival(21, next))
    refute has_element?(view, ".arrival-card")
  end

  test "a waiting song that left the library gives its turn to the next one", %{view: view} do
    gone = recording("Saiu")
    send(view.pid, arrival(30, recording("Primeira")))
    send(view.pid, arrival(31, gone))
    send(view.pid, arrival(32, recording("Terceira")))
    assert has_element?(view, ".arrival-more", "Mais 2")
    Beatgrid.Repo.delete!(gone)
    view |> element(".arrival-dismiss") |> render_click()
    assert has_element?(view, ".arrival-title", "Terceira")
    refute has_element?(view, ".arrival-more")
  end

  test "a damaged file is not called missing", %{view: view} do
    track = recording("Chiado")
    send(view.pid, arrival(60, track))
    {:ok, _} = Tracks.update(track, %{integrity_status: :corrupt})
    send(view.pid, {:integrity_checked, track.id})
    assert has_element?(view, "#arrival[data-missing=true] .arrival-status", "Corrompido")
    refute has_element?(view, ".arrival-status", "Arquivo ausente")
    refute has_element?(view, "button[data-action]")
  end

  test "the queue and terminal failure name the request, separately from a playable arrival", %{
    view: view
  } do
    {:ok, job} = DownloadWorker.enqueue("https://youtu.be/aaaaaaaaaaa", title: "Pedido")
    YouTube.broadcast_tick()
    assert has_element?(view, ".arrival-pending", "Na fila")
    assert has_element?(view, ".arrival-pending", "Pedido")

    send(view.pid, arrival(0, recording("Outra")))

    send(
      view.pid,
      {:download_failed, %{job_id: job.id, alone?: true, title: "Pedido", code: :exhausted}}
    )

    assert has_element?(view, ".arrival-failure", "Tentei várias vezes.")
    assert has_element?(view, ".arrival-failure a[href^='/jobs']")
    refute has_element?(view, ".arrival-pending")
    view |> element(".arrival-failure button") |> render_click()
    refute has_element?(view, ".arrival-failure")
    assert has_element?(view, ".arrival-card", "Outra")
  end

  test "a batch keeps one line and counts each result only once", %{view: view} do
    jobs =
      for id <- ["bbbbbbbbbbb", "ccccccccccc"] do
        {:ok, job} = DownloadWorker.enqueue("https://youtu.be/" <> id, bulk: true)
        job
      end

    YouTube.broadcast_tick()
    assert has_element?(view, ".arrival-batch", "0 de 2")
    track = recording("Lote")

    for job <- jobs, _repeat <- 1..2 do
      send(
        view.pid,
        {:track_arrived, %{job_id: job.id, track_id: track.id, alone?: false, reused?: false}}
      )
    end

    assert has_element?(view, ".arrival-batch", "2 de 2")
    refute has_element?(view, ".arrival-card")
  end

  test "a delayed batch notification never displaces an unrelated pending job", %{view: view} do
    {:ok, job} = DownloadWorker.enqueue("https://youtu.be/eeeeeeeeeee", bulk: true)
    YouTube.broadcast_tick()
    assert has_element?(view, ".arrival-batch", "0 de 1")
    track = recording("Já tinha chegado")

    send(
      view.pid,
      {:track_arrived, %{job_id: job.id + 1, track_id: track.id, alone?: false, reused?: false}}
    )

    assert has_element?(view, ".arrival-batch", "1 de 2")
  end

  test "a missing file never offers playback", %{view: view} do
    send(view.pid, arrival(50, insert(:track, tag_title: "Ausente")))
    assert has_element?(view, "#arrival[data-missing=true]", "Arquivo ausente")
    refute has_element?(view, "button[data-action]")
  end

  test "the newest request can take a card nobody answered, and gives it back", %{view: view} do
    for {id, title} <- [{70, "Primeira"}, {71, "Segunda"}, {72, "Terceira"}],
        do: send(view.pid, arrival(id, recording(title)))

    hook = element(view, "#arrival")
    render_hook(hook, "newest", %{"job" => "71"})
    assert has_element?(view, ".arrival-title", "Primeira")

    render_hook(hook, "newest", %{"job" => "70"})
    assert has_element?(view, "#arrival[data-job='72'][data-jobs='72 70 71']")
    assert has_element?(view, ".arrival-title", "Terceira")
    assert has_element?(view, ".arrival-more", "Mais 2 depois desta: Primeira, Segunda")

    render_hook(hook, "dismiss", %{"job" => "72"})
    assert has_element?(view, ".arrival-title", "Primeira")
    render_hook(hook, "dismiss", %{"job" => "70"})
    render_hook(hook, "newest", %{"job" => "71"})
    assert has_element?(view, ".arrival-title", "Segunda")
  end

  test "a remount can recover the exact request confirmed before the outage", %{conn: conn} do
    track = recording("Pedido antigo")
    {:ok, job} = DownloadWorker.enqueue("https://youtu.be/ddddddddddd", title: "Pedido antigo")

    running =
      job |> Ecto.Changeset.change(state: "executing", attempt: 1) |> Beatgrid.Repo.update!()

    :ok = YouTube.track_arrived(running, track.id, true)
    disconnected = System.system_time(:millisecond) + 7000
    {:ok, page, _} = live(conn, ~p"/importados")
    view = find_live_child(page, "arrival-view")
    render_hook(element(view, "#arrival"), "recover", %{"since" => disconnected})
    refute has_element?(view, ".arrival-title")

    render_hook(element(view, "#arrival"), "recover", %{
      "since" => disconnected,
      "jobs" => [job.id]
    })

    assert has_element?(view, ".arrival-title", "Pedido antigo")
  end

  test "requests waiting behind the open card survive a remount, in order", %{conn: conn} do
    arrive = fn id, title, opts ->
      {:ok, job} = DownloadWorker.enqueue("https://youtu.be/" <> id, [title: title] ++ opts)

      job =
        job |> Ecto.Changeset.change(state: "executing", attempt: 1) |> Beatgrid.Repo.update!()

      :ok = YouTube.track_arrived(job, recording(title).id, false)
      job.id
    end

    arrive.("eeeeeeeeeee", "Já atendida", [])
    open = arrive.("fffffffffff", "Primeira", [])
    arrive.("hhhhhhhhhhh", "Do lote", bulk: true)
    waiting = for n <- 1..9, do: arrive.("gggggggggg#{n}", "Pedido #{n}", [])

    # Everything had arrived before the drop, with "Primeira" on the card. The browser
    # no longer holds "Já atendida".
    dropped = System.system_time(:millisecond) + 1000
    {:ok, page, _} = live(conn, ~p"/importados")
    view = find_live_child(page, "arrival-view")
    jobs = [open | waiting]
    render_hook(element(view, "#arrival"), "recover", %{"since" => dropped, "jobs" => jobs})
    assert has_element?(view, ".arrival-title", "Primeira")
    assert has_element?(view, ".arrival-more", "Mais 9 depois desta: Pedido 1, Pedido 2")
    refute has_element?(view, ".arrival-batch")
  end

  test "neither a batch nor a request landing first costs the ones that waited", %{conn: conn} do
    arrive = fn id, title, opts ->
      {:ok, job} = DownloadWorker.enqueue("https://youtu.be/" <> id, [title: title] ++ opts)

      job =
        job |> Ecto.Changeset.change(state: "executing", attempt: 1) |> Beatgrid.Repo.update!()

      :ok = YouTube.track_arrived(job, recording(title).id, false)
      job.id
    end

    open = arrive.("fffffffffff", "Primeira", [])
    dropped = System.system_time(:millisecond)
    Process.sleep(2)
    arrive.("ggggggggggg", "Na queda", [])
    for n <- 10..69, do: arrive.("hhhhhhhhh#{n}", "Do lote #{n}", bulk: true)

    {:ok, page, _} = live(conn, ~p"/importados")
    view = find_live_child(page, "arrival-view")
    arrive.("iiiiiiiiiii", "Logo depois", [])
    assert has_element?(view, ".arrival-title", "Logo depois")
    render_hook(element(view, "#arrival"), "recover", %{"since" => dropped, "jobs" => [open]})
    assert has_element?(view, ".arrival-more", "Mais 2 depois desta: Primeira, Na queda")
  end

  test "a fresh connection recovers a result missed while away, once", %{conn: conn} do
    {:ok, panel, _} = live(conn, ~p"/painel")
    track = recording("Voltou")
    since = System.system_time(:millisecond) - 1000
    {:ok, job} = DownloadWorker.enqueue("https://youtu.be/ddddddddddd", title: "Voltou")

    running =
      job |> Ecto.Changeset.change(state: "executing", attempt: 1) |> Beatgrid.Repo.update!()

    :ok = YouTube.track_arrived(running, track.id, true)
    :ok = YouTube.broadcast_tick()
    assert has_element?(panel, "#app-navigation")
    {:ok, page, _} = live(conn, ~p"/importados")
    view = find_live_child(page, "arrival-view")
    for _ <- 1..2, do: render_hook(element(view, "#arrival"), "recover", %{"since" => since})
    assert has_element?(view, ".arrival-card", "Já estava na biblioteca")
    assert has_element?(view, ".arrival-title", "Voltou")
    refute has_element?(view, ".arrival-more")
  end
end
