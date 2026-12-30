defmodule BeatgridWeb.RecSetLiveTest do
  # async: false — exporting the set writes under the (overridden) library root.
  use BeatgridWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  alias Beatgrid.Library.Tracks
  alias Beatgrid.Repo
  alias Beatgrid.Sets
  alias Beatgrid.Sets.RecSetQuery

  setup :isolate_library_root

  setup do
    insert(:genre_folder,
      key: "forro_roots",
      display_name: "Forró Roots",
      dir_name: "Forró Roots"
    )

    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
    insert(:genre_folder, key: "forro_mpb", display_name: "Forró MPB", dir_name: "Forró MPB")
    :ok
  end

  defp track_with(camelot, bpm, attrs) do
    song = build(:soundcharts_song, camelot: camelot, tempo_bpm: bpm, energy: 0.5)
    insert(:track, Keyword.merge([soundcharts_song: song, status: :present], attrs))
  end

  defp new_set(view),
    do: view |> element("#set-create", "Novo set") |> render_click()

  # The right-rail panels start collapsed; open one before interacting with it.
  defp open_panel(view, id),
    do: view |> element("button[phx-value-panel='#{id}']") |> render_click()

  # Transition, Respiro and Desconectar render for the passage the DJ opened.
  defp open_passage(view, track),
    do: view |> element("#set-passage-#{track.id}") |> render_click()

  defp append_from_search(view, query, track) do
    open_panel(view, "search")
    view |> form("#track-search", %{q: query}) |> render_change()

    view
    |> element("#search-results button[phx-click=append][phx-value-track='#{track.id}']")
    |> render_click()
  end

  test "the edit controls merge the selected namesakes into a new running order", %{conn: conn} do
    a = insert(:track, tag_title: "Abertura de sexta")
    b = insert(:track, tag_title: "Abertura de sábado")
    {:ok, first} = Sets.create_filled("Baile", [a])
    {:ok, second} = Sets.create_filled("Baile", [b])
    {:ok, view, _} = live(conn, ~p"/set/#{first.id}")

    assert has_element?(view, "#set-tools-#{first.id} summary", "Mais")
    assert has_element?(view, "#set-merge option[value='#{second.id}']", "Abertura de sábado")
    refute has_element?(view, "#set-merge option[value='#{first.id}']")
    view |> form("#set-merge", other_id: second.id) |> render_submit()
    render_async(view)
    [merged] = Enum.reject(Sets.list(), &(&1.id in [first.id, second.id]))
    assert_patch(view, ~p"/set/#{merged.id}")
    assert has_element?(view, "#set-title-input[value='Baile + Baile']")
    assert has_element?(view, "#set-track-#{a.id}")
    assert has_element?(view, "#set-track-#{b.id}")
    render_submit(view, "merge_sets", %{"set_id" => first.id, "other_id" => second.id})
    assert length(Sets.list()) == 3
  end

  test "the set duration distinguishes measured and unknown track lengths", %{conn: conn} do
    {:ok, set} = Sets.create("Durações")
    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}")
    assert has_element?(view, "#set-length", "0 faixas")

    unknown = insert(:track, duration_ms: nil)
    {:ok, _} = Sets.append(set, unknown)
    assert has_element?(view, "#set-length", "1 faixa · duração do áudio desconhecida")

    measured = insert(:track, duration_ms: 125_000)
    {:ok, _} = Sets.append(set, measured)
    assert has_element?(view, "#set-length", "2 faixas · 2 min de áudio conhecido")

    :ok = Sets.remove(set, unknown)
    assert has_element?(view, "#set-length", "1 faixa · 2 min de áudio")
  end

  test "the wide catalog opens its requested tools without disturbing an open planner", %{
    conn: conn
  } do
    {:ok, set} = Sets.create("Bancada do salão")
    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}")

    open_panel(view, "plan")
    render_hook(view, "open_wide_catalog", %{"panels" => ["search", "candidates"]})

    assert has_element?(view, "#set-planning-tools #set-panel-toggle-plan[aria-expanded=true]")
    assert has_element?(view, "#set-catalog-tools #track-search-input")

    assert has_element?(
             view,
             "#set-catalog-tools #set-panel-toggle-candidates[aria-expanded=true]"
           )

    refute has_element?(view, "#track-search-input[phx-mounted]")
  end

  test "opening search while the wide catalog loads keeps the field open", %{conn: conn} do
    {:ok, set} = Sets.create("Busca no salão")
    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}")

    # The click leaves the collapsed rail before the wide layout reaches the browser.
    assert has_element?(view, "#set-panel-toggle-search[aria-expanded=false]")
    render_hook(view, "open_wide_catalog", %{"panels" => ["search", "candidates"]})
    render_click(view, "toggle_panel", %{"panel" => "search", "open" => "true"})
    assert has_element?(view, "#track-search-input")
    assert has_element?(view, "#set-panel-toggle-search[phx-value-open=false]")

    view |> element("#set-panel-toggle-search") |> render_click()
    refute has_element?(view, "#track-search-input")
    render_click(view, "toggle_panel", %{"panel" => "search", "open" => "false"})
    refute has_element?(view, "#track-search-input")
    assert has_element?(view, "#set-panel-toggle-search[phx-value-open=true]")
    assert has_element?(view, "#set-panel-toggle-candidates[aria-expanded=true]")
  end

  test "the passage map distinguishes sequential playback and automatic transitions as the set changes",
       %{conn: conn} do
    {:ok, set} = Sets.create("Noite de xote")

    [a, b, c] =
      for title <- ["Abertura", "Xote miúdo", "Despedida"],
          do: track_with("8A", 110.0, tag_title: title)

    {:ok, _} = Sets.append(set, a)
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    refute has_element?(view, "#set-passage-map")

    {:ok, _} = Sets.append(set, b)
    {:ok, _} = Sets.append(set, c)
    assert has_element?(view, "#set-passage-map", "0 de 2 automáticas")

    assert has_element?(
             view,
             "#set-passage-choice option[value='#{c.id}']",
             "2 → 3 · Xote miúdo → Despedida"
           )

    view |> element("#set-track-#{c.id} button[phx-click=connect_pair]") |> render_click()
    assert has_element?(view, "#set-passage-map", "1 de 2 automáticas")
    assert has_element?(view, "#set-track-#{c.id}", "sai perto do fim")
    assert has_element?(view, "#set-track-#{c.id} select[data-passage-target]")
    assert has_element?(view, "#set-track-#{b.id} button[data-passage-target]")
  end

  test "the running order groups the actual tracks and locates the two links and the trio ending",
       %{conn: conn} do
    {:ok, set} = Sets.create("Baile em trios")

    [a, b, c, d] =
      for {title, bpm} <- [{"Xote", 92.0}, {"Baião", 112.0}, {"Despedida", 96.0}, {"Bis", 99.0}],
          do:
            track_with("8A", bpm,
              tag_title: title,
              duration_ms: 120_000,
              sacred_ending: title == "Despedida"
            )

    {:ok, _} = Sets.append_quiet(set, a)
    {:ok, _} = Sets.append_quiet(set, b, nil, %{"enabled" => true, "type" => "crossfade"})
    {:ok, _} = Sets.append_quiet(set, c, nil, %{"enabled" => true, "type" => "cut"})
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")

    assert has_element?(view, "#set-track-#{a.id} h3", "Trio 1")
    assert has_element?(view, "#set-trio-1", "Acelera e volta")
    assert has_element?(view, "#set-passage-#{b.id}[aria-expanded=false]", "Crossfade")
    refute has_element?(view, "#set-track-#{b.id} select")
    open_passage(view, b)
    assert has_element?(view, "#set-track-#{b.id} option[value=crossfade][selected]")
    assert has_element?(view, "[data-passage-controls='#{b.id}']", "mesmo tom")
    refute has_element?(view, "[data-passage-controls='#{c.id}']", "mesmo tom")
    # The open passage draws both recordings around the moment one gives way to the other.
    assert has_element?(view, "#set-seam-#{b.id} canvas[data-src^='/audio/#{a.id}/waveform']")
    assert has_element?(view, "#set-seam-#{b.id} canvas[data-src^='/audio/#{b.id}/waveform']")
    assert has_element?(view, "#set-seam-#{b.id} button[data-seam-play=out]", "Ouvir a saída")
    # The picker names the passage. A guessed exit still says so.
    refute has_element?(view, "#set-passage-#{b.id}", "Crossfade")
    assert has_element?(view, "[data-passage-controls='#{b.id}']", "sai perto do fim")
    open_passage(view, c)
    assert has_element?(view, "#set-passage-#{b.id}", "Crossfade")
    refute has_element?(view, "#set-track-#{b.id} select")
    refute has_element?(view, "#set-seam-#{b.id}")
    assert has_element?(view, "#set-track-#{c.id} option[value=cut][selected]")
    assert has_element?(view, "#set-track-#{c.id}", "Fim do set")

    {:ok, _} = Sets.append(set, d)
    refute has_element?(view, "#set-track-#{c.id}", "Fim do set")
    assert has_element?(view, "#set-track-#{d.id} h3", "Trio 2")
    assert has_element?(view, "[data-route-group='2'] [data-trio-heading]", "Trio 2")
    assert has_element?(view, "[data-route-group='2'] #set-index-row-#{d.id}")
    assert has_element?(view, "[data-passage-controls='#{d.id}']", "Em sequência")

    view |> element("#set-connect-#{d.id}") |> render_click()
    # Connecting opens the passage: the waves carry both moments and Respiro is a button.
    breather = "#set-track-#{d.id} button[phx-click=toggle_breather]"
    assert has_element?(view, breather <> "[aria-pressed=true]")
    {:ok, _} = Sets.set_breather(set, d, false)
    assert has_element?(view, breather <> "[aria-pressed=false]")
    assert has_element?(view, "#set-seam-#{d.id} button[data-seam-play=in]", "0:00")
    refute has_element?(view, "[data-passage-controls='#{d.id}']", "toca até o fim")
    open_passage(view, d)
    assert has_element?(view, "[data-passage-controls='#{d.id}']", "toca até o fim")
    refute has_element?(view, "[data-passage-controls='#{d.id}']", "entra 0:00")
    open_passage(view, d)
    exit = "#set-track-#{d.id} button[aria-label='Tocar até o fim em sequência']"
    view |> element(exit) |> render_click()
    view |> element("button[phx-click=connect_all]") |> render_click()
    assert has_element?(view, "[data-passage-controls='#{d.id}']", "a próxima entra após o fim")
    open_passage(view, b)
    assert has_element?(view, "#set-track-#{b.id} option[value=crossfade][selected]")
    open_passage(view, c)
    assert has_element?(view, "#set-track-#{c.id} option[value=cut][selected]")
  end

  @tag :tmp_dir
  test "the set tools queue lyric transcription for the set's recordings", %{
    conn: conn,
    tmp_dir: root
  } do
    {:ok, set} = Sets.create("Baile com letra")
    track = track_with("8A", 100.0, rel_path: "cantada.mp3", tag_title: "Cantada")
    File.write!(Path.join(root, track.rel_path), "fixture")
    {:ok, _} = Sets.append_quiet(set, track)
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")

    html = view |> element("button[phx-click=transcribe_lyrics]") |> render_click()

    assert html =~ "1 faixa(s) do set na fila de letras"
    assert :running = Beatgrid.VocalReview.status(track)
  end

  @tag :tmp_dir
  test "the set tools say when a recording could not be queued for lyrics", %{
    conn: conn,
    tmp_dir: root
  } do
    {:ok, set} = Sets.create("Baile sem fila")
    track = track_with("8A", 100.0, rel_path: "cantada.mp3", tag_title: "Cantada")
    File.write!(Path.join(root, track.rel_path), "fixture")
    {:ok, _} = Sets.append_quiet(set, track)
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")

    Mimic.stub(Beatgrid.Workers.VocalReviewWorker, :enqueue, fn _ -> {:error, :refused} end)
    Mimic.allow(Beatgrid.Workers.VocalReviewWorker, self(), view.pid)

    html = view |> element("button[phx-click=transcribe_lyrics]") |> render_click()

    assert html =~ "1 faixa(s) não entraram na fila de letras"
    refute html =~ "já têm letra transcrita"
  end

  test "a delayed play-through choice cannot disconnect a different predecessor", %{conn: conn} do
    tracks = for i <- 1..4, do: track_with("8A", 110.0, tag_title: "Faixa #{i}")
    [_, _, outgoing, incoming] = tracks
    {:ok, set} = Sets.create_filled("Ensaio", tracks)
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    open_passage(view, incoming)
    button = "#set-track-#{incoming.id} button[phx-click=disconnect_pair]"
    assert has_element?(view, "#{button}[phx-value-previous='#{outgoing.id}']")

    {:ok, _} = Sets.move_to_position(set, outgoing.id, 1)

    render_click(view, "disconnect_pair", %{
      "set_id" => set.id,
      "track" => incoming.id,
      "previous" => outgoing.id
    })

    assert render(view) =~ "A ordem mudou"
    assert has_element?(view, "#set-transition-type-#{incoming.id}")
  end

  test "the DJ can review either onset of the resolved vocal cut without taking the player", %{
    conn: conn
  } do
    cue = fn ms ->
      [%{"ms" => ms, "type" => "vocal", "label" => "Meu xodó", "source" => "manual"}]
    end

    a = insert(:track, duration_ms: 20_000, cue_points: cue.(17_250))
    b = insert(:track, duration_ms: 20_000, cue_points: cue.(625))
    {:ok, set} = Sets.create_filled("Xote", [a, b])
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    pair = "[data-passage-controls='#{b.id}']"
    assert has_element?(view, pair, "Meu xodó")
    assert has_element?(view, "#{pair} button[data-side=out]", "Saída 0:17,250")
    assert has_element?(view, "#{pair} button[data-side=in]", "Entrada 0:00,625")
    token = Ecto.UUID.generate()

    request = %{
      "set_id" => set.id,
      "previous" => a.id,
      "track" => b.id,
      "side" => "out",
      "start" => "cue",
      "token" => token
    }

    render_click(view, "review_vocal_cue", %{request | "previous" => b.id})
    assert_push_event(view, "vocal-preview", %{token: ^token, state: "unavailable"})
    Mox.set_mox_global()
    parent = self()
    decoder = Beatgrid.Audio.MixCutterMock

    Mox.expect(decoder, :preview_pcm, fn _path, 17_250, 2_750 -> {:ok, <<1, 0, 2, 0>>} end)
    render_click(view, "review_vocal_cue", request)
    render_async(view)
    assert_push_event(view, "vocal-preview", %{token: ^token, state: "ready", pcm: "AQACAA=="})

    pending = Ecto.UUID.generate()

    Mox.expect(decoder, :preview_pcm, fn _path, 625, 4_000 ->
      send(parent, {:decoding_preview, self()})
      Process.sleep(:infinity)
    end)

    render_click(view, "review_vocal_cue", %{request | "token" => pending, "side" => "in"})
    assert_receive {:decoding_preview, task}, 1_000
    monitor = Process.monitor(task)
    Beatgrid.Playback.activate_quiet_mode()

    try do
      assert_push_event(view, "vocal-preview", %{token: ^pending, state: "show"})
      assert_receive {:DOWN, ^monitor, :process, ^task, _}, 1_000
    after
      Beatgrid.Playback.deactivate_quiet_mode()
    end

    Mox.verify!()
    assert Beatgrid.Playback.now_playing().track_id == nil

    Beatgrid.Playback.set_now_playing(%{track_id: a.id, set_id: set.id})
    render_click(view, "review_vocal_cue", request)
    assert_push_event(view, "vocal-preview", %{token: ^token, state: "show"})
    assert Beatgrid.Playback.now_playing() == %{track_id: a.id, set_id: set.id}

    Beatgrid.Playback.release_now_playing()
    {:ok, _} = Tracks.update(b, %{cue_points: []})
    Beatgrid.Playback.broadcast_markers_changed(b.id)
    refute has_element?(view, pair, "Meu xodó")
    refute has_element?(view, "#{pair} button[data-side]")
  end

  test "a blend over two sung stretches warns on its transition, with the lines on demand", %{
    conn: conn
  } do
    outro = [%{"ms" => 150_000, "type" => "outro", "source" => "auto"}]

    [a, b, c] =
      for title <- ~w(Sai Entra Muda),
          do: track_with("8A", 120.0, tag_title: title, duration_ms: 200_000, cue_points: outro)

    lyrics = fn track, lines ->
      Repo.insert!(%Beatgrid.Library.TrackLyrics{
        track_id: track.id,
        sha256: "x",
        file: %{},
        lines: lines
      })
    end

    lyrics.(a, [%{"ms" => 151_000, "end_ms" => 157_000, "label" => "Adeus, meu bem"}])

    lyrics.(b, [
      %{"ms" => 1_000, "end_ms" => 9_000, "label" => "Cheguei agora"},
      %{"ms" => 150_500, "end_ms" => 156_000, "label" => "Até mais"}
    ])

    {:ok, set} = Sets.create_filled("Vozes", [a, b, c])
    {:ok, _} = Sets.connect(set, b, %{"type" => "crossfade", "breather" => false})
    {:ok, _} = Sets.connect(set, c, %{"type" => "fade", "breather" => false})
    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}")

    clash = "#set-voices-#{b.id}[data-voice-clash=clash]"
    assert has_element?(view, "#{clash} summary", "vozes se cruzam 0:06")
    assert has_element?(view, "#{clash} li", "2:31")
    assert has_element?(view, "#{clash} li", "«Adeus, meu bem»")
    assert has_element?(view, "#{clash} li", "«Cheguei agora»")

    # The third record was never transcribed and the second sings into its fade.
    assert has_element?(view, "#set-voices-#{c.id}[data-voice-clash=unknown]", "vozes sem letra")

    # A cut plays one record at a time: nothing to warn about.
    {:ok, _} = Sets.connect(set, b, %{"type" => "cut", "breather" => false})
    refute has_element?(view, "#set-voices-#{b.id}")
  end

  test "the editor displays the booth time for a protected ending with no outro cue", %{
    conn: conn
  } do
    a = track_with("8A", 112.0, sacred_ending: true, duration_ms: 200_000, cue_points: [])
    b = track_with("8A", 113.0, cue_points: [])
    {:ok, set} = Sets.create_filled("Fim de baile", [a, b])
    {:ok, _view, html} = live(conn, ~p"/set/#{set.id}")
    assert html =~ "toca até o fim"
    refute html =~ "sai perto do fim"
  end

  test "a proposed recording waits for the chosen set, then appends at the end and opens the same set in the booth",
       %{conn: conn} do
    original = track_with("8A", 112.0, tag_title: "Asa Branca", rel_path: "Forró/original.mp3")
    proposed = track_with("8A", 114.0, tag_title: "Asa Branca", rel_path: "Forró/ao-vivo.mp3")
    {:ok, first} = Sets.create_filled("Primeiro baile", [original])
    {:ok, second} = Sets.create_filled("Segundo baile", [original])

    {:ok, view, html} = live(conn, ~p"/set?track_id=#{proposed.id}")
    assert has_element?(view, "#set-proposed-track", "Forró/ao-vivo.mp3")

    assert has_element?(
             view,
             "#set-proposed-track a[href='/track/#{proposed.id}']",
             "Voltar à ficha"
           )

    assert length(Regex.scan(~r/phx-click="new_set"/, html)) == 1
    assert has_element?(view, "aside #set-create", "Novo set")
    assert has_element?(view, "#compact-set-id option[selected]", "Escolha um set")
    refute has_element?(view, "#set-add-proposed-track")
    refute has_element?(view, "#set-name")
    assert Enum.map(Sets.tracks(second), & &1.id) == [original.id]

    view |> element("aside a[href='/set/#{second.id}?track_id=#{proposed.id}']") |> render_click()
    assert_patch(view, ~p"/set/#{second.id}?track_id=#{proposed.id}")
    assert has_element?(view, "#set-proposed-track", "Segundo baile")

    assert has_element?(
             view,
             "#set-proposed-track a[href='/track/#{proposed.id}?set_id=#{second.id}']",
             "Voltar à ficha"
           )

    assert has_element?(
             view,
             "#set-add-proposed-track[phx-click=append][phx-value-track='#{proposed.id}']"
           )

    assert Enum.map(Sets.tracks(second), & &1.id) == [original.id]

    view |> element("#set-add-proposed-track") |> render_click()
    assert_patch(view, ~p"/set/#{second.id}")
    refute has_element?(view, "#set-proposed-track")
    assert Enum.map(Sets.tracks(second), & &1.id) == [original.id, proposed.id]
    assert Enum.map(Sets.tracks(first), & &1.id) == [original.id]
    assert has_element?(view, "a[href='/track/#{proposed.id}?set_id=#{second.id}']", "Asa Branca")

    view
    |> element("button[phx-click=move][phx-value-track='#{proposed.id}'][phx-value-dir=top]")
    |> render_click()

    assert Enum.map(Sets.tracks(second), & &1.id) == [proposed.id, original.id]
    assert has_element?(view, "a[href='/discotecagem?set=#{second.id}']", "Abrir na cabine")
  end

  test "homonymous recordings retain their exact path in order, catalogue and candidates", %{
    conn: conn
  } do
    live_version =
      track_with("8A", 112.0,
        tag_title: "Asa Branca",
        tag_artist: "Luiz",
        rel_path: "Forró/Asa Branca - ao vivo.mp3"
      )

    studio_version =
      track_with("8A", 113.0,
        tag_title: "Asa Branca",
        tag_artist: "Luiz",
        rel_path: "Forró/Asa Branca - estúdio.mp3"
      )

    other_artist =
      track_with("8A", 114.0,
        tag_title: "Asa Branca",
        tag_artist: "Maria",
        rel_path: "Forró/Maria.mp3"
      )

    {:ok, set} = Sets.create_filled("Baile", [live_version])
    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}")

    assert has_element?(
             view,
             "#set-track-#{live_version.id} .recording-path",
             live_version.rel_path
           )

    open_panel(view, "candidates")

    assert has_element?(
             view,
             "#set-candidate-#{studio_version.id} .recording-path",
             studio_version.rel_path
           )

    refute has_element?(view, "#set-candidate-#{other_artist.id} .recording-path")

    open_panel(view, "search")
    view |> form("#track-search", %{q: "Asa Branca"}) |> render_change()

    for recording <- [live_version, studio_version] do
      assert has_element?(view, "#set-search-#{recording.id} .recording-path", recording.rel_path)
      assert has_element?(view, "#set-search-#{recording.id} a", "Asa Branca")
    end

    refute has_element?(view, "#set-search-#{other_artist.id} .recording-path")

    assert has_element?(
             view,
             "#set-search-#{studio_version.id} button[aria-label*='#{studio_version.rel_path}']"
           )

    view |> element("#set-search-#{studio_version.id} button[phx-click=append]") |> render_click()

    assert has_element?(
             view,
             "#set-track-#{studio_version.id} .recording-path",
             studio_version.rel_path
           )

    assert Enum.map(Sets.tracks(set), & &1.id) == [live_version.id, studio_version.id]
  end

  test "positions stay contiguous after a membership hole and update from another tab", %{
    conn: conn
  } do
    first = track_with("8A", 112.0, tag_title: "Primeira")
    removed = track_with("8A", 113.0, tag_title: "Saiu")
    last = track_with("8A", 114.0, tag_title: "Última")
    {:ok, set} = Sets.create_filled("Baile", [first, removed, last])
    {:ok, _} = Tracks.delete(removed)

    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}")

    assert has_element?(
             view,
             "#set-track-#{first.id}[data-position='1'] button[phx-value-dir=top][disabled]"
           )

    assert has_element?(
             view,
             "#set-track-#{last.id}[data-position='2'] button[phx-value-dir=bottom][disabled]"
           )

    refute has_element?(view, "#set-track-#{last.id} button[phx-value-dir=top][disabled]")

    open_panel(view, "search")
    view |> form("#track-search", %{q: "Última"}) |> render_change()
    :ok = Sets.move(set, last, :top)

    assert has_element?(
             view,
             "#set-track-#{last.id}[data-position='1'] button[phx-value-dir=top][disabled]"
           )

    assert has_element?(
             view,
             "#set-track-#{first.id}[data-position='2'] button[phx-value-dir=bottom][disabled]"
           )

    assert has_element?(view, "#track-search-input[value='Última']")

    view |> element("#set-track-#{first.id} button[phx-value-dir=top]") |> render_click()
    assert has_element?(view, "#set-track-#{first.id}[data-position='1']")
    assert has_element?(view, "#set-track-#{last.id}[data-position='2']")
    assert Enum.map(Sets.tracks(set), & &1.id) == [first.id, last.id]
    assert has_element?(view, "a[href='/discotecagem?set=#{set.id}']", "Abrir na cabine")
  end

  test "delayed order controls cannot alter a different set after selection changes", %{
    conn: conn
  } do
    first = track_with("8A", 112.0, tag_title: "Primeira")
    last = track_with("8A", 113.0, tag_title: "Última")
    extra = track_with("8A", 114.0, tag_title: "Outra")
    {:ok, before} = Sets.create_filled("Antes", [first, last])
    {:ok, current} = Sets.create_filled("Agora", [first, last])
    {:ok, view, _html} = live(conn, ~p"/set/#{before.id}")
    view |> element("aside a[href='/set/#{current.id}']") |> render_click()
    assert_patch(view, ~p"/set/#{current.id}")

    render_click(view, "append", %{"set_id" => before.id, "track" => extra.id})
    render_click(view, "move", %{"set_id" => before.id, "track" => last.id, "dir" => "top"})
    render_click(view, "remove", %{"set_id" => before.id, "track" => first.id})
    assert Enum.map(Sets.tracks(current), & &1.id) == [first.id, last.id]
    assert Enum.map(Sets.tracks(before), & &1.id) == [first.id, last.id]

    # An old subscription must not replace the active editor's queue either.
    :ok = Sets.move(before, last, :top)
    assert has_element?(view, "#set-track-#{first.id}[data-position='1']")
    assert has_element?(view, "#set-track-#{last.id}[data-position='2']")
  end

  test "new set remains reachable through the collapsed set picker", %{conn: conn} do
    track = track_with("8A", 112.0, tag_title: "Proposta")
    {:ok, view, _html} = live(conn, ~p"/set?track_id=#{track.id}")
    view |> element("button[aria-label='Recolher lista de sets']") |> render_click()
    assert has_element?(view, "#set-create[hidden]")
    view |> element("button[aria-label='Mostrar lista de sets']") |> render_click()
    assert has_element?(view, "aside #set-create", "Novo set")
    assert has_element?(view, "#set-proposed-track", "Proposta")
  end

  test "creating a new set keeps the proposed recording until explicit insertion", %{conn: conn} do
    track = track_with("8A", 112.0, tag_title: "Proposta")
    {:ok, view, _html} = live(conn, ~p"/set?track_id=#{track.id}")
    assert has_element?(view, "#set-proposed-track", "Proposta")
    assert Sets.list() == []

    new_set(view)
    [created] = Sets.list()
    assert_patch(view, ~p"/set/#{created.id}?track_id=#{track.id}")
    assert Sets.tracks(created) == []
    assert has_element?(view, "#set-add-proposed-track")

    {:ok, reopened, _html} = live(conn, ~p"/set/#{created.id}?track_id=#{track.id}")
    reopened |> element("#set-add-proposed-track") |> render_click()
    assert_patch(reopened, ~p"/set/#{created.id}")
    assert Enum.map(Sets.tracks(created), & &1.id) == [track.id]
  end

  test "an existing member is identified and the proposed recording follows another selected set",
       %{conn: conn} do
    track = track_with("8A", 112.0, tag_title: "Já aqui")
    {:ok, member_set} = Sets.create_filled("Com ela", [track])
    {:ok, other_set} = Sets.create("Sem ela")

    {:ok, view, _html} = live(conn, ~p"/set/#{member_set.id}?track_id=#{track.id}")
    assert has_element?(view, "#set-proposed-track", "A faixa já está neste set")
    refute has_element?(view, "#set-add-proposed-track")
    assert length(Sets.tracks(member_set)) == 1

    view |> form("#compact-set-picker", set_id: other_set.id) |> render_change()
    assert_patch(view, ~p"/set/#{other_set.id}?track_id=#{track.id}")
    assert has_element?(view, "#set-add-proposed-track")
    assert Sets.tracks(other_set) == []
  end

  test "a deleted destination returns to the chooser with the exact proposed recording", %{
    conn: conn
  } do
    track = track_with("8A", 112.0, tag_title: "Proposta")
    {:ok, deleted} = Sets.create("Set removido")
    {:ok, remaining} = Sets.create("Outro baile")
    {:ok, view, _html} = live(conn, ~p"/set/#{deleted.id}?track_id=#{track.id}")

    Repo.delete!(deleted)
    view |> element("#set-add-proposed-track") |> render_click()
    assert_patch(view, ~p"/set?track_id=#{track.id}")
    assert has_element?(view, "#set-proposed-track", "Proposta")
    refute has_element?(view, "#set-add-proposed-track")
    assert has_element?(view, "aside a[href='/set/#{remaining.id}?track_id=#{track.id}']")
    assert Sets.tracks(remaining) == []
  end

  test "an externally deleted set remounts the chooser without losing the proposal", %{conn: conn} do
    track = track_with("8A", 112.0, tag_title: "Proposta externa")
    {:ok, deleted} = Sets.create("Set removido")
    {:ok, remaining} = Sets.create("Outro baile")
    {:ok, view, _html} = live(conn, ~p"/set/#{deleted.id}?track_id=#{track.id}")

    Process.flag(:trap_exit, true)
    {:ok, _} = Sets.delete(deleted)
    flash = assert_redirect(view, ~p"/set?track_id=#{track.id}")
    assert flash["error"] =~ "Esse set já foi excluído"

    {:ok, reopened, _html} = live(conn, ~p"/set?track_id=#{track.id}")
    assert has_element?(reopened, "#set-proposed-track", "Proposta externa")
    refute has_element?(reopened, "#set-add-proposed-track")
    assert Sets.tracks(remaining) == []
  end

  test "invalid or unavailable proposed recordings never enter a set", %{conn: conn} do
    missing = track_with("8A", 112.0, integrity_status: :missing_file)
    unreadable = track_with("8A", 112.0, quality_issues: [:corrupt])
    {:ok, set} = Sets.create("Baile")

    for id <- ["invalid", Ecto.UUID.generate(), missing.id, unreadable.id] do
      {:ok, view, _html} = live(conn, ~p"/set/#{set.id}?track_id=#{id}")
      refute has_element?(view, "#set-add-proposed-track")
      assert has_element?(view, "#flash-error", "Faixa indisponível")
    end

    assert Sets.tracks(set) == []
  end

  test "the proposed recording is revalidated when the user adds it", %{conn: conn} do
    track = track_with("8A", 112.0, tag_title: "Sumiu")
    {:ok, set} = Sets.create("Baile")
    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}?track_id=#{track.id}")
    {:ok, _} = Tracks.update(track, %{integrity_status: :missing_file})

    view |> element("#set-add-proposed-track") |> render_click()
    assert_patch(view, ~p"/set/#{set.id}")
    assert has_element?(view, "#flash-error", "Faixa indisponível")
    assert Sets.tracks(set) == []
  end

  @tag :tmp_dir
  test "build a set from search, append, play affordance, then export to M3U", %{
    conn: conn,
    tmp_dir: root
  } do
    seed =
      track_with("8A", 120.0,
        tag_title: "Seed",
        tag_artist: "A",
        norm_title: "seed",
        norm_artist: "a"
      )

    nextt = track_with("8A", 120.5, tag_title: "Nexto", tag_artist: "B")

    {:ok, view, _html} = live(conn, ~p"/set")
    new_set(view)
    append_from_search(view, "Seed", seed)

    # search box stays visible and its detail link retains the set context.
    assert has_element?(view, "#track-search")
    [set] = Sets.list()
    assert has_element?(view, "#search-results a[href='/track/#{seed.id}?set_id=#{set.id}']")
    # play buttons target the global player, not a local one
    assert render(view) =~ ~s(id="player-audio")
    refute render(view) =~ ~s(id="set-player")

    # the harmonic candidate must show up in the candidates panel
    open_panel(view, "candidates")
    assert has_element?(view, "a[href='/track/#{nextt.id}?set_id=#{set.id}']", "Nexto")

    html =
      view |> element("button[phx-click=append][phx-value-track='#{nextt.id}']") |> render_click()

    assert html =~ "Seed"
    assert html =~ "Nexto"

    [set] = Sets.list()
    assert Enum.map(Sets.tracks(set), & &1.tag_title) == ["Seed", "Nexto"]

    export_html = view |> element("button[phx-click=export]") |> render_click()
    assert export_html =~ "exportado"
    assert File.exists?(Path.join([root, "_Sets", "Novo set.m3u"]))
  end

  @tag :tmp_dir
  test "export explains how to open a playlist with a multiline local path", %{conn: conn} do
    track = insert(:track, rel_path: "MPB/Baião\nao vivo.mp3")
    {:ok, set} = Sets.create_filled("Baile", [track])
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    view |> element("button[phx-click=export]") |> render_click()
    assert has_element?(view, "[role=status]", "quebra de linha")
    assert has_element?(view, "[role=status]", "VLC")
  end

  @tag :tmp_dir
  test "a set holding a track that left the library wears a warning badge in the list", %{
    conn: conn
  } do
    {:ok, sick} = Sets.create("Festa do interior")
    gone = insert(:track, status: :quarantined, tag_title: "Sumida")
    {:ok, _} = Sets.append(sick, gone)

    {:ok, view, html} = live(conn, ~p"/set")

    assert has_element?(view, "#set-choice-#{sick.id} [data-set-pending=blocking]", "1")
    assert html =~ "não vão tocar"
  end

  test "choosing a target style anchors the set", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/set")
    new_set(view)

    view |> form("#target-style") |> render_change(%{style: "forro_roots"})

    [set] = Sets.list()
    assert set.target_style == "forro_roots"
  end

  test "another editor follows the saved target style and reranks its open suggestions", %{
    conn: conn
  } do
    roots = track_with("8A", 112.0, tag_title: "Raiz", genre_folder: "forro_roots")
    mpb = track_with("8A", 112.0, tag_title: "Voz", genre_folder: "mpb")
    {:ok, set} = Sets.create("Baile")
    {:ok, set} = Sets.set_target_style(set, "mpb")
    {:ok, first, _} = live(conn, ~p"/set/#{set.id}")
    {:ok, second, _} = live(conn, ~p"/set/#{set.id}")
    open_panel(second, "candidates")
    assert has_element?(second, "#set-candidate-#{mpb.id}:first-child")

    first |> form("#target-style") |> render_change(%{style: "forro_roots"})

    assert has_element?(second, "#target-style option[value='forro_roots'][selected]")
    assert has_element?(second, "#set-candidate-#{roots.id}:first-child")
    first |> form("#target-style") |> render_change(%{style: ""})
    assert has_element?(second, "#target-style option[value=''][selected]")
  end

  test "an invalid rename keeps the editor open and a subsequent valid name saves", %{conn: conn} do
    {:ok, set} = Sets.create("Original")
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")

    for invalid <- ["", String.duplicate("a", 256)] do
      view |> form("#set-name", %{name: invalid}) |> render_change()
      assert Sets.get(set.id).name == "Original"
      assert has_element?(view, "#set-name [aria-invalid=true]")
    end

    view |> form("#set-name", %{name: "Baile de sexta"}) |> render_submit()
    assert Sets.get(set.id).name == "Baile de sexta"
    refute has_element?(view, "#set-name [aria-invalid=true]")
  end

  test "duplicating a stale set before the deletion notification returns to the remaining set", %{
    conn: conn
  } do
    {:ok, other} = Sets.create("Outro baile")
    {:ok, set} = Sets.create("Removido")
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    Repo.delete!(set)

    view |> element("button[phx-click=duplicate_set]") |> render_click()
    assert_patch(view, ~p"/set/#{other.id}")
    assert has_element?(view, "#set-name input[value='Outro baile']")
    assert render(view) =~ "Esse set já foi excluído."
    assert [remaining] = Sets.list()
    assert remaining.id == other.id
  end

  test "stale name, style and delete controls recover even before deletion notifications", %{
    conn: conn
  } do
    {:ok, remaining} = Sets.create("Outro baile")

    for action <- [:rename, :style, :delete] do
      {:ok, gone} = Sets.create("Baile antigo")
      {:ok, view, _} = live(conn, ~p"/set/#{gone.id}")
      Repo.delete!(gone)

      case action do
        :rename -> view |> form("#set-name", %{name: "Novo nome"}) |> render_submit()
        :style -> view |> form("#target-style") |> render_change(%{style: "forro_roots"})
        :delete -> view |> element("button[phx-click=delete_set]") |> render_click()
      end

      assert_patch(view, ~p"/set/#{remaining.id}")
      assert has_element?(view, "#set-name input[value='Outro baile']")
      assert render(view) =~ "Esse set já foi excluído."
    end
  end

  test "an async plan finishing after the editor was cleared cannot reload the deleted set" do
    {:ok, set} = Sets.create("Fim do baile")

    socket =
      Phoenix.Component.assign(%Phoenix.LiveView.Socket{},
        set: nil,
        planning_sets: MapSet.new([set.id])
      )

    assert {:noreply, finished} =
             BeatgridWeb.RecSetLive.handle_async(
               {:plan, set.id, "planejado"},
               {:ok, {:ok, set}},
               socket
             )

    assert is_nil(finished.assigns.set)
    assert Enum.empty?(finished.assigns.planning_sets)
  end

  @tag :tmp_dir
  test "filling a section appends tracks tagged with the role", %{conn: conn} do
    track_with("8A", 120.0, tag_title: "P1")
    track_with("8A", 120.5, tag_title: "P2")
    track_with("8A", 121.0, tag_title: "P3")

    {:ok, view, _html} = live(conn, ~p"/set")
    new_set(view)
    open_panel(view, "fill")

    view |> form("#section-fill") |> render_submit(%{role: "pico", count: "2"})

    [set] = Sets.list()
    assert [%{role: "pico"}, %{role: "pico"}] = Sets.entries(set)
    # the section label is shown in the list
    assert render(view) =~ "Pico"
  end

  @tag :tmp_dir
  test "replacing a set with no matching candidates keeps its sequence and transitions", %{
    conn: conn
  } do
    first = track_with("8A", 120.0, tag_title: "Opening")
    last = track_with("9A", 122.0, tag_title: "Closing")
    {:ok, set} = Sets.create_filled("Baile", [first, last])
    {:ok, _} = Sets.connect(set, last, %{"type" => "echo"})
    before = Sets.entries(set)
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")

    open_panel(view, "plan")
    view |> form("#plan-set-form") |> render_submit(%{fill_mode: "replace", bpm_min: "220"})
    html = render_async(view)

    assert Sets.entries(set) == before
    assert html =~ "Nenhuma faixa atende aos critérios"
  end

  @tag :tmp_dir
  @tag :capture_log
  test "a plan that crashes tells the DJ what to do, never the exception", %{conn: conn} do
    {:ok, set} = Sets.create_filled("Baile", [track_with("8A", 120.0, tag_title: "Abre")])
    before = Sets.entries(set)
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")

    # Postgres refuses a NUL byte in text, so the plan dies on its first read.
    render_hook(view, "plan_set", %{"set_id" => set.id, "allow_styles" => [<<0>>]})
    render_async(view)

    assert has_element?(view, "#flash-error", "O plano falhou. O set ficou como estava.")
    refute render(view) =~ "Ecto."
    assert Sets.entries(set) == before
  end

  @tag :tmp_dir
  test "a plan or a remix over a finished set can be undone, and Enter never replaces it", %{
    conn: conn
  } do
    seated = for n <- 1..3, do: track_with("8A", 118.0 + n, tag_title: "Baile #{n}")
    for n <- 4..8, do: track_with("8A", 118.0 + n, tag_title: "Acervo #{n}")
    {:ok, set} = Sets.create_filled("Baile", seated)
    {:ok, _} = Sets.connect(set, List.last(seated), %{"type" => "echo"})
    before = Sets.entries(set)
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    open_panel(view, "plan")

    # A browser submits Enter with the first button of the form.
    assert view
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("#plan-set-form button[name=fill_mode]")
           |> LazyHTML.attribute("value") == ["append", "replace"]

    plan = fn mode ->
      view
      |> form("#plan-set-form", %{mode: "tracks", track_count: "4"})
      |> render_submit(%{fill_mode: mode})
    end

    remix = fn -> view |> element("button[phx-click=remix]") |> render_click() end

    for {edit, notice} <- [
          {fn -> plan.("replace") end, "O plano substituiu as faixas do set."},
          {fn -> plan.("append") end, "O plano adicionou faixas ao set."},
          {remix, "O remix refez a ordem e as passagens."}
        ] do
      edit.()
      render_async(view, 10_000)
      refute Sets.entries(set) == before
      assert has_element?(view, "#set-removed", notice)

      view |> element("#set-undo-remove", "Desfazer") |> render_click()
      assert Sets.entries(set) == before
      refute has_element?(view, "#set-removed")
    end
  end

  @tag :tmp_dir
  test "Planejar set builds a full arc-shaped, connected set", %{conn: conn} do
    for i <- 0..14, do: track_with("8A", 118.0 + i, tag_title: "T#{i}")

    {:ok, view, _html} = live(conn, ~p"/set")
    new_set(view)
    open_panel(view, "plan")
    assert has_element?(view, "#plan-set-form select[name='style_tier[forro_roots]'].h-8")

    view
    |> form("#plan-set-form")
    |> render_submit(%{mode: "tracks", track_count: "10", preset: "custom"})

    render_async(view, 2_000)

    [set] = Sets.list()
    entries = Sets.entries(set)
    assert length(entries) == 10
    assert has_element?(view, "#set-trio-1", "Intenção")
    assert has_element?(view, "#set-trio-1", "Nas faixas")
    refute has_element?(view, "#set-trio-4", "Intenção")
    assert [%{role: "abertura"} | _] = entries
    assert %{role: "queda"} = List.last(entries)
    assert Enum.all?(entries, &(&1.role in ~w(abertura pico respiro queda)))
    assert Enum.all?(tl(entries), &(&1.transition && &1.transition["enabled"]))
  end

  @tag :tmp_dir
  test "the planner accepts long sets above the old 60-track cap", %{conn: conn} do
    for i <- 0..79 do
      track_with("8A", 118.0 + i / 10,
        genre_folder: "forro_roots",
        duration_ms: 180_000,
        tag_title: "Long #{i}"
      )
    end

    {:ok, view, _html} = live(conn, ~p"/set")
    new_set(view)
    html = open_panel(view, "plan")

    refute html =~ ~s(max="60")
    assert html =~ "Forro Roots Marathon"

    view
    |> form("#plan-set-form")
    |> render_submit(%{
      mode: "tracks",
      track_count: "70",
      duration_minutes: "300",
      preset: "forro_roots_marathon"
    })

    render_async(view, 10_000)

    [set] = Sets.list()
    assert length(Sets.entries(set)) == 70
  end

  @tag :tmp_dir
  test "the planner can estimate a five-hour set from track duration", %{conn: conn} do
    for i <- 0..104 do
      track_with("8A", 118.0 + i / 10,
        genre_folder: "forro_roots",
        duration_ms: 180_000,
        tag_title: "Five Hour #{i}"
      )
    end

    {:ok, view, _html} = live(conn, ~p"/set")
    new_set(view)
    open_panel(view, "plan")

    view
    |> form("#plan-set-form")
    |> render_submit(%{
      mode: "duration",
      track_count: "16",
      duration_minutes: "300",
      preset: "forro_roots_marathon"
    })

    # Planning 100 slots is the heaviest async in the suite — wait for it
    # explicitly instead of racing the assert against the task.
    render_async(view, 30_000)

    [set] = Sets.list()
    assert length(Sets.entries(set)) == 100
  end

  @tag :tmp_dir
  test "entries show the MANUAL BPM/key overrides, not the raw soundcharts values", %{conn: conn} do
    {:ok, set} = Sets.create("Corrigido")
    t = track_with("8A", 120.0, tag_title: "Ajustada", bpm_manual: 97.0, camelot_manual: "3B")
    {:ok, _} = Sets.append(set, t)

    {:ok, _view, html} = live(conn, ~p"/set/#{set.id}")

    assert html =~ ">97</span>"
    assert html =~ "3B"
    refute html =~ ">120</span>"
  end

  test "the set page renders the energy/BPM arc chart for a set with 2+ tracks", %{conn: conn} do
    {:ok, set} = Sets.create("Charted")
    t_1 = track_with("8A", 120.0, tag_title: "A")
    t_2 = track_with("9A", 124.0, tag_title: "B")
    {:ok, _} = Sets.append(set, t_1, "pico")
    {:ok, _} = Sets.append(set, t_2, "respiro")

    {:ok, view, html} = live(conn, ~p"/set/#{set.id}")

    assert html =~ "Arco do set"
    assert html =~ "<svg"
    assert html =~ "<polyline"
    assert has_element?(view, "#set-editor-controls")
    assert has_element?(view, "#set-editor-header-#{set.id}.booth-context")
    assert has_element?(view, "#set-arc-chart > .booth-panel")
    assert has_element?(view, "#set-order-toolbar #set-find-track")

    assert has_element?(
             view,
             "#set-track-scroll[role=region] #set-arc-chart summary",
             "Arco do set"
           )

    assert has_element?(view, "#set-list-scroll[role=region]")
    assert has_element?(view, "#set-tools-scroll[role=region]")
    assert has_element?(view, "[data-arc-scale=energy]", "0–100%")
    assert has_element?(view, "[data-arc-scale=bpm]", "120–124 BPM")
  end

  test "the arc marks missing BPM as a gap instead of a measured midpoint", %{conn: conn} do
    {:ok, set} = Sets.create("Partial BPM")
    known = track_with("8A", 120.0, tag_title: "Known")
    unknown = insert(:track, status: :present, tag_title: "Unknown")
    {:ok, _} = Sets.append(set, known)
    {:ok, _} = Sets.append(set, unknown)

    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}")

    assert has_element?(view, "[data-arc-scale=bpm]", "120 BPM")
    assert has_element?(view, "[data-arc-missing-bpm]", "1 sem BPM")
    refute has_element?(view, ~s([aria-label="BPM por faixa"] circle title), "BPM —")
  end

  @tag :tmp_dir
  test "Remixar reorganizes the current set's tracks into the arc", %{conn: conn} do
    {:ok, set} = Sets.create("Remixable")
    a = track_with("8A", 120.0, tag_title: "A")
    b = track_with("9A", 124.0, tag_title: "B")
    c = track_with("8A", 121.0, tag_title: "C")
    Enum.each([a, b, c], &Sets.append(set, &1))

    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}")
    view |> element("button[phx-click=remix]") |> render_click()
    render_async(view, 2_000)

    entries = Sets.entries(set)
    assert [_, _, _] = entries
    # every track got an arc role and the pairs are connected
    assert Enum.all?(entries, &(&1.role in ~w(abertura pico respiro queda)))
    assert Enum.all?(tl(entries), &(&1.transition && &1.transition["enabled"]))
  end

  @tag :tmp_dir
  test "changing the section updates the candidate preview live", %{conn: conn} do
    track_with("8A", 121.0, tag_title: "Pool")
    {:ok, set} = Sets.create("S")
    Sets.append(set, track_with("8A", 120.0, tag_title: "Seed"))

    {:ok, view, _html} = live(conn, ~p"/set")
    open_panel(view, "fill")
    open_panel(view, "candidates")

    view |> form("#section-fill") |> render_change(%{role: "pico", count: "4"})
    assert render(view) =~ "Próxima faixa ideal · Pico"

    view |> form("#section-fill") |> render_change(%{role: "", count: "4"})
    assert render(view) =~ "Próxima faixa ideal · Automático"
  end

  @tag :tmp_dir
  test "search flags tracks already in the set instead of hiding them", %{conn: conn} do
    member = track_with("8A", 120.0, tag_title: "ZZ One", norm_title: "zz one")
    other = track_with("8A", 121.0, tag_title: "ZZ Two", norm_title: "zz two")

    {:ok, set} = Sets.create("S")
    Sets.append(set, member)

    {:ok, view, _html} = live(conn, ~p"/set")
    open_panel(view, "search")
    assert has_element?(view, "#set-search-hint", "Digite parte do título ou do artista")
    assert has_element?(view, "#track-search-input[aria-describedby=set-search-hint]")
    refute has_element?(view, "#set-search-clear")
    view |> form("#track-search", %{q: "zz"}) |> render_change()

    # the in-set track shows up, but flagged and NOT addable…
    refute has_element?(
             view,
             "#search-results button[phx-click=append][phx-value-track='#{member.id}']"
           )

    assert has_element?(view, "#set-search-#{member.id} span.text-ink-muted", "no set")
    assert has_element?(view, "#set-search-#{member.id} .hero-check-mini")
    # …while a non-member is still addable.
    assert has_element?(
             view,
             "#search-results button[phx-click=append][phx-value-track='#{other.id}']"
           )

    view |> form("#track-search", %{q: "no such track"}) |> render_change()
    assert has_element?(view, "#set-search-empty[role=status]", "Nenhuma faixa encontrada.")
    assert has_element?(view, "#track-search-input[aria-describedby=set-search-empty]")
    assert has_element?(view, "#track-search-input[phx-hook*=SetSearchInput]")

    assert has_element?(
             view,
             "#set-search-clear[phx-click*='beatgrid:clear-set-search'][phx-click*='focus']",
             "Limpar"
           )

    refute has_element?(view, "#search-results")

    view |> element("#set-search-clear") |> render_click()
    assert has_element?(view, ~s(#track-search-input[value=""]))
    assert has_element?(view, "#set-search-hint")
    refute has_element?(view, "#set-search-empty")
    refute has_element?(view, "#set-search-clear")

    view |> form("#track-search", %{q: "   "}) |> render_change()
    assert has_element?(view, "#set-search-hint")
    refute has_element?(view, "#set-search-empty")
    refute has_element?(view, "#search-results")
  end

  @tag :tmp_dir
  test "the Critérios modal reads the scoring config from the backend", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/set")
    new_set(view)

    open_panel(view, "console")
    html = view |> element("#open-set-criteria") |> render_click()

    # the energy arc + a style-affinity cell, both sourced from the backend (the
    # per-criterion weights moved to the live "Mesa de mixagem" console)
    assert has_element?(view, "#set-criteria[role=dialog][aria-labelledby=set-criteria-title]")
    assert has_element?(view, "#set-criteria .booth-sheet")
    refute has_element?(view, "#set-criteria.booth-disclosure")
    assert html =~ "Critérios"
    assert html =~ "arco de energia"
    assert html =~ "Pico"
    assert html =~ "Abertura"
    assert html =~ "Forró Roots"
    assert html =~ "Afinidade de estilos"

    assert has_element?(
             view,
             "#set-affinity-scroll[tabindex='0'][role=region][aria-labelledby=set-affinity-heading]"
           )

    assert has_element?(view, "#set-affinity-scroll th[scope=row]", "Forró Roots")
    assert has_element?(view, ~s(#set-affinity-scroll th[scope=col][aria-label="Forró Roots"]))
  end

  # --- mixing console (Task 4: state + events) ---

  test "the opening preview and section fill both honor the console BPM window", %{conn: conn} do
    allowed = track_with("8A", 112.0, tag_title: "Dentro da faixa")
    blocked = track_with("8A", 150.0, tag_title: "Fora da faixa")
    {:ok, set} = Sets.create("Filtrado")
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    open_panel(view, "console")
    open_panel(view, "candidates")
    view |> form("form[phx-change=set_filters]", %{bpm_max: "120"}) |> render_change()

    assert has_element?(view, "button[phx-click=append][phx-value-track='#{allowed.id}']")
    refute has_element?(view, "button[phx-click=append][phx-value-track='#{blocked.id}']")
    open_panel(view, "fill")
    view |> form("#section-fill") |> render_submit(%{role: "pico", count: "2"})
    assert [%{track: %{id: id}, role: "pico"}] = Sets.entries(set)
    assert id == allowed.id
  end

  @tag :tmp_dir
  test "adjusting a weight fader recomputes candidates (order changes)", %{conn: conn} do
    prev = track_with("8A", 120.0, tag_title: "Prev", norm_title: "prev")
    _bpm_match = track_with("11A", 121.0, tag_title: "BpmMatch")
    _key_match = track_with("8A", 150.0, tag_title: "KeyMatch")

    {:ok, view, _html} = live(conn, ~p"/set")
    new_set(view)
    append_from_search(view, "Prev", prev)

    open_panel(view, "candidates")
    before = render(view)
    view |> render_hook("set_weight", %{"dim" => "bpm", "value" => "100"})
    after_html = render(view)
    refute before == after_html
  end

  @tag :tmp_dir
  test "the track order opens the existing catalog search even when the set is empty", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/set")
    new_set(view)
    refute has_element?(view, "#track-search")

    assert has_element?(
             view,
             "#set-find-track[aria-controls=set-panel-search][aria-expanded=false]"
           )

    assert has_element?(view, "#set-panel-search[hidden]")
    refute has_element?(view, "#set-panel-search.booth-context")

    open_panel(view, "search")

    assert has_element?(
             view,
             "#set-panel-toggle-search[aria-expanded=true][aria-controls=set-panel-search]"
           )

    refute has_element?(view, "#track-search-input[phx-mounted]")
    assert has_element?(view, "#set-panel-search.booth-context")
    open_panel(view, "search")

    view |> element("#set-find-track") |> render_click()
    assert has_element?(view, "#track-search-input[phx-mounted]")
    assert has_element?(view, "#set-find-track[phx-click*='focus'][aria-expanded=true]")
    assert has_element?(view, "button[phx-value-panel=search][aria-expanded=true]")
  end

  test "reset_console restores default weights", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/set")
    new_set(view)
    open_panel(view, "console")

    view |> render_hook("set_weight", %{"dim" => "harmony", "value" => "0"})
    view |> element("button[phx-click=toggle_exclude_style][phx-value-key=mpb]") |> render_click()

    assert has_element?(
             view,
             "button[phx-click=toggle_exclude_style][aria-pressed=true] .hero-x-mark-mini"
           )

    html = view |> element("button[phx-click=reset_console]") |> render_click()
    refute has_element?(view, "button[phx-click=toggle_exclude_style][aria-pressed=true]")
    # harmony default fader restored to 30
    assert html =~ ~s(value="30")
  end

  @tag :tmp_dir
  test "toggling lock-key filters the candidate list", %{conn: conn} do
    prev = track_with("8A", 120.0, tag_title: "P2", norm_title: "p2")
    _compat = track_with("8A", 120.0, tag_title: "Compat2")
    _far = track_with("3B", 120.0, tag_title: "Far2")

    {:ok, view, _html} = live(conn, ~p"/set")
    new_set(view)
    append_from_search(view, "P2", prev)

    open_panel(view, "console")
    open_panel(view, "candidates")
    view |> element("button[phx-click=toggle_harmonic]") |> render_click()
    html = render(view)
    assert html =~ "Compat2"
    refute html =~ "Far2"
  end

  @tag :tmp_dir
  test "the console renders faders (with the hook) and composition bars", %{conn: conn} do
    _t = track_with("8A", 120.0, tag_title: "X")
    {:ok, view, _html} = live(conn, ~p"/set")
    new_set(view)
    # "Mesa de mixagem" header is always visible; the faders render once expanded.
    assert render(view) =~ "Mesa de mixagem"
    html = open_panel(view, "console")
    # the colocated ".Fader" hook normalizes to its module-qualified name at render
    assert html =~ ~s(phx-hook="BeatgridWeb.UI.Fader")
    assert html =~ ~s(data-dim="bpm")
  end

  @tag :tmp_dir
  test "the side panels collapse and expand (default collapsed)", %{conn: conn} do
    _t = track_with("8A", 120.0, tag_title: "X")
    {:ok, view, _html} = live(conn, ~p"/set")
    new_set(view)

    # Collapsed by default: the header shows, the faders don't.
    html = render(view)
    assert html =~ "Mesa de mixagem"
    refute html =~ ~s(data-dim="bpm")

    # Expand: the faders render.
    assert open_panel(view, "console") =~ ~s(data-dim="bpm")

    # Collapse again: the faders are hidden, the header stays.
    collapsed = open_panel(view, "console")
    refute collapsed =~ ~s(data-dim="bpm")
    assert collapsed =~ "Mesa de mixagem"
  end

  @tag :tmp_dir
  test "the Sets list can be collapsed and reopened", %{conn: conn} do
    {:ok, set} = Sets.create("Hideable")
    {:ok, view, html} = live(conn, ~p"/set/#{set.id}")
    assert html =~ "Recolher lista de sets"

    collapsed = view |> element("button[phx-click=toggle_sets]") |> render_click()
    assert collapsed =~ "Mostrar lista de sets"
    refute collapsed =~ "Recolher lista de sets"

    reopened = view |> element("button[phx-click=toggle_sets]") |> render_click()
    assert reopened =~ "Recolher lista de sets"
  end

  @tag :tmp_dir
  test "play controls target the global player, not a local one", %{conn: conn} do
    seed =
      track_with("8A", 120.0,
        tag_title: "GlobalPlayerSeed",
        tag_artist: "A",
        norm_title: "globalplayerseed",
        norm_artist: "a"
      )

    {:ok, set} = Sets.create("Test set")
    Sets.append(set, seed)

    {:ok, _view, html} = live(conn, ~p"/set")
    assert html =~ ~s(id="player-audio")
    refute html =~ "set-player"
    assert html =~ "&quot;preview&quot;:false"
  end

  @tag :tmp_dir
  test "/set/:id deep-links a specific set (the player chip target)", %{conn: conn} do
    {:ok, older} = Sets.create("Primeiro")
    {:ok, _newer} = Sets.create("Segundo")

    # /set defaults to the most recent; /set/:id loads the requested one.
    {:ok, _view, html} = live(conn, ~p"/set/#{older.id}")
    assert html =~ ~s(value="Primeiro")
  end

  test "selecting, duplicating and creating a set put the edited set in the address", %{
    conn: conn
  } do
    {:ok, first} = Sets.create("Primeiro")
    {:ok, second} = Sets.create("Segundo")
    {:ok, view, _} = live(conn, ~p"/set/#{first.id}")
    view |> element("aside a[href='/set/#{second.id}']") |> render_click()
    assert_patch(view, ~p"/set/#{second.id}")

    view |> element("button[phx-click=duplicate_set]") |> render_click()
    copy = Enum.find(Sets.list(), &(&1.name == "Segundo (cópia)"))
    assert_patch(view, ~p"/set/#{copy.id}")

    view |> element("#set-create") |> render_click()
    created = Enum.find(Sets.list(), &(&1.name == "Novo set"))
    assert_patch(view, ~p"/set/#{created.id}")
    {:ok, reopened, _} = live(conn, ~p"/set/#{created.id}")
    assert has_element?(reopened, "#set-name input[value='Novo set']")
  end

  @tag :tmp_dir
  test "playing inside a set carries the set_id (set-mode auto-advance)", %{conn: conn} do
    seed =
      track_with("8A", 120.0,
        tag_title: "Seed",
        tag_artist: "A",
        norm_title: "seed",
        norm_artist: "a"
      )

    {:ok, view, _html} = live(conn, ~p"/set")
    new_set(view)
    append_from_search(view, "Seed", seed)

    html = render(view)
    [set] = Sets.list()
    assert has_element?(view, "button", "Ouvir faixas inteiras")
    # the set id flows into the play dispatch (so playback enters set-mode)
    assert html =~ ~s(&quot;set_id&quot;:&quot;#{set.id}&quot;)
  end

  test "full-track playback dispatches the first present member and preserves the other entries",
       %{conn: conn} do
    {:ok, set} = Sets.create("Opening")
    missing = insert(:track, status: :missing, tag_title: "Disco ausente")
    held = insert(:track, status: :quarantined, tag_title: "Disco guardado")
    opener = insert(:track, status: :present, tag_title: "Disco disponível")
    for track <- [missing, held, opener], do: {:ok, _} = Sets.append(set, track)

    {:ok, view, html} = live(conn, ~p"/set/#{set.id}")
    assert has_element?(view, "button[phx-click*='#{opener.id}']", "Ouvir faixas inteiras")
    assert html =~ "Disco ausente"
    assert html =~ "Disco guardado"
  end

  test "a set with only unavailable members explains why full-track playback cannot start", %{
    conn: conn
  } do
    {:ok, set} = Sets.create("Absent")

    for status <- [:missing, :quarantined] do
      {:ok, _} = Sets.append(set, insert(:track, status: status))
    end

    {:ok, view, html} = live(conn, ~p"/set/#{set.id}")
    refute has_element?(view, "button", "Ouvir faixas inteiras")
    assert html =~ "Nenhuma faixa deste set está disponível para ouvir."
  end

  @tag :tmp_dir
  test "highlights the currently-playing track in the set", %{conn: conn} do
    seed =
      track_with("8A", 120.0,
        tag_title: "NowSeed",
        tag_artist: "A",
        norm_title: "nowseed",
        norm_artist: "a"
      )

    {:ok, set} = Sets.create("NowPlaying")
    Sets.append(set, seed)

    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}")
    refute render(view) =~ "now-playing-disc"

    send(view.pid, {:now_playing, %{track_id: seed.id, set_id: set.id}})
    assert render(view) =~ "now-playing-disc"
  end

  @tag :tmp_dir
  test "track names in the set link to the track page", %{conn: conn} do
    seed =
      track_with("8A", 120.0,
        tag_title: "LinkedSeed",
        tag_artist: "A",
        norm_title: "linkedseed",
        norm_artist: "a"
      )

    {:ok, set} = Sets.create("Linked Set")
    Sets.append(set, seed)

    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}")

    assert has_element?(view, "a[href='/track/#{seed.id}?set_id=#{set.id}']", "LinkedSeed")
  end

  @tag :tmp_dir
  test "/set/:id with an unknown id redirects to /set (drops the stale id)", %{conn: conn} do
    {:ok, _} = Sets.create("Existe")

    assert {:error, {:live_redirect, %{to: "/set"}}} =
             live(conn, ~p"/set/00000000-0000-0000-0000-000000000000")
  end

  @tag :tmp_dir
  test "flags a loudness jump between consecutive set tracks", %{conn: conn} do
    quiet =
      track_with("8A", 120.0,
        tag_title: "Quiet",
        tag_artist: "A",
        norm_title: "quiet",
        norm_artist: "a",
        loudness_lufs: -20.0
      )

    loud =
      track_with("8A", 121.0,
        tag_title: "Loud",
        tag_artist: "B",
        norm_title: "loud",
        norm_artist: "b",
        loudness_lufs: -10.0
      )

    {:ok, set} = Sets.create("Jumps")
    Sets.append(set, quiet)
    Sets.append(set, loud)

    {:ok, _view, html} = live(conn, ~p"/set/#{set.id}")
    assert html =~ "salto"
    assert html =~ "+10,0 LU"
  end

  @tag :tmp_dir
  test "selo Ouro aparece na tracklist do set", %{conn: conn} do
    {:ok, set} = Sets.create("Set Ouro")

    track =
      track_with("8A", 120.0,
        tag_title: "Pérola",
        tag_artist: "Luiz Gonzaga",
        norm_title: "perola",
        norm_artist: "luiz gonzaga",
        gold_status: :confirmed
      )

    Sets.append(set, track)

    {:ok, _view, html} = live(conn, ~p"/set/#{set.id}")
    assert html =~ "Ouro — não está no Soundcharts"
  end

  @tag :tmp_dir
  test "connects pairs with a suggested transition and renders the connector", %{conn: conn} do
    {:ok, set} = Sets.create("S")

    a =
      track_with("8A", 128.0,
        tag_title: "A",
        cue_points: [%{"ms" => 100_000, "type" => "outro", "source" => "auto"}]
      )

    b =
      track_with("8A", 129.0,
        tag_title: "B",
        cue_points: [%{"ms" => 4_000, "type" => "intro", "source" => "auto"}]
      )

    Sets.append(set, a)
    Sets.append(set, b)

    {:ok, view, html} = live(conn, ~p"/set/#{set.id}")
    assert html =~ "conectar"
    assert has_element?(view, "button[phx-click=connect_pair] .hero-link")
    assert has_element?(view, "button[phx-click=connect_all]")

    view |> element("button[phx-click=connect_all]") |> render_click()

    entry_b = Enum.find(Sets.entries(set), &(&1.track.id == b.id))
    assert entry_b.transition["type"] == "crossfade"
    refute Map.has_key?(entry_b.transition, "from_ms")

    # the pair row shows the DERIVED mix points (a's outro, b's intro)
    html = open_passage(view, b)
    select = "#set-transition-#{b.id}"

    assert has_element?(
             view,
             "#{select} select[aria-label='Transição para B'] option[value=crossfade][selected]"
           )

    for type <- Sets.transition_types(),
        do: assert(has_element?(view, "#{select} option[value='#{type}']"))

    view |> form(select, type: "echo") |> render_change()
    assert has_element?(view, "#{select} option[value=echo][selected]")
    assert Enum.find(Sets.entries(set), &(&1.track.id == b.id)).transition["type"] == "echo"
    assert html =~ "sai 1:40"
    assert html =~ "entra 0:04"
  end

  test "replaying the transition picker preserves learned timing and the original decision", %{
    conn: conn
  } do
    {:ok, set} = Sets.create("Ensaio")
    first = track_with("8A", 120.0, tag_title: "A")
    next = track_with("8A", 121.0, tag_title: "B")

    decision = %{
      "enabled" => true,
      "type" => "echo",
      "reason" => "Escolha original",
      "learned_from_ms" => 120_000,
      "learned_from_track_id" => first.id,
      "breather" => false
    }

    {:ok, _} = Sets.append_quiet(set, first)
    {:ok, _} = Sets.append_quiet(set, next, nil, decision)
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    :ok = Sets.subscribe_set(set.id)
    open_passage(view, next)

    view |> form("#set-transition-#{next.id}", type: "echo") |> render_change()
    assert RecSetQuery.row!(set.id, next.id).transition == decision
    refute_received {:set_changed, _}

    view |> form("#set-transition-#{next.id}", type: "fade") |> render_change()
    assert_received {:set_changed, _}

    assert RecSetQuery.row!(set.id, next.id).transition ==
             %{"enabled" => true, "type" => "fade", "reason" => nil, "breather" => false}
  end

  test "a picker submitted after a reorder cannot change the effect on a different pair", %{
    conn: conn
  } do
    first = track_with("8A", 120.0, tag_title: "First")
    receiver = track_with("8A", 121.0, tag_title: "Receiver")
    replacement = track_with("8A", 122.0, tag_title: "Replacement")
    {:ok, set} = Sets.create_filled("Troca de ordem", [first, receiver, replacement])
    {:ok, _} = Sets.connect(set, receiver, %{"type" => "echo"})
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    open_passage(view, receiver)

    old_selection = %{
      "set_id" => set.id,
      "previous" => first.id,
      "track" => receiver.id,
      "previous_type" => "echo",
      "type" => "fade"
    }

    :ok = Sets.move(set, replacement, :up)
    html = render_change(view, "set_transition_type", old_selection)
    assert Sets.entry_after(set.id, replacement.id).transition["type"] == "echo"
    assert html =~ "A passagem mudou."

    view |> form("#set-transition-#{receiver.id}", type: "fade") |> render_change()
    assert Sets.entry_after(set.id, replacement.id).transition["type"] == "fade"
  end

  test "a stale picker cannot overwrite a different decision or reconnect a disconnected pair", %{
    conn: conn
  } do
    {:ok, set} = Sets.create("Ensaio")
    first = track_with("8A", 120.0, tag_title: "A")
    next = track_with("8A", 121.0, tag_title: "B")
    {:ok, _} = Sets.append_quiet(set, first)
    {:ok, _} = Sets.append_quiet(set, next, nil, %{"enabled" => true, "type" => "echo"})
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")

    params = %{
      "set_id" => set.id,
      "previous" => first.id,
      "track" => next.id,
      "previous_type" => "echo",
      "type" => "fade"
    }

    {:ok, _} = Sets.connect(set, next, %{"type" => "brake", "breather" => true})
    render_change(view, "set_transition_type", params)
    assert %{"type" => "brake", "breather" => true} = RecSetQuery.row!(set.id, next.id).transition
    {:ok, _} = Sets.disconnect(set, next)
    render_change(view, "set_transition_type", params)
    assert is_nil(RecSetQuery.row!(set.id, next.id).transition)
  end

  test "the pause toggle exposes its pressed state and turns a boundary into a breather and back",
       %{conn: conn} do
    {:ok, set} = Sets.create("S")
    a = track_with("8A", 128.0, tag_title: "A", cue_points: [])
    b = track_with("8A", 129.0, tag_title: "B", cue_points: [])
    Sets.append(set, a)
    Sets.append(set, b)
    {:ok, _} = Sets.connect(set, b, %{"type" => "crossfade"})

    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}")
    refute has_element?(view, "button[phx-click=toggle_breather]")
    assert open_passage(view, b) =~ "toggle_breather"
    assert has_element?(view, "button[phx-click=toggle_breather][aria-pressed=false]", "Respiro")

    view |> element("button[phx-click=toggle_breather]") |> render_click()
    assert has_element?(view, "button[phx-click=toggle_breather][aria-pressed=true]", "Respiro")
    assert has_element?(view, "#set-track-#{b.id}", "Na cabine · Eco")
    assert has_element?(view, "#set-index-track-#{b.id}", "ECO")
    assert has_element?(view, "#set-transition-#{b.id} option[value=crossfade][selected]")
    entry_b = Enum.find(Sets.entries(set), &(&1.track.id == b.id))
    assert entry_b.transition["breather"] == true

    view |> element("button[phx-click=toggle_breather]") |> render_click()
    entry_b = Enum.find(Sets.entries(set), &(&1.track.id == b.id))
    refute Map.has_key?(entry_b.transition, "breather")
  end

  test "scratch transitions have distinct options and changing type keeps the breather override",
       %{conn: conn} do
    a = track_with("8A", 120.0, tag_title: "A")
    b = track_with("8A", 121.0, tag_title: "B")
    {:ok, set} = Sets.create_filled("Salão", [a, b])
    {:ok, _} = Sets.set_breather(set, b, true)
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    assert has_element?(view, "[data-passage-controls='#{b.id}']", "Respiro")
    open_passage(view, b)

    for {type, label} <- [
          {"scratch_cut", "Rasgo"},
          {"spinback", "Rebobina"},
          {"chirp", "Chirp"},
          {"transform", "Transform"},
          {"scribble", "Riscada"}
        ] do
      assert has_element?(view, "#set-transition-#{b.id} option[value='#{type}']", label)
    end

    view |> form("#set-transition-#{b.id}", type: "chirp") |> render_change()
    assert [%{}, %{transition: %{"type" => "chirp", "breather" => true}}] = Sets.entries(set)
    assert has_element?(view, "#set-transition-#{b.id} option[value=chirp][selected]")
  end

  test "a breather click from an outdated list recovers if the receiving track was removed", %{
    conn: conn
  } do
    a = track_with("8A", 120.0, tag_title: "A")
    b = track_with("8A", 121.0, tag_title: "B")
    {:ok, set} = Sets.create_filled("Salão", [a, b])
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    open_passage(view, b)
    set.id |> RecSetQuery.rows() |> Enum.find(&(&1.track_id == b.id)) |> Repo.delete!()

    html =
      view |> element("[phx-click=toggle_breather][phx-value-track='#{b.id}']") |> render_click()

    assert html =~ "Faixa não encontrada"
    refute has_element?(view, "[phx-click=toggle_breather][phx-value-track='#{b.id}']")
  end

  test "a pair the DJ taught identifies its learned exit point", %{conn: conn} do
    {:ok, set} = Sets.create("S")

    a =
      track_with("8A", 128.0,
        tag_title: "A",
        duration_ms: 200_000,
        cue_points: [%{"ms" => 180_000, "type" => "outro", "source" => "auto"}]
      )

    b = track_with("8A", 129.0, tag_title: "B", cue_points: [])
    Sets.append(set, a)
    Sets.append(set, b)
    {:ok, _} = Sets.connect(set, b, %{"type" => "crossfade"})
    {:ok, _} = Sets.learn_fire_point(set.id, b.id, a.id, 120_000)

    {:ok, _view, html} = live(conn, ~p"/set/#{set.id}")
    assert html =~ "sai 2:00 (ponto aprendido)"
  end

  test "adding a search result before the notification of a deleted set keeps the editor usable",
       %{
         conn: conn
       } do
    {:ok, surviving} = Sets.create("Próximo baile")
    {:ok, deleted} = Sets.create("Rascunho")
    track = track_with("8A", 112.0, tag_title: "Sanfona", norm_title: "sanfona")
    {:ok, view, _} = live(conn, ~p"/set/#{deleted.id}")
    open_panel(view, "search")
    view |> form("#track-search", %{q: "Sanfona"}) |> render_change()

    Repo.delete!(deleted)
    view |> element("#search-results [phx-value-track='#{track.id}']") |> render_click()

    assert_patch(view, ~p"/set/#{surviving.id}")
    assert render(view) =~ "Esse set já foi excluído"
    assert Sets.tracks(surviving) == []
  end

  test "hostile move/weight payloads are ignored, never crash the view", %{conn: conn} do
    {:ok, set} = Sets.create("Blindado")
    track = track_with("8A", 120.0, tag_title: "Firme")
    {:ok, _} = Sets.append(set, track)

    {:ok, view, _html} = live(conn, ~p"/set/#{set.id}")

    render_click(view, "move", %{"track" => track.id, "dir" => "not_an_existing_atom_xyz"})
    render_click(view, "set_weight", %{"dim" => "delete", "value" => "50"})

    assert render(view) =~ "Firme"
  end
end
