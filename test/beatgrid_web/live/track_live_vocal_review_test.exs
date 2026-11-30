defmodule BeatgridWeb.TrackLiveVocalReviewTest do
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Beatgrid.Factory
  import Phoenix.LiveViewTest
  import Mox

  alias Beatgrid.Audio.LyricTranscriberMock
  alias Beatgrid.Library.Tracks
  alias BeatgridWeb.VocalReviewComponent

  @moduletag :tmp_dir
  setup :isolate_library_root
  setup :set_mox_global

  test "the track offers local transcription and waits for an explicit request", %{
    conn: conn,
    tmp_dir: root
  } do
    File.write!(Path.join(root, "ensaio.wav"), "fixture audio")
    track = insert(:track, rel_path: "ensaio.wav", analyzed_at: ~U[2026-01-01 00:00:00Z])
    {:ok, view, _} = live(conn, ~p"/track/#{track.id}")

    button = "#track-markers button[phx-click=transcribe_voice]"
    assert has_element?(view, button, "Transcrever")
    assert has_element?(view, "#track-vocal-review", "Reconhecimento de voz local")
    refute has_element?(view, "#track-vocal-review [phx-click=confirm_vocal_line]")
    view |> element(button) |> render_click()

    assert has_element?(view, "#track-vocal-review [role=status]", "Aguardando a transcrição")
    refute has_element?(view, button)
  end

  test "reloads a pending job, auditions a recognized line at its timestamp and confirms one marker",
       %{conn: conn, tmp_dir: root} do
    path = Path.join(root, "voz.wav")
    File.write!(path, "fixture audio")

    track =
      insert(:track,
        rel_path: "voz.wav",
        duration_ms: 65_000,
        analyzed_at: ~U[2026-01-01 00:00:00Z]
      )

    line = %{"ms" => 14_850, "label" => "Luz no salão"}

    expect(LyricTranscriberMock, :transcribe, fn ^path -> {:ok, [line]} end)
    {:ok, first, _} = live(conn, ~p"/track/#{track.id}")
    first |> element("#track-vocal-review button[phx-click=transcribe_voice]") |> render_click()
    {:ok, view, _} = live(conn, ~p"/track/#{track.id}")
    assert has_element?(view, "#track-vocal-review [role=status]", "Aguardando")
    assert %{success: 1} = Oban.drain_queue(queue: :analysis)

    Phoenix.LiveView.send_update(view.pid, VocalReviewComponent,
      id: "vocal-review-#{track.id}",
      poll: true
    )

    html = render(view)
    assert has_element?(view, "#track-vocal-lines li", "Luz no salão")
    assert has_element?(view, "#track-vocal-lines button", "0:14,850")
    assert Tracks.get(track.id).cue_points == []

    [command] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#track-vocal-lines button[aria-label^=Ouvir]")
      |> LazyHTML.attribute("phx-click")

    id = track.id

    assert [
             [
               "dispatch",
               %{
                 "event" => "beatgrid:play",
                 "to" => "#player-audio",
                 "detail" => %{"id" => ^id, "at_ms" => 14_850, "src" => path}
               }
             ]
           ] = Jason.decode!(command)

    assert path == "/audio/#{id}"

    confirm = "#track-vocal-lines button[phx-click=confirm_vocal_line]"
    view |> element(confirm) |> render_click(%{"label" => "Outra frase"})
    assert has_element?(view, "#track-vocal-review [role=status]", "A transcrição mudou")
    assert Tracks.get(track.id).cue_points == []

    view |> element(confirm) |> render_click()
    assert has_element?(view, "#track-vocal-lines li", "Confirmado")
    refute has_element?(view, confirm)
    assert has_element?(view, "#track-rename-14850 input[value='Luz no salão']")

    assert [%{"type" => "vocal", "source" => "manual", "label" => "Luz no salão", "ms" => 14_850}] =
             Tracks.get(id).cue_points
  end

  test "a confirmed vocal line shares the intro timestamp and edits independently", %{
    conn: conn,
    tmp_dir: root
  } do
    path = Path.join(root, "intro.wav")
    File.write!(path, "fixture audio")
    intro = %{"ms" => 0, "type" => "intro", "source" => "auto", "label" => "Entrada da sanfona"}

    track =
      insert(:track,
        rel_path: "intro.wav",
        duration_ms: 60_000,
        analyzed_at: ~U[2026-01-01 00:00:00Z],
        cue_points: [intro]
      )

    expect(LyricTranscriberMock, :transcribe, fn ^path ->
      {:ok, [%{"ms" => 0, "label" => "No salão"}]}
    end)

    {:ok, _} = Beatgrid.VocalReview.enqueue(track)
    %{success: 1} = Oban.drain_queue(queue: :analysis)
    {:ok, view, _} = live(conn, ~p"/track/#{track.id}")

    confirm = "#track-vocal-lines button[phx-click=confirm_vocal_line]"
    view |> element(confirm) |> render_click()
    assert has_element?(view, "#track-vocal-lines li", "Confirmado")
    assert has_element?(view, "#track-rename-0 input[value='Entrada da sanfona']")
    assert has_element?(view, "#track-vocal-0 input[value='No salão']")

    view |> form("#track-vocal-0", label: "No meu salão") |> render_submit()
    assert has_element?(view, "#track-vocal-0 input[value='No meu salão']")
    assert has_element?(view, "#track-vocal-lines li", "Outra frase marcada")
    refute has_element?(view, "#track-vocal-review [role=status]", "Marcador vocal confirmado.")
    view |> element("#track-markers button[phx-click=remove_vocal_marker]") |> render_click()
    assert Tracks.get(track.id).cue_points == [intro]
    assert has_element?(view, confirm)
  end
end
