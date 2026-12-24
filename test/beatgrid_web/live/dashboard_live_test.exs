defmodule BeatgridWeb.DashboardLiveTest do
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Phoenix.LiveViewTest
  import Beatgrid.Factory
  alias Beatgrid.Analysis
  alias Beatgrid.Library.{GenreFolders, Tracks}
  alias Beatgrid.Repertoire
  alias Beatgrid.Workers.{ExpandWorker, RecommendWorker}

  setup :isolate_library_root

  test "collection overview precedes recommendations and the page offers a direct jump", %{
    conn: conn
  } do
    {:ok, view, html} = live(conn, ~p"/painel")
    assert has_element?(view, "a[href='#dashboard-gaps']", "Lacunas")
    assert has_element?(view, "#dashboard-attention ul")
    {insights, _} = :binary.match(html, ~s(id="dashboard-insights"))
    {gaps, _} = :binary.match(html, ~s(id="dashboard-gaps"))
    assert insights < gaps
  end

  test "artist ranks open their exact tracks and the scope can be removed independently", %{
    conn: conn
  } do
    artist = "Marinês & Sua Gente"
    with_band = insert(:track, tag_artist: artist, rating: 8)
    other = insert(:track, tag_artist: artist <> " ao vivo", rating: 9)
    namesake = insert(:track, tag_artist: "Outro trio", tag_title: artist)
    absent = insert(:track, tag_artist: artist, status: :missing)
    insert(:track, tag_artist: "   ")
    {:ok, board, _} = live(conn, ~p"/painel")
    refute has_element?(board, "#dashboard-artists a[href='/']")
    board |> form("#dashboard-chart-picker", chart: "artists") |> render_change()
    assert_patch(board, ~p"/painel?distribuicao=artists")
    {:ok, reopened, _} = live(conn, ~p"/painel?distribuicao=artists")
    assert has_element?(reopened, "#dashboard-chart option[value=artists][selected]")
    path = ~p"/?#{[artist: artist]}"
    link = element(reopened, "#dashboard-artists a[href='#{path}']")
    assert {:ok, lib, _} = link |> render_click() |> follow_redirect(conn, path)
    assert has_element?(lib, "#library-track-#{with_band.id}")

    for excluded <- [other, namesake, absent],
        do: refute(has_element?(lib, "#library-track-#{excluded.id}"))

    assert has_element?(lib, "#library-remove-artist", artist)
    {:ok, filtered, _} = live(conn, ~p"/?#{[artist: artist, rating_min: 7]}")
    filtered |> element("#library-remove-artist") |> render_click()
    assert_patch(filtered, ~p"/?rating_min=7")
    assert has_element?(filtered, "#library-track-#{other.id}")
  end

  test "renders the repertoire overview and recommendations", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/painel")

    assert html =~ ~s(id="dashboard-attention")
    assert html =~ ~s(id="dashboard-insights")
    assert html =~ ~s(id="dashboard-gaps")
  end

  test "shows headline KPIs and the genre / artist distributions", %{conn: conn} do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")

    insert(:track,
      status: :present,
      genre_folder: "mpb",
      tag_artist: "Jobim",
      soundcharts_song: build(:soundcharts_song, tempo_bpm: 120.0, release_date: ~D[1975-03-01]),
      sc_match_confidence: :high
    )

    insert(:track, status: :present, genre_folder: "mpb", tag_artist: "Gil")

    {:ok, _view, html} = live(conn, ~p"/painel")

    assert html =~ "Repertório"
    assert html =~ "Pendências"
    assert html =~ "faixas presentes"
    assert html =~ "MPB"
    assert html =~ "Jobim"
    assert html =~ "1970–1979"
  end

  test "genre distribution opens the exact present library folder and retains the gaps link", %{
    conn: conn
  } do
    insert(:genre_folder, key: "roots", display_name: "Roots", dir_name: "Roots")
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
    first = insert(:track, status: :present, genre_folder: "roots")
    second = insert(:track, status: :present, genre_folder: "roots")
    other = insert(:track, status: :present, genre_folder: "mpb")
    missing = insert(:track, status: :missing, genre_folder: "roots")

    {:ok, view, _html} = live(conn, ~p"/painel?genero=roots")
    path = ~p"/?genre_folder=roots"

    assert has_element?(view, "#dashboard-genres th[scope=col]", "Faixas no acervo")
    assert has_element?(view, "#dashboard-genres th[scope=col]", "Lacunas")

    assert has_element?(
             view,
             "#dashboard-genres a[href='#{path}'][aria-label='Abrir Biblioteca: Roots, 2 faixas']"
           )

    assert has_element?(view, "#dashboard-genres a[href='/painel?genero=roots#dashboard-gaps']")

    assert {:ok, library, _html} =
             view
             |> element("#dashboard-genres a[href='#{path}']")
             |> render_click()
             |> follow_redirect(conn, path)

    assert has_element?(library, "main header [role=status]", "2 faixas")
    assert has_element?(library, "#library-active-filters", "Pasta: Roots")
    assert has_element?(library, "#library-track-#{first.id}")
    assert has_element?(library, "#library-track-#{second.id}")
    refute has_element?(library, "#library-track-#{other.id}")
    refute has_element?(library, "#library-track-#{missing.id}")
  end

  test "the map puts one dot per track at its folder and tempo, and a cell opens just those", %{
    conn: conn
  } do
    insert(:genre_folder, key: "roots", display_name: "Roots", dir_name: "Roots")
    slow = insert(:track, genre_folder: "roots", bpm_manual: 90.0)
    edge = insert(:track, genre_folder: "roots", bpm_manual: 94.9)
    insert(:track, genre_folder: "roots", bpm_manual: 95.0)
    insert(:track, genre_folder: "roots", bpm_manual: 110.0)
    insert(:track, genre_folder: "roots")
    insert(:track, genre_folder: nil, bpm_manual: 90.0)

    {:ok, view, _html} = live(conn, ~p"/painel")
    path = ~p"/?#{[bpm_max: "94.99", bpm_min: "90", genre_folder: "roots"]}"
    cell = "#dashboard-genres a[href='#{path}']"

    assert has_element?(
             view,
             "#{cell}[aria-label='Abrir Biblioteca: Roots, De 90 a menos de 95 BPM, 2 faixas']"
           )

    assert view |> element(cell) |> render() |> String.split("<i") |> length() == 3
    # 90, 95, 100 (empty), 105 (empty) and 110.
    assert view |> render() |> String.split("crate-cell") |> length() == 6
    assert has_element?(view, "#dashboard-genres", "1 sem BPM fora do mapa")

    assert {:ok, library, _html} =
             view |> element(cell) |> render_click() |> follow_redirect(conn, path)

    assert has_element?(library, "main header [role=status]", "2 faixas")
    for track <- [slow, edge], do: assert(has_element?(library, "#library-track-#{track.id}"))
  end

  test "genre links skip blank legacy keys and preserve named folders outside the catalog", %{
    conn: conn
  } do
    for key <- ["", "  ", "\u00A0\t"], do: insert(:track, genre_folder: key)

    key = " Forró antigo "
    first = insert(:track, genre_folder: key)
    second = insert(:track, genre_folder: key)
    other = insert(:track, genre_folder: "Forró antigo")

    {:ok, board, _html} = live(conn, ~p"/painel")
    refute has_element?(board, "#dashboard-genres a[href='/']")

    path = ~p"/?#{[genre_folder: key]}"
    link = element(board, "#dashboard-genres a[href='#{path}']")
    assert render(link) =~ "2 faixas"

    assert {:ok, library, _html} = link |> render_click() |> follow_redirect(conn, path)
    assert has_element?(library, "main header [role=status]", "2 faixas")
    assert has_element?(library, "#library-track-#{first.id}")
    assert has_element?(library, "#library-track-#{second.id}")
    refute has_element?(library, "#library-track-#{other.id}")
  end

  test "confidence KPIs open exactly the displayed present-track confidence scopes", %{conn: conn} do
    high = insert(:track, status: :present, sc_match_confidence: :high)
    low = insert(:track, status: :present, sc_match_confidence: :low)
    medium = insert(:track, status: :present, sc_match_confidence: :medium)
    missing = insert(:track, status: :missing, sc_match_confidence: :high)

    {:ok, view, _html} = live(conn, ~p"/painel")
    refute has_element?(view, "#dashboard-attention a[href='/?confidence=high']")

    for {level, label, expected, excluded} <- [{"low", "baixa", low, high}] do
      {:ok, view, _html} = live(conn, ~p"/painel")
      path = ~p"/?confidence=#{level}"

      assert has_element?(
               view,
               "#dashboard-attention a[href='#{path}'][aria-label='Confiança baixa: 1 faixa. Abrir a lista.']"
             )

      assert {:ok, library, _html} =
               view
               |> element("#dashboard-attention a[href='#{path}']")
               |> render_click()
               |> follow_redirect(conn, path)

      assert has_element?(library, "main header [role=status]", "1 faixa")
      assert has_element?(library, "#library-active-filters", "Confiança #{label}")
      assert has_element?(library, "#library-track-#{expected.id}")
      refute has_element?(library, "#library-track-#{excluded.id}")
      refute has_element?(library, "#library-track-#{medium.id}")
      refute has_element?(library, "#library-track-#{missing.id}")
    end
  end

  test "opens a genre's saved gaps directly from its distribution and keeps that scope in the URL",
       %{conn: conn} do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB", sort_order: 1)
    insert(:genre_folder, key: "roots", display_name: "Roots", dir_name: "Roots", sort_order: 2)
    insert(:track, status: :present, genre_folder: "roots")

    insert(:recommendation,
      artist: "Elis Regina",
      song: "Águas de Março",
      genre_folder: "mpb",
      source: :gaps,
      status: :new
    )

    insert(:recommendation,
      artist: "Trio Nordestino",
      song: "Forró Pesado",
      genre_folder: "roots",
      source: :gaps,
      status: :new
    )

    insert(:recommendation,
      artist: "Luiz Gonzaga",
      song: "Asa Branca",
      genre_folder: "roots",
      source: :gaps,
      status: :imported
    )

    {:ok, view, _} = live(conn, ~p"/painel")

    path = ~p"/painel?genero=roots" <> "#dashboard-gaps"

    view
    |> element(
      "#dashboard-genres a[href='#{path}'][aria-label='Lacunas de Roots: 2 sugestões salvas']",
      "2"
    )
    |> render_click()

    assert_patch(view, ~p"/painel?genero=roots")
    assert has_element?(view, "#gaps-scope", "Roots")
    assert has_element?(view, "#gaps-pending", "Forró Pesado")
    refute has_element?(view, "#gaps-pending", "Asa Branca")
    assert has_element?(view, "#gaps-imported", "Asa Branca")
    refute has_element?(view, "#gaps-pending", "Águas de Março")

    view |> element("button[phx-value-folder=mpb]") |> render_click()
    assert_patch(view, ~p"/painel?genero=mpb")
    assert has_element?(view, "#gaps-pending", "Águas de Março")

    view |> form("#gaps-folder-picker", %{folder: "roots"}) |> render_change()
    assert_patch(view, ~p"/painel?genero=roots")
    assert has_element?(view, "#gaps-folder-select option[value=roots][selected]")
    assert has_element?(view, "#gaps-pending", "Forró Pesado")

    # Back/forward or a fresh opening honours the folder encoded in the URL.
    render_patch(view, ~p"/painel?genero=roots")
    assert has_element?(view, "button[phx-value-folder=roots][aria-pressed=true]")
    {:ok, reopened, _} = live(conn, ~p"/painel?genero=roots")
    assert has_element?(reopened, "#gaps-pending", "Forró Pesado")
  end

  test "compact distribution picker switches charts without changing the recommendations folder",
       %{
         conn: conn
       } do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
    {:ok, view, _html} = live(conn, ~p"/painel?genero=mpb")

    picker = "#dashboard-chart-picker"
    assert has_element?(view, "#{picker} option[value=genres][selected]")

    for chart <- ["tempo", "decades", "artists", "genres"] do
      view |> form(picker, %{chart: chart}) |> render_change()
      assert has_element?(view, "#{picker} option[value=#{chart}][selected]")
      assert has_element?(view, "#gaps-selected-mpb")
    end
  end

  test "a saved gap opens its version review and finds local recordings by title", %{conn: conn} do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")

    rec =
      insert(:recommendation,
        artist: "Elis Regina",
        song: "Águas de Março",
        genre_folder: "mpb",
        source: :gaps,
        status: :new
      )

    track = insert(:track, tag_artist: rec.artist, tag_title: rec.song)
    {:ok, panel, _} = live(conn, ~p"/painel?genero=mpb")
    route = ~p"/importados?recomendacao=#{rec.id}"

    assert {:ok, review, _} =
             panel
             |> element("#gaps-pending a[href='#{route}']")
             |> render_click()
             |> follow_redirect(conn, route)

    assert has_element?(review, "#recommendation-review h2", rec.song)
    path = ~p"/?search=#{rec.song}"

    assert {:ok, library, _} =
             review
             |> element("#recommendation-review a[href='#{path}']", "Buscar na Biblioteca")
             |> render_click()
             |> follow_redirect(conn, path)

    assert has_element?(library, "#library-track-#{track.id}")
  end

  test "tempo overview surfaces the busiest range and keeps exact counts on demand", %{conn: conn} do
    for bpm <- [94.99, 105.0, 109.99], do: insert(:track, bpm_detected: bpm)

    {:ok, view, _html} = live(conn, ~p"/painel")

    assert has_element?(view, "#dashboard-tempo figcaption", "De 105 a menos de 110 BPM")
    assert has_element?(view, "#dashboard-tempo figcaption", "2 faixas")
    assert has_element?(view, "#dashboard-tempo details summary", "Ver contagens")
    assert has_element?(view, "#dashboard-tempo details li", "De 90 a menos de 95 BPM")
    assert has_element?(view, "#dashboard-tempo details li", "De 105 a menos de 110 BPM")

    assert has_element?(
             view,
             "#dashboard-tempo li[aria-label^='De 105 a menos de 110 BPM']",
             "Pico"
           )

    refute has_element?(
             view,
             "#dashboard-tempo li[aria-label^='De 90 a menos de 95 BPM']",
             "Pico"
           )
  end

  test "a selected tempo floor opens exactly the matching present tracks and survives a return link",
       %{conn: conn} do
    below = insert(:track, bpm_detected: 104.99)
    threshold = insert(:track, bpm_manual: 105.0, bpm_detected: 87.0)
    upper = insert(:track, bpm_detected: 111.2)
    slow = insert(:track, bpm_manual: 95.0, bpm_detected: 120.0)

    from_song =
      insert(:track,
        bpm_detected: 120.0,
        soundcharts_song: build(:soundcharts_song, tempo_bpm: 102.3)
      )

    unknown = insert(:track)
    missing = insert(:track, status: :missing, bpm_detected: 125.0)
    {:ok, view, _} = live(conn, ~p"/painel?andamento=105")

    assert has_element?(view, "#dashboard-tempo-min[value='105']")
    assert has_element?(view, "#dashboard-tempo-library", "Abrir 2 faixas")
    assert has_element?(view, "#dashboard-chart option[value=tempo][selected]")

    path = ~p"/?bpm_min=105"

    assert {:ok, library, _} =
             view
             |> element("#dashboard-tempo-library")
             |> render_click()
             |> follow_redirect(conn, path)

    for track <- [threshold, upper],
        do: assert(has_element?(library, "#library-track-#{track.id}"))

    for track <- [below, slow, from_song, unknown, missing],
        do: refute(has_element?(library, "#library-track-#{track.id}"))
  end

  test "the tempo floor uses the final positive bucket without a ceiling", %{conn: conn} do
    insert(:track, bpm_detected: 110.4)
    insert(:track, bpm_detected: 248.76)
    {:ok, view, _} = live(conn, ~p"/painel")

    view |> form("#dashboard-tempo-filter", andamento: "245") |> render_change()

    assert_patch(view, ~p"/painel?andamento=245")
    assert has_element?(view, "#dashboard-tempo-min[max='245'][value='245']")
    assert has_element?(view, "#dashboard-tempo-library[href='/?bpm_min=245']", "Abrir 1 faixa")
    assert has_element?(view, "#dashboard-tempo figcaption", "2 intervalos")
  end

  test "equally populated tempo intervals share the peak", %{conn: conn} do
    for bpm <- [94.99, 95.0], do: insert(:track, bpm_detected: bpm)

    {:ok, view, _html} = live(conn, ~p"/painel")

    assert has_element?(view, "#dashboard-tempo figcaption", "2 intervalos")
    assert has_element?(view, "#dashboard-tempo figcaption", "1 faixa em cada")

    assert has_element?(
             view,
             "#dashboard-tempo li[aria-label^='De 90 a menos de 95 BPM']",
             "Pico"
           )

    assert has_element?(
             view,
             "#dashboard-tempo li[aria-label^='De 95 a menos de 100 BPM']",
             "Pico"
           )

    assert has_element?(
             view,
             "#dashboard-tempo li[aria-label='De 90 a menos de 95 BPM, 1 faixa']"
           )

    assert has_element?(
             view,
             "#dashboard-tempo li[aria-label='De 95 a menos de 100 BPM, 1 faixa']"
           )
  end

  test "empty tempo overview has no chart or count disclosure", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/painel")
    assert has_element?(view, "#dashboard-tempo", "Sem dados ainda")
    refute has_element?(view, "#dashboard-tempo figure")
    refute has_element?(view, "#dashboard-tempo details")
  end

  test "a completed enrichment refreshes the open repertoire and its library links", %{conn: conn} do
    track = insert(:track)
    path = ~p"/?confidence=low"
    link = "#dashboard-attention a[href='#{path}']"
    {:ok, panel, _html} = live(conn, ~p"/painel?andamento=120")
    refute has_element?(panel, link)

    song = insert(:soundcharts_song, tempo_bpm: 123.0, release_date: ~D[1985-01-01])

    {:ok, _track} =
      Tracks.update(track, %{soundcharts_song_id: song.id, sc_match_confidence: :low})

    batch = %{batch_id: Ecto.UUID.generate(), scope: "pending", id: nil, total: 1, done: 1}

    for status <- [:refining, :running, :finishing] do
      Beatgrid.YouTube.broadcast_enrich(Map.put(batch, :status, status))
      refute has_element?(panel, link)
    end

    Beatgrid.YouTube.broadcast_enrich(Map.put(batch, :status, :done))
    assert has_element?(panel, link <> "[aria-label^='Confiança baixa: 1 faixa']")
    assert has_element?(panel, "#dashboard-tempo-library", "Abrir 1 faixa")
    assert has_element?(panel, "#dashboard-insights", "1980–1989")

    assert {:ok, library, _html} =
             panel |> element(link) |> render_click() |> follow_redirect(conn, path)

    assert has_element?(library, "#library-track-#{track.id}")
    assert has_element?(library, "main header [role=status]", "1 faixa")
  end

  test "the attention index counts what waits for the DJ and links each line to its list", %{
    conn: conn
  } do
    insert(:track, integrity_status: :missing_file)
    insert(:track, genre_folder: "mpb")
    insert(:track, status: :quarantined)

    {:ok, view, _html} = live(conn, ~p"/painel")

    assert has_element?(view, "#dashboard-attention", "2 faixas presentes")

    for {id, href, count} <- [
          {"missing_file", "/?problema=missing_file", 1},
          {"no_bpm", "/?problema=no_bpm", 2},
          {"quarantined", "/resgate#quarentena", 1},
          {"unfiled", "/generos?pasta=_inbox", 1}
        ] do
      assert has_element?(
               view,
               "#attention-#{id} a[href='#{href}'][aria-label*=': #{count} faixa']"
             )
    end

    # A cleared line keeps its place but is not a link.
    assert has_element?(view, "#attention-corrupt", "Corrompido")
    refute has_element?(view, "#attention-corrupt a")
    refute has_element?(view, "#attention-move_pending a")
  end

  test "offline tempo appears on mount and refreshes while repertoire is open", %{conn: conn} do
    for bpm <- [114.8, 115.0, 118.0], do: insert(:track, bpm_detected: bpm)
    track = insert(:track)
    {:ok, view, _html} = live(conn, ~p"/painel")

    assert has_element?(
             view,
             "#dashboard-tempo li[aria-label='De 110 a menos de 115 BPM, 1 faixa']"
           )

    assert has_element?(
             view,
             "#dashboard-tempo li[aria-label='De 115 a menos de 120 BPM, 2 faixas']"
           )

    refute has_element?(
             view,
             "#dashboard-tempo li[aria-label='De 120 a menos de 125 BPM, 1 faixa']"
           )

    {:ok, _track} = Tracks.update(track, %{bpm_detected: 121.0})
    Analysis.broadcast_tick()

    assert has_element?(
             view,
             "#dashboard-tempo li[aria-label='De 120 a menos de 125 BPM, 1 faixa']"
           )
  end

  test "renders persisted repertoire gaps for the selected folder on mount", %{conn: conn} do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")

    insert(:recommendation,
      artist: "Elis Regina",
      song: "Águas de Março",
      reason: "essencial MPB",
      genre_folder: "mpb",
      source: :gaps,
      status: :new
    )

    {:ok, _view, html} = live(conn, ~p"/painel")

    assert html =~ "Lacunas no repertório (IA)"
    assert html =~ "Elis Regina"
    assert html =~ "Águas de Março"
    assert html =~ "essencial MPB"
  end

  test "clicking Buscar lacunas enqueues a folder RecommendWorker", %{conn: conn} do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")

    {:ok, view, _html} = live(conn, ~p"/painel")
    html = view |> element("button[phx-click=fetch_gaps]") |> render_click()

    assert_enqueued(worker: RecommendWorker, args: %{scope: "folder", folder: "mpb"})
    assert html =~ "Gerando…"
  end

  test "changing folders and revisiting the dashboard show which search is in flight", %{
    conn: conn
  } do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB", sort_order: 1)
    insert(:genre_folder, key: "roots", display_name: "Roots", dir_name: "Roots", sort_order: 2)
    {:ok, view, _html} = live(conn, ~p"/painel")
    view |> element("button[phx-click=fetch_gaps]") |> render_click()

    view |> element("button[phx-value-folder=roots]") |> render_click()
    refute has_element?(view, "button[phx-click=fetch_gaps][disabled]")

    view |> element("button[phx-value-folder=mpb]") |> render_click()
    assert has_element?(view, "button[phx-click=fetch_gaps][disabled]", "Gerando")

    {:ok, reopened, _html} = live(conn, ~p"/painel")
    assert has_element?(reopened, "button[phx-click=fetch_gaps][disabled]", "Gerando")
  end

  test "completion and failure for another folder do not interrupt the current search", %{
    conn: conn
  } do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB", sort_order: 1)
    insert(:genre_folder, key: "roots", display_name: "Roots", dir_name: "Roots", sort_order: 2)
    insert(:track, status: :present, genre_folder: "roots")
    {:ok, view, _html} = live(conn, ~p"/painel")
    view |> element("button[phx-click=fetch_gaps]") |> render_click()

    insert(:recommendation, genre_folder: "roots", source: :gaps, status: :new)

    for status <- [:done, :error] do
      Repertoire.broadcast_recommend(%{
        scope: "folder",
        key: "roots",
        status: status,
        count: 0,
        batch_id: Ecto.UUID.generate()
      })

      assert has_element?(view, "button[phx-click=fetch_gaps][disabled]", "Gerando")
      refute has_element?(view, "#flash-error")
    end

    assert has_element?(
             view,
             "#dashboard-genres a[aria-label='Lacunas de Roots: 1 sugestão salva']"
           )

    assert has_element?(
             view,
             "button[phx-value-folder=roots][aria-label='Roots: 1 sugestão salva']"
           )

    assert has_element?(view, "button[phx-value-folder=mpb][aria-pressed=true]")

    Repertoire.broadcast_recommend(%{
      scope: "folder",
      key: "mpb",
      status: :error,
      count: 0,
      batch_id: Ecto.UUID.generate()
    })

    assert has_element?(view, "#flash-error", "A busca de sugestões falhou")
    refute has_element?(view, "button[phx-click=fetch_gaps][disabled]")
  end

  test "genre distribution and selected scope use the same freshly loaded folder data", %{
    conn: conn
  } do
    key = "roots_cache_probe"
    GenreFolders.invalidate()
    on_exit(fn -> GenreFolders.invalidate() end)
    refute Map.has_key?(GenreFolders.by_key(), key)

    insert(:genre_folder,
      key: key,
      display_name: "Roots do acervo",
      dir_name: "Roots do acervo",
      color: "#abc123"
    )

    insert(:genre_folder, key: "mpb", display_name: "MPB revisada", dir_name: "MPB", color: nil)

    insert(:track, status: :present, genre_folder: key)
    insert(:track, status: :present, genre_folder: "mpb")
    insert(:track, status: :present, genre_folder: "unknown_folder")
    refute Map.has_key?(GenreFolders.by_key(), key)

    {:ok, view, _html} = live(conn, ~p"/painel?genero=#{key}")
    assert has_element?(view, "#dashboard-genres [title='Roots do acervo']")
    assert has_element?(view, "#dashboard-genres [style='--c:#abc123']")

    assert has_element?(
             view,
             "#dashboard-genres a[aria-label='Lacunas de Roots do acervo: 0 sugestões salvas']"
           )

    assert has_element?(view, "button[phx-value-folder=#{key}] [style='background:#abc123']")
    assert has_element?(view, "#gaps-scope [style='background:#abc123']")
    assert has_element?(view, "#gaps-scope", "Roots do acervo")
    assert has_element?(view, "#dashboard-genres [title='MPB revisada']")
    assert has_element?(view, "#dashboard-genres [style='--c:#8b7bf0']")
    assert has_element?(view, "button[phx-value-folder=mpb] [style='background:#8b7bf0']")
    assert has_element?(view, "#dashboard-genres [title=unknown_folder]")
    assert has_element?(view, "#dashboard-genres [style='--c:#9498a6']")
    refute has_element?(view, "#dashboard-genres a[href*='genero=unknown_folder']")
    assert has_element?(view, "#dashboard-genres a[href='/?genre_folder=unknown_folder']")
  end

  test "a recommend-progress :done event reloads the persisted gaps live", %{conn: conn} do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")

    {:ok, view, _html} = live(conn, ~p"/painel")
    refute render(view) =~ "Gilberto Gil"

    insert(:recommendation,
      artist: "Gilberto Gil",
      song: "Aquele Abraço",
      reason: "mesmo período",
      genre_folder: "mpb",
      source: :gaps,
      status: :new
    )

    send(
      view.pid,
      {:recommend_progress,
       %{batch_id: "b1", scope: "folder", key: "mpb", status: :done, count: 1}}
    )

    assert render(view) =~ "Gilberto Gil"
  end

  test "a suggested track opens a version review without importing", %{conn: conn} do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")

    rec =
      insert(:recommendation,
        artist: "Tim Maia",
        song: "Azul da Cor do Mar",
        youtube_query: "Tim Maia Azul da Cor do Mar",
        genre_folder: "mpb",
        source: :gaps,
        status: :new
      )

    {:ok, view, _html} = live(conn, ~p"/painel")
    assert has_element?(view, "a[href='/importados?recomendacao=#{rec.id}']", "Conferir versões")
    refute_enqueued(worker: ExpandWorker)
    assert Repertoire.get_recommendation(rec.id).status == :new
  end

  test "pending gaps prioritize version review while imported gaps keep their options in history",
       %{
         conn: conn
       } do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")

    pending = insert(:recommendation, genre_folder: "mpb", source: :gaps, status: :new)
    imported = insert(:recommendation, genre_folder: "mpb", source: :gaps, status: :imported)

    {:ok, view, _html} = live(conn, ~p"/painel")
    pending_row = "#gaps-pending #recommendation-#{pending.id}"
    history_row = "#gaps-imported #recommendation-#{imported.id}"

    assert has_element?(
             view,
             "#{pending_row} > [data-recommendation-actions] > a:first-child[href='/importados?recomendacao=#{pending.id}']",
             "Conferir versões"
           )

    refute has_element?(view, "#{pending_row} details")
    assert has_element?(view, "#{history_row}", "Importada")

    assert has_element?(
             view,
             "#{history_row} details:not([open]) > summary",
             "Opções da sugestão"
           )

    assert has_element?(
             view,
             "#{history_row} details a[href='/importados?recomendacao=#{imported.id}']",
             "Conferir versões"
           )

    assert has_element?(view, "#{history_row} details a[target=_blank]", "Buscar no YouTube")
    view |> element("#{history_row} details button[phx-click=dismiss_rec]") |> render_click()
    assert Repertoire.get_recommendation(imported.id).status == :dismissed
    refute has_element?(view, history_row)
    assert has_element?(view, pending_row)

    # Another confirmed version can finish after the DJ dismissed the history row.
    assert :ok = Repertoire.mark_recommendations_imported([imported.id, pending.id])
    {:ok, reopened, _html} = live(conn, ~p"/painel")
    refute has_element?(reopened, "#recommendation-#{imported.id}")
    assert has_element?(reopened, "#gaps-imported #recommendation-#{pending.id}")
  end

  test "Dispensar hides a gap and marks it dismissed", %{conn: conn} do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")

    rec =
      insert(:recommendation,
        artist: "Cartola",
        song: "O Mundo é um Moinho",
        genre_folder: "mpb",
        source: :gaps,
        status: :new
      )

    {:ok, view, _html} = live(conn, ~p"/painel")
    assert render(view) =~ "Cartola"

    view |> element("button[phx-click=dismiss_rec][phx-value-id='#{rec.id}']") |> render_click()

    html = render(view)
    refute html =~ "Cartola"
    assert Repertoire.get_recommendation(rec.id).status == :dismissed
  end
end
