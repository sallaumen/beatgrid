defmodule BeatgridWeb.LibraryLiveTest do
  use BeatgridWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  alias Beatgrid.Library.Tracks
  alias BeatgridWeb.LibraryNavigation

  setup do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")

    insert(:genre_folder,
      key: "forro_roots",
      display_name: "Forró Roots",
      dir_name: "Forró Roots"
    )

    :ok
  end

  test "the row carries its recording's wave, which only the sound renews", %{conn: conn} do
    track =
      insert(:track,
        tag_title: "Baião",
        duration_ms: 150_000,
        genre_folder: "forro_roots",
        loudness_lufs: -14.0,
        cue_points: [%{"ms" => 12_000, "type" => "intro", "label" => nil}]
      )

    {:ok, view, _html} = live(conn, ~p"/")
    wave = "#library-wave-#{track.id}"

    levels = fn ->
      view
      |> element(wave)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-levels")
    end

    drawn = levels.()

    assert has_element?(view, ~s(#{wave}[data-ms="150000"][data-marks*="12000"]))
    # Half of the ruler's five minutes, in the folder's color.
    assert has_element?(view, ~s(.lib-sound[style*="--at:0.5"][style*="#ff8d97"] #{wave}))

    render_hook(view, "rate_key", %{"id" => track.id, "n" => "8"})
    assert levels.() == drawn

    {:ok, _} = track |> Ecto.Changeset.change(loudness_lufs: -11.0) |> Beatgrid.Repo.update()
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, ~s(#{wave}[data-levels="#{hd(drawn)}"]))
  end

  describe "around a reference" do
    setup %{conn: conn} do
      song = fn title, bpm, key ->
        insert(:track, tag_title: title, tag_artist: title, bpm_manual: bpm, camelot_manual: key)
      end

      ref = song.("Referência", 100.0, "8A")
      close = song.("Vizinha", 104.0, "9A")
      relative = song.("Relativa", 97.0, "8B")
      far_key = song.("Outro tom", 101.0, "3B")
      fast = song.("Mais rápida", 112.0, "8A")
      {:ok, view, _html} = live(conn, ~p"/")

      %{view: view, ref: ref, close: close, relative: relative, far_key: far_key, fast: fast}
    end

    test "lists what mixes, in tempo order, with the distance in the DJ's units", c do
      render_hook(c.view, "refer", %{"id" => c.ref.id})
      assert_patch(c.view)
      html = render(c.view)

      assert has_element?(c.view, "#library-reference", "Referência")
      assert before?(html, "library-track-#{c.relative.id}", "library-track-#{c.ref.id}")
      assert before?(html, "library-track-#{c.ref.id}", "library-track-#{c.close.id}")
      refute has_element?(c.view, "#library-track-#{c.far_key.id}")
      refute has_element?(c.view, "#library-track-#{c.fast.id}")

      assert has_element?(c.view, "#library-track-#{c.close.id} .lib-fader", "+4")
      assert has_element?(c.view, "#library-track-#{c.close.id}", "vizinho")
      assert has_element?(c.view, "#library-track-#{c.relative.id} .lib-fader", "−3")
      assert has_element?(c.view, "#library-track-#{c.relative.id}", "relativo")
    end

    test "70 and 140 mix in both directions and each fader uses the closest pulse", c do
      slow = insert(:track, tag_title: "Lenta", bpm_manual: 70.0, camelot_manual: "8A")
      fast = insert(:track, tag_title: "Rápida", bpm_manual: 140.0, camelot_manual: "8A")
      lower = insert(:track, bpm_manual: 67.9, camelot_manual: "9A")
      higher = insert(:track, bpm_manual: 144.2, camelot_manual: "8B")
      outside = insert(:track, bpm_manual: 148.5, camelot_manual: "8A")
      other_key = insert(:track, bpm_manual: 140.0, camelot_manual: "3B")

      render_hook(c.view, "refer", %{"id" => slow.id})
      assert has_element?(c.view, "#library-track-#{fast.id} .lib-fader[style='--at:0.0']", "BPM")
      assert has_element?(c.view, "#library-track-#{fast.id} .lib-tempo", "2×")

      assert has_element?(
               c.view,
               "#library-track-#{higher.id} .lib-fader[style='--at:0.5']",
               "+4"
             )

      refute has_element?(c.view, "#library-track-#{outside.id}")
      refute has_element?(c.view, "#library-track-#{other_key.id}")

      c.view |> element("#library-reference button", "±10%") |> render_click()
      assert has_element?(c.view, "#library-track-#{outside.id}")
      refute has_element?(c.view, "#library-track-#{other_key.id}")
      c.view |> element("#library-reference button", "Qualquer tom") |> render_click()
      assert has_element?(c.view, "#library-track-#{other_key.id}", "fora do tom")

      render_hook(c.view, "refer", %{"id" => fast.id})
      c.view |> element("#library-reference button", "±6%") |> render_click()
      assert has_element?(c.view, "#library-track-#{slow.id} .lib-fader[style='--at:0.0']", "BPM")
      assert has_element?(c.view, "#library-track-#{slow.id} .lib-tempo", "½")

      assert has_element?(
               c.view,
               "#library-track-#{lower.id} .lib-fader[style='--at:-0.5']",
               "−2"
             )

      refute has_element?(c.view, "#library-track-#{c.ref.id}")
    end

    test "the reference temporarily replaces a manual BPM range and select all follows it", c do
      double = insert(:track, bpm_manual: 200.0, camelot_manual: "8A")
      c.view |> element("#library-filter-section-mix") |> render_click()
      c.view |> form("#library-filters", %{bpm_min: "95", bpm_max: "105"}) |> render_change()
      refute has_element?(c.view, "#library-track-#{double.id}")
      render_hook(c.view, "refer", %{"id" => c.ref.id})
      assert has_element?(c.view, "#library-track-#{double.id}")
      render_hook(c.view, "select_all", %{})
      assert render(c.view) =~ "4 selecionadas"
      c.view |> element("#library-reference button", "Soltar") |> render_click()
      refute has_element?(c.view, "#library-track-#{double.id}")
      assert has_element?(c.view, "#library-track-#{c.far_key.id}")
    end

    test "widens the pitch and lets go of the key, then of the reference", c do
      render_hook(c.view, "refer", %{"id" => c.ref.id})
      c.view |> element("#library-reference button", "±16%") |> render_click()
      assert has_element?(c.view, "#library-track-#{c.fast.id}")
      refute has_element?(c.view, "#library-track-#{c.far_key.id}")

      c.view |> element("#library-reference button", "Qualquer tom") |> render_click()
      assert has_element?(c.view, "#library-track-#{c.far_key.id}", "fora do tom")

      c.view |> element("#library-reference button", "Soltar") |> render_click()
      refute has_element?(c.view, "#library-reference")
      assert has_element?(c.view, "#library-track-#{c.fast.id}")
    end

    test "a selection made around it keeps to what the list shows", c do
      render_hook(c.view, "refer", %{"id" => c.ref.id})
      render_hook(c.view, "select_all", %{})
      assert render(c.view) =~ "3 selecionadas"
    end

    test "back in Acervo the whole library returns, and Mixagem keeps the reference", c do
      render_hook(c.view, "refer", %{"id" => c.ref.id})
      c.view |> element("#library-filter-section-collection") |> render_click()
      assert has_element?(c.view, "#library-track-#{c.fast.id}")
      refute has_element?(c.view, "#library-reference")

      c.view |> element("#library-filter-section-mix") |> render_click()
      assert has_element?(c.view, "#library-reference", "Referência")
    end

    test "a record without tempo says why it cannot be one", c do
      silent = insert(:track, tag_title: "Sem leitura", bpm_manual: nil, bpm_detected: nil)
      assert render_hook(c.view, "refer", %{"id" => silent.id}) =~ "Sem BPM não há referência"
      refute has_element?(c.view, "#library-reference")
      assert render_hook(c.view, "refer", %{"id" => "nada"}) =~ "Sem BPM não há referência"
    end
  end

  test "sorts by duration from the ruler", %{conn: conn} do
    insert(:track, tag_title: "Longa", tag_artist: "A", duration_ms: 250_000)
    insert(:track, tag_title: "Curta", tag_artist: "B", duration_ms: 120_000)
    {:ok, view, _html} = live(conn, ~p"/")

    html = view |> element("button[phx-value-by=duration]") |> render_click()
    assert_patch(view)
    assert before?(html, "Curta", "Longa")
  end

  test "mixing view keeps musical data and similar tracks within reach after hiding filters", %{
    conn: conn
  } do
    song =
      insert(:track,
        tag_title: "Sina",
        genre_folder: "mpb",
        duration_ms: 182_000,
        soundcharts_song: build(:soundcharts_song, energy: 0.63, camelot: "8A")
      )

    silent = insert(:track, tag_title: "Sem análise")

    zero =
      insert(:track, tag_title: "Calma", soundcharts_song: build(:soundcharts_song, energy: 0.0))

    {:ok, view, _} = live(conn, ~p"/")
    view |> element("#library-desktop-filter-toggle") |> render_click()
    view |> element("#library-filter-section-mix") |> render_click()
    assert_patch(view, "/?view=mix")

    row = "#library-track-#{song.id}"
    assert has_element?(view, "#{row} [aria-label='Energia 63%']", "63%")
    assert has_element?(view, "#{row} .lib-length", "3:02")
    assert has_element?(view, "#library-track-#{silent.id} [aria-label='Energia indisponível']")
    assert has_element?(view, "#library-track-#{zero.id} [aria-label='Energia 0%']", "0%")

    assert has_element?(
             view,
             "#library-track-#{silent.id} button[phx-click=similar_to][disabled]"
           )

    assert has_element?(view, "#{row} a[data-library-return='/?view=mix&focus=#{song.id}']")

    for id <- [silent.id, "unknown"] do
      render_click(view, "similar_to", %{"track_id" => id})
      assert has_element?(view, "#library-track-#{song.id}")
      refute has_element?(view, "#library-active-filters")
    end

    view |> element("#{row} button[phx-click=similar_to]") |> render_click()
    assert has_element?(view, "#library-remove-camelot")
    assert has_element?(view, "#library-filter-section-mix[aria-pressed=true]")
    refute has_element?(view, "#library-track-#{silent.id}")
  end

  test "changing the crate view keeps the loaded page and current selection", %{conn: conn} do
    for n <- 1..100, do: insert(:track, norm_artist: "a", norm_title: Integer.to_string(n))
    track = insert(:track, norm_artist: "z")
    {:ok, view, _} = live(conn, ~p"/")
    render_hook(view, "load_more", %{})
    selected = "#library-track-#{track.id} button[phx-click=toggle_select]"
    view |> element(selected) |> render_click()

    for mode <- ~w(mix collection) do
      view |> element("#library-filter-section-#{mode}") |> render_click()
      assert has_element?(view, selected <> "[aria-pressed=true]")
      refute has_element?(view, "#library-sentinel")
    end
  end

  test "release and duration distinguish recordings with the same title", %{conn: conn} do
    live_take = insert(:track, tag_title: "Sina", tag_album: "Ao vivo", duration_ms: 186_000)
    unnamed = insert(:track, tag_title: "Sina", tag_album: nil, duration_ms: nil)

    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#library-track-#{live_take.id} .lib-release", "Ao vivo")
    assert has_element?(view, "#library-track-#{live_take.id} .lib-length", "3:06")
    refute has_element?(view, "#library-track-#{unnamed.id} .lib-release", "—")
    refute has_element?(view, "#library-track-#{unnamed.id} .lib-length", "—")
  end

  test "the row rates just its track, distinguishes zero from unrated and ignores batch mode", %{
    conn: conn
  } do
    first = insert(:track, tag_title: "A primeira", rating: nil)
    other = insert(:track, tag_title: "A segunda", rating: 4)
    {:ok, view, _} = live(conn, ~p"/")
    open = "#library-row-trigger-#{first.id}"
    menu = "#library-row-actions-#{first.id}"

    for {input, stored, previous} <- [{"8", 8, "clear"}, {"0", 0, "8"}, {"clear", nil, "0"}] do
      view |> element(open) |> render_click()
      assert has_element?(view, "#{menu} button[phx-value-n='#{previous}'][aria-pressed=true]")
      view |> element("#{menu} button[phx-value-n='#{input}']") |> render_click()
      assert Tracks.get(first.id).rating == stored
      assert Tracks.get(other.id).rating == 4
      refute has_element?(view, menu)
      refute has_element?(view, "#library-batch-bar")
      assert_push_event(view, "library-rating-focus", %{id: first_id})
      assert first_id == first.id
    end

    view
    |> element("#library-track-#{other.id} button[phx-click=toggle_select]")
    |> render_click()

    view |> element(open) |> render_click()
    refute has_element?(view, "#{menu} button[phx-click=rate_track]")
    render_click(view, "rate_track", %{"track_id" => first.id, "n" => "6"})
    assert Tracks.get(first.id).rating == nil
    assert Tracks.get(other.id).rating == 4
    assert has_element?(view, "#library-batch-bar", "1 selecionada")
  end

  test "invalid, closed and unrelated row rating events do not change stored scores",
       %{
         conn: conn
       } do
    first = insert(:track, rating: 5)
    other = insert(:track, rating: 7)
    {:ok, view, _} = live(conn, ~p"/")
    render_click(view, "rate_track", %{"track_id" => first.id, "n" => "8"})
    assert Tracks.get(first.id).rating == 5

    view |> element("#library-row-trigger-#{first.id}") |> render_click()
    render_click(view, "rate_track", %{"track_id" => other.id, "n" => "0"})

    for invalid <- ["11", "1.5", "bad", %{}, nil] do
      render_click(view, "rate_track", %{"track_id" => first.id, "n" => invalid})
      assert Tracks.get(first.id).rating == 5
    end

    assert has_element?(
             view,
             "#library-row-actions-#{first.id} button[phx-value-n='5'][aria-pressed=true]"
           )

    assert render(view) =~ "Escolha uma nota"
    assert Tracks.get(other.id).rating == 7
  end

  test "rating a later page preserves its window and refreshes sorting and active rating filters",
       %{
         conn: conn
       } do
    for i <- 1..100 do
      insert(:track, norm_artist: "a", norm_title: Integer.to_string(i), rating: 6)
    end

    target = insert(:track, norm_artist: "z", rating: 7)
    tail = insert(:track, norm_artist: "zz", rating: 9)
    {:ok, view, _} = live(conn, ~p"/?sort=rating&dir=asc&rating_min=5")
    render_hook(view, "load_more", %{})

    view |> element("#library-row-trigger-#{target.id}") |> render_click()

    html =
      view
      |> element("#library-row-actions-#{target.id} button[phx-value-n='10']")
      |> render_click()

    assert before?(html, "library-track-#{tail.id}", "library-track-#{target.id}")
    assert has_element?(view, "#library-track-#{target.id}")
    assert has_element?(view, "#library-remove-rating")
    assert_push_event(view, "library-rating-focus", %{id: same})
    assert same == target.id

    view |> element("#library-row-trigger-#{target.id}") |> render_click()
    view |> element("#library-row-actions-#{target.id} button[phx-value-n='0']") |> render_click()
    refute has_element?(view, "#library-track-#{target.id}")
    assert has_element?(view, "#library-row-trigger-#{tail.id}")
    assert render(view) =~ "101 faixas"
    assert_push_event(view, "library-rating-focus", %{id: adjacent})
    assert adjacent == tail.id

    {:ok, only, _} = live(conn, ~p"/?search=#{target.id}&rating_max=0")
    only |> element("#library-row-trigger-#{target.id}") |> render_click()
    only |> element("#library-row-actions-#{target.id} button[phx-value-n='8']") |> render_click()
    refute has_element?(only, "#library-track-#{target.id}")
    assert_push_event(only, "library-rating-focus", %{id: nil})
  end

  test "row action disclosures expose their controls only while open", %{conn: conn} do
    track = insert(:track, status: :present, tag_title: "Sina", genre_folder: "mpb")
    {:ok, view, _html} = live(conn, ~p"/")

    for kind <- ["row", "folder"] do
      trigger = "#library-#{kind}-trigger-#{track.id}"
      popover = "library-#{kind}-actions-#{track.id}"

      assert has_element?(view, trigger <> "[aria-expanded=false]")
      refute has_element?(view, "#" <> popover)

      view |> element(trigger) |> render_click()
      assert has_element?(view, trigger <> "[aria-expanded=true][aria-controls=#{popover}]")
      assert has_element?(view, "#" <> popover <> "[role=group][phx-mounted][phx-remove]")

      render_click(view, "close_#{kind}_menu")
      assert has_element?(view, trigger <> "[aria-expanded=false]")
      refute has_element?(view, "#" <> popover)
    end
  end

  test "sort header names its active direction and next action", %{conn: conn} do
    insert(:track, status: :present, tag_title: "Sina")
    {:ok, view, _html} = live(conn, ~p"/")

    title_sort = "#library-rows button[phx-click=sort][phx-value-by=artist]"
    assert has_element?(view, title_sort <> ~s([aria-label="Faixa, ordem crescente. Inverter."]))
    view |> element(title_sort) |> render_click()

    assert has_element?(
             view,
             title_sort <> ~s([aria-label="Faixa, ordem decrescente. Inverter."])
           )
  end

  test "notebook filter sections preserve current filters when switching or collapsing", %{
    conn: conn
  } do
    insert(:track, status: :present, tag_title: "Sina", bpm_manual: 120)
    {:ok, view, _html} = live(conn, ~p"/")

    collection = "#library-filter-section-collection"
    mix = "#library-filter-section-mix"
    toggle = "#library-desktop-filter-toggle"

    assert has_element?(view, collection <> "[aria-pressed=true]")
    assert has_element?(view, "#library-filter-panel[data-section=collection]")
    view |> element(mix) |> render_click()
    assert has_element?(view, mix <> "[aria-pressed=true]")
    assert has_element?(view, "#library-filter-panel[data-section=mix]")

    view |> form("#library-filters", %{bpm_min: "100"}) |> render_change()
    assert has_element?(view, "#library-remove-bpm")

    view |> element(collection) |> render_click()
    assert has_element?(view, collection <> "[aria-pressed=true]")
    assert has_element?(view, "#library-remove-bpm")

    view |> element(toggle) |> render_click()
    assert has_element?(view, toggle <> "[aria-expanded=false]")
    view |> element(toggle) |> render_click()
    assert has_element?(view, toggle <> "[aria-expanded=true]")
    assert has_element?(view, "#library-remove-bpm")
  end

  test "native library selectors reserve the same control height on all browsers", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#library-sort-field.h-8")
    view |> element("#library-wheel-toggle") |> render_click()
    assert has_element?(view, "#library-wheel-code.h-8")
  end

  test "lists present tracks and filters by genre", %{conn: conn} do
    insert(:track,
      status: :present,
      genre_folder: "mpb",
      tag_title: "Sina",
      tag_artist: "Djavan",
      norm_artist: "djavan"
    )

    insert(:track,
      status: :present,
      genre_folder: "forro_roots",
      tag_title: "Asa Branca",
      tag_artist: "Gonzaga",
      norm_artist: "gonzaga"
    )

    recorte =
      insert(:track,
        status: :present,
        tag_title: "Perdida no Set",
        source_playlist: "recorte",
        rel_path: "_Inbox/recorte.mp3"
      )

    {:ok, view, html} = live(conn, ~p"/")
    assert html =~ "Biblioteca"
    assert html =~ "Sina"
    assert html =~ "Asa Branca"

    assert has_element?(
             view,
             ~s(#library-track-#{recorte.id} [role=img][aria-label="Recorte — gravada por você a partir de um set importado"][title] .hero-scissors)
           )

    assert has_element?(view, "button[phx-click=toggle_gold_filter]", "Ouro")
    assert has_element?(view, "button[phx-click=toggle_gold_filter] .hero-star-solid")

    filtered = view |> element("button[phx-value-key='mpb']") |> render_click()
    assert filtered =~ "Sina"
    refute filtered =~ "Asa Branca"
  end

  test "the compact menu controls the same destinations as the desktop rail", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             "button[aria-expanded=false][aria-controls=app-destinations]",
             "Menu"
           )

    assert has_element?(view, "nav img[src='/images/logo.svg'][alt='']")

    for path <- ["/", "/set", "/discotecagem", "/painel", "/ajustes"] do
      assert has_element?(view, "#app-destinations a[href='#{path}']")
    end

    assert has_element?(view, "#app-destinations a[aria-current=page]", "Biblioteca")
  end

  test "renders the grouped, collapsible navigation rail", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/")

    # Workflow grouping (Coleção → Curadoria → Sistema)
    assert html =~ "Coleção"
    assert html =~ "Curadoria"
    assert html =~ "Sistema"

    # Every route stays reachable from the rail
    for href <- ~w(/ /set /painel /importados /revisao /dedup /generos /jobs) do
      assert html =~ ~s(href="#{href}")
    end

    # Collapse toggle + accessibility hooks
    assert html =~ "data-nav-toggle"
    assert html =~ ~s(aria-label="Navegação principal")
    assert html =~ ~s(aria-label="Recolher menu lateral")
    assert html =~ ~s(aria-label="Expandir menu lateral")
    # Active route marks itself for assistive tech, nothing renders aria-current="false"
    assert html =~ ~s(aria-current="page")
    refute html =~ ~s(aria-current="false")
  end

  test "library rows can play in the global player and still link to the track", %{conn: conn} do
    track = insert(:track, status: :present, tag_title: "Sina", tag_artist: "Djavan")

    {:ok, view, html} = live(conn, ~p"/")

    assert html =~ "beatgrid:play"
    assert html =~ "#player-audio"

    assert has_element?(
             view,
             "a[href='#{~p"/track/#{track.id}?#{%{library: LibraryNavigation.focus_path("/", track.id)}}"}']",
             "Sina"
           )

    refute html =~ ~s(<a href="/track/#{track.id}" class="contents">)
  end

  test "an exact imported track URL finds only the identified copy and retains the library return path",
       %{conn: conn} do
    first =
      insert(:track,
        status: :present,
        tag_artist: "Djavan",
        tag_title: "Sina",
        rel_path: "MPB/Sina.mp3",
        filename: "Sina.mp3"
      )

    chosen =
      insert(:track,
        status: :present,
        tag_artist: "Djavan",
        tag_title: "Sina",
        rel_path: "_Inbox/Sina.mp3",
        filename: "Sina.mp3"
      )

    library = ~p"/?#{%{search: chosen.id}}"
    {:ok, view, html} = live(conn, library)

    assert html =~ "1 faixa"
    assert has_element?(view, "#library-track-#{chosen.id}", "_Inbox/Sina.mp3")
    refute has_element?(view, "#library-track-#{first.id}")
    assert has_element?(view, "#library-search input[value='#{chosen.id}']")

    assert has_element?(
             view,
             "a[href='#{~p"/track/#{chosen.id}?#{%{library: LibraryNavigation.focus_path(library, chosen.id)}}"}']",
             "Sina"
           )
  end

  test "filter and sort changes travel in the URL and restore the same result on reentry", %{
    conn: conn
  } do
    first =
      insert(:track,
        status: :present,
        genre_folder: "mpb",
        tag_title: "Sina",
        tag_artist: "Djavan",
        bpm_manual: 90
      )

    chosen =
      insert(:track,
        status: :present,
        genre_folder: "mpb",
        tag_title: "Flor de Lis",
        tag_artist: "Djavan",
        bpm_manual: 100
      )

    insert(:track,
      status: :present,
      genre_folder: "forro_roots",
      tag_title: "Asa Branca",
      tag_artist: "Gonzaga"
    )

    {:ok, view, _html} = live(conn, ~p"/")

    view |> form("#library-search", %{search: "Djavan"}) |> render_change()
    assert_patch(view, ~p"/?#{%{search: "Djavan"}}")
    view |> element("button[phx-value-key='mpb']") |> render_click()
    assert_patch(view, ~p"/?#{%{genre_folder: "mpb", search: "Djavan"}}")
    view |> element("button[phx-click=sort][phx-value-by=bpm]", "BPM") |> render_click()
    _ascending = assert_patch(view)
    view |> element("button[phx-click=sort][phx-value-by=bpm]", "BPM") |> render_click()
    path = assert_patch(view)

    assert URI.decode_query(URI.parse(path).query) == %{
             "genre_folder" => "mpb",
             "search" => "Djavan",
             "sort" => "bpm",
             "dir" => "desc"
           }

    {:ok, reentered, html} = live(conn, path)
    assert before?(html, ~s(id="library-track-#{chosen.id}"), ~s(id="library-track-#{first.id}"))
    assert has_element?(reentered, "#library-search input[value=Djavan]")
    assert has_element?(reentered, "#library-remove-genre_folder")

    assert has_element?(
             reentered,
             "a[href='#{~p"/track/#{chosen.id}?#{%{library: LibraryNavigation.focus_path(path, chosen.id)}}"}']"
           )

    refute html =~ "Asa Branca"
  end

  test "matching titles display their distinct files in search results", %{conn: conn} do
    first = insert(:track, tag_artist: "Djavan", tag_title: "Sina", rel_path: "MPB/Sina.mp3")
    second = insert(:track, tag_artist: "Djavan", tag_title: "Sina", rel_path: "_Inbox/Sina.mp3")
    {:ok, view, _html} = live(conn, ~p"/?#{%{search: "Sina"}}")
    assert has_element?(view, "#library-track-#{first.id}", "MPB/Sina.mp3")
    assert has_element?(view, "#library-track-#{second.id}", "_Inbox/Sina.mp3")
  end

  test "malformed URL filters are ignored rather than crashing or escaping the library", %{
    conn: conn
  } do
    insert(:track, tag_title: "Sobrevive")

    {:ok, view, _html} =
      live(
        conn,
        ~p"/?#{%{confidence: "not_an_atom", camelot: "0Z", dir: "bad", sort: "bad", rating_min: "invalid", gold: "false"}}"
      )

    assert render(view) =~ "Sobrevive"
    refute has_element?(view, "#library-active-filters")
  end

  test "shows the empty state when filters match nothing", %{conn: conn} do
    insert(:track,
      status: :present,
      genre_folder: "mpb",
      tag_artist: "Djavan",
      norm_artist: "djavan"
    )

    {:ok, view, _html} = live(conn, ~p"/")
    html = view |> form("header form", %{search: "zzzznomatch"}) |> render_change()
    assert html =~ "Nenhuma faixa com esses filtros"
  end

  test "empty collection offers import and row actions expose the track name", %{conn: conn} do
    {:ok, empty_view, _} = live(conn, ~p"/")
    assert has_element?(empty_view, "#library-rows a[href='/importados?origem=local']")

    insert(:track, tag_title: "Sina", status: :present)
    {:ok, view, _} = live(conn, ~p"/")
    assert has_element?(view, "button[aria-label='Ações de Sina']")
    assert has_element?(view, "button[aria-label='Selecionar Sina']")
  end

  describe "sortable headers" do
    test "clicking the BPM header sorts the rows by effective bpm", %{conn: conn} do
      fast_song = insert(:soundcharts_song, tempo_bpm: 150.0)
      slow_song = insert(:soundcharts_song, tempo_bpm: 90.0)

      insert(:track,
        status: :present,
        tag_title: "Fast",
        tag_artist: "ZZ",
        norm_artist: "zz",
        norm_title: "fast",
        soundcharts_song_id: fast_song.id
      )

      insert(:track,
        status: :present,
        tag_title: "Slow",
        tag_artist: "AA",
        norm_artist: "aa",
        norm_title: "slow",
        soundcharts_song_id: slow_song.id
      )

      {:ok, view, html} = live(conn, ~p"/")
      # default sort is by artist asc → "Slow" (AA) before "Fast" (ZZ)
      assert before?(html, "Slow", "Fast")

      # clicking BPM sorts ascending → slow (90) before fast (150)
      asc = view |> element("#library-rows button[phx-value-by='bpm']") |> render_click()
      assert before?(asc, "Slow", "Fast")

      # clicking BPM again toggles to descending → fast (150) before slow (90)
      desc = view |> element("#library-rows button[phx-value-by='bpm']") |> render_click()
      assert before?(desc, "Fast", "Slow")
    end
  end

  test "search and rating keep each other's criteria when either form changes", %{conn: conn} do
    for {title, artist, rating} <- [
          {"Sina", "Djavan", 8},
          {"Oceano", "Djavan", 3},
          {"Romaria", "Elis", 9}
        ] do
      insert(:track,
        status: :present,
        tag_title: title,
        tag_artist: artist,
        norm_artist: String.downcase(artist),
        norm_title: String.downcase(title),
        rating: rating
      )
    end

    {:ok, view, _html} = live(conn, ~p"/")
    view |> form("#library-search", %{search: "Djavan"}) |> render_change()
    view |> form("#library-filters", %{rating_min: "7"}) |> render_change()

    assert has_element?(view, "#library-rows", "Sina")
    refute has_element?(view, "#library-rows", "Oceano")
    refute has_element?(view, "#library-rows", "Romaria")
    assert has_element?(view, "#library-search input[value=Djavan]")

    view |> form("#library-search", %{search: ""}) |> render_submit()
    assert has_element?(view, "#library-rows", "Romaria")
    refute has_element?(view, "#library-rows", "Oceano")

    view |> form("#library-filters", %{rating_min: ""}) |> render_change()
    assert has_element?(view, "#library-rows", "Oceano")
  end

  test "closed filters expose criteria and removing one preserves search and the others", %{
    conn: conn
  } do
    for {title, artist, folder, rating} <- [
          {"Sina", "Djavan", "mpb", 8},
          {"Oceano", "Djavan", "mpb", 3},
          {"Flor", "Djavan", "forro_roots", 8},
          {"Romaria", "Elis", "mpb", 9}
        ] do
      insert(:track,
        tag_title: title,
        tag_artist: artist,
        norm_artist: String.downcase(artist),
        norm_title: String.downcase(title),
        genre_folder: folder,
        rating: rating
      )
    end

    {:ok, view, _html} = live(conn, ~p"/")
    view |> form("#library-search", %{search: "Djavan"}) |> render_change()
    refute has_element?(view, "#library-active-filters")
    view |> element("#library-filter-toggle") |> render_click()
    view |> element("#library-filter-panel button[phx-value-key=mpb]") |> render_click()
    view |> form("#library-filters", %{rating_min: "7", rating_max: "9"}) |> render_change()
    view |> element("#library-filter-toggle") |> render_click()

    assert has_element?(view, "#library-filter-toggle[aria-expanded=false]")
    assert has_element?(view, "#library-remove-genre_folder", "MPB")
    assert has_element?(view, "#library-remove-rating", "Nota 7–9")
    assert has_element?(view, "#library-rows", "Sina")
    refute has_element?(view, "#library-rows", "Oceano")
    refute has_element?(view, "#library-rows", "Flor")

    view |> element("#library-remove-rating") |> render_click()
    refute has_element?(view, "#library-remove-rating")
    assert has_element?(view, "#library-rows", "Oceano")
    refute has_element?(view, "#library-rows", "Flor")
    assert has_element?(view, "#library-remove-genre_folder", "MPB")

    view |> element("#library-remove-genre_folder") |> render_click()
    refute has_element?(view, "#library-active-filters")
    assert has_element?(view, "#library-rows", "Flor")
    refute has_element?(view, "#library-rows", "Romaria")
    render_click(view, "remove_filter", %{"filter" => "search"})
    assert has_element?(view, "#library-search input[value=Djavan]")
    refute has_element?(view, "#library-rows", "Romaria")
  end

  test "range and Camelot summaries remove their paired constraints independently", %{conn: conn} do
    for {title, key, bpm} <- [
          {"Referência", "8A", 110},
          {"Vizinha", "8B", 118},
          {"Distante", "3B", 118},
          {"Rápida", "8A", 140}
        ] do
      insert(:track,
        tag_title: title,
        rating: 8,
        soundcharts_song: build(:soundcharts_song, camelot: key, tempo_bpm: bpm, energy: 0.6)
      )
    end

    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#library-filter-toggle") |> render_click()

    view
    |> form("#library-filters", %{
      rating_min: "0",
      energy_max: "72",
      bpm_min: "105",
      bpm_max: "125"
    })
    |> render_change()

    view |> element("#library-wheel-toggle") |> render_click()
    view |> element("input[phx-click=toggle_camelot_compatible]") |> render_click()
    refute has_element?(view, "#library-remove-camelot")
    view |> form("#library-wheel-choice", %{code: "8A"}) |> render_change()
    render_keydown(view, "close_tom_wheel", %{"key" => "Escape"})
    view |> element("#library-filter-toggle") |> render_click()

    assert has_element?(view, "#library-remove-rating", "Nota ≥ 0")
    assert has_element?(view, "#library-remove-energy", "Energia ≤ 72")
    assert has_element?(view, "#library-remove-bpm", "BPM 105–125")
    assert has_element?(view, "#library-remove-camelot", "Tom 8A + compatíveis")
    assert has_element?(view, "#library-rows", "Vizinha")
    refute has_element?(view, "#library-rows", "Distante")
    refute has_element?(view, "#library-rows", "Rápida")

    view |> element("#library-remove-bpm") |> render_click()
    refute has_element?(view, "#library-remove-bpm")
    assert has_element?(view, "#library-rows", "Rápida")
    refute has_element?(view, "#library-rows", "Distante")

    view |> element("#library-remove-camelot") |> render_click()
    refute has_element?(view, "#library-remove-camelot")
    assert has_element?(view, "#library-rows", "Distante")
    assert has_element?(view, "#library-remove-energy", "Energia ≤ 72")
    assert has_element?(view, "#library-remove-rating", "Nota ≥ 0")
    view |> element("#library-filter-toggle") |> render_click()
    view |> element("#library-wheel-toggle") |> render_click()

    refute has_element?(
             view,
             "#library-wheel input[phx-click=toggle_camelot_compatible][checked]"
           )
  end

  test "tag, confidence, gold and unclassified chips reflect and release their criteria", %{
    conn: conn
  } do
    tag = "Pico da pista — repertório de sábado"

    for {title, attrs} <- [
          {"Referência", []},
          {"Sem tag", [tags: []]},
          {"Sem confiança", [sc_match_confidence: :low]},
          {"Sem ouro", [gold_status: nil]},
          {"Classificada", [genre_folder: "mpb"]}
        ] do
      insert(
        :track,
        Keyword.merge(
          [
            tag_title: title,
            tags: [tag],
            sc_match_confidence: :high,
            gold_status: :confirmed
          ],
          attrs
        )
      )
    end

    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("button[phx-value-tag]", tag) |> render_click()
    view |> element("button[phx-value-level=high]") |> render_click()
    view |> element("button[phx-click=toggle_gold_filter]") |> render_click()
    view |> element("button[phx-click=toggle_unclassified]") |> render_click()

    for {group, label, title} <- [
          {"tag", "Tag: #{tag}", "Sem tag"},
          {"confidence", "Confiança alta", "Sem confiança"},
          {"gold", "Ouro", "Sem ouro"},
          {"unclassified", "Não classificadas", "Classificada"}
        ] do
      assert has_element?(view, "#library-rows", "Referência")
      assert has_element?(view, "#library-remove-#{group}", label)
      refute has_element?(view, "#library-rows", title)
      view |> element("#library-remove-#{group}") |> render_click()
      assert has_element?(view, "#library-rows", title)
      refute has_element?(view, "#library-remove-#{group}")
    end

    refute has_element?(view, "#library-active-filters")
  end

  describe "extended filter rail" do
    test "the key dialog lets a keyboard user choose and clear every Camelot key", %{conn: conn} do
      for {title, key} <- [{"Sina", "8A"}, {"Romaria", "9A"}] do
        insert(:track,
          tag_title: title,
          status: :present,
          soundcharts_song: build(:soundcharts_song, camelot: key)
        )
      end

      {:ok, view, _html} = live(conn, ~p"/")
      view |> element("#library-wheel-toggle") |> render_click()
      assert has_element?(view, "#library-wheel[role=dialog][aria-modal=true][phx-key=Escape]")

      for n <- 1..12, mode <- ~w(A B) do
        assert has_element?(view, ~s|#library-wheel-code option[value="#{n}#{mode}"]|)
      end

      choice = form(view, "#library-wheel-choice", %{code: "8A"})
      render_change(choice)
      render_change(choice)
      assert has_element?(view, "#library-rows", "Sina")
      refute has_element?(view, "#library-rows", "Romaria")

      view |> form("#library-wheel-choice", %{code: ""}) |> render_change()
      assert has_element?(view, "#library-rows", "Romaria")
      render_keydown(view, "close_tom_wheel", %{"key" => "Escape"})
      refute has_element?(view, "#library-wheel")
      assert has_element?(view, "#library-wheel-toggle[aria-expanded=false]")
    end

    test "the Tom wheel filters by the clicked key and widens to compatibles", %{conn: conn} do
      insert(:track,
        status: :present,
        tag_title: "Keep",
        tag_artist: "Keeper",
        norm_artist: "keeper",
        soundcharts_song: build(:soundcharts_song, camelot: "8A")
      )

      insert(:track,
        status: :present,
        tag_title: "Neighbor",
        tag_artist: "Near",
        norm_artist: "near",
        soundcharts_song: build(:soundcharts_song, camelot: "8B")
      )

      insert(:track,
        status: :present,
        tag_title: "Drop",
        tag_artist: "Dropper",
        norm_artist: "dropper",
        soundcharts_song: build(:soundcharts_song, camelot: "3B")
      )

      {:ok, view, _html} = live(conn, ~p"/")
      view |> element("button[phx-click=toggle_tom_wheel]") |> render_click()

      # Click the 8A wedge: only 8A matches; 8B (a neighbor) and 3B are out.
      html = view |> element(~s|path[phx-value-code="8A"]|) |> render_click()
      assert html =~ "Keep"
      refute html =~ "Neighbor"
      refute html =~ "Drop"

      # Toggle "incluir compatíveis": 8B (neighbor of 8A) joins; 3B stays out.
      html_2 = view |> element("input[phx-click=toggle_camelot_compatible]") |> render_click()
      assert html_2 =~ "Keep"
      assert html_2 =~ "Neighbor"
      refute html_2 =~ "Drop"
    end

    test "an energy minimum narrows to high-energy tracks", %{conn: conn} do
      hot = insert(:soundcharts_song, energy: 0.8)
      cold = insert(:soundcharts_song, energy: 0.2)

      insert(:track,
        status: :present,
        tag_title: "Hot",
        tag_artist: "Heater",
        norm_artist: "heater",
        soundcharts_song_id: hot.id
      )

      insert(:track,
        status: :present,
        tag_title: "Cold",
        tag_artist: "Cooler",
        norm_artist: "cooler",
        soundcharts_song_id: cold.id
      )

      {:ok, view, _html} = live(conn, ~p"/")
      html = view |> form("#library-filters", %{energy_min: "50"}) |> render_change()

      assert html =~ "Hot"
      refute html =~ "Cold"
    end

    test "a maximum rating narrows to low-rated tracks", %{conn: conn} do
      insert(:track,
        status: :present,
        tag_title: "Cheap",
        tag_artist: "Low",
        norm_artist: "low",
        rating: 3
      )

      insert(:track,
        status: :present,
        tag_title: "Pricey",
        tag_artist: "High",
        norm_artist: "high",
        rating: 9
      )

      {:ok, view, _html} = live(conn, ~p"/")
      html = view |> form("#library-filters", %{rating_max: "5"}) |> render_change()

      assert html =~ "Cheap"
      refute html =~ "Pricey"
    end

    test "clicking a tag chip narrows to tracks carrying that tag", %{conn: conn} do
      insert(:track,
        status: :present,
        tag_title: "Tagged",
        tag_artist: "Withtag",
        norm_artist: "withtag",
        tags: ["abertura"]
      )

      insert(:track,
        status: :present,
        tag_title: "Plain",
        tag_artist: "Notag",
        norm_artist: "notag",
        tags: []
      )

      {:ok, view, html} = live(conn, ~p"/")
      # The chip is rendered because the tag exists in the library.
      assert html =~ "abertura"

      filtered = view |> element("button[phx-value-tag='abertura']") |> render_click()
      assert filtered =~ "Tagged"
      refute filtered =~ "Plain"
    end

    test "the 'só não classificadas' toggle shows only unfiled tracks", %{conn: conn} do
      insert(:track,
        status: :present,
        genre_folder: "mpb",
        tag_title: "Filed",
        tag_artist: "Sorted",
        norm_artist: "sorted"
      )

      insert(:track,
        status: :present,
        genre_folder: nil,
        tag_title: "Loose",
        tag_artist: "Inbox",
        norm_artist: "inbox"
      )

      {:ok, view, _html} = live(conn, ~p"/")
      html = view |> element("button[phx-click='toggle_unclassified']") |> render_click()

      assert html =~ "Loose"
      refute html =~ "Filed"
    end
  end

  test "highlights and shows a spinning disc on the currently-playing track", %{conn: conn} do
    a = insert(:track, status: :present, tag_artist: "A", tag_title: "Aaa")

    {:ok, view, _html} = live(conn, ~p"/")
    refute render(view) =~ "now-playing-disc"

    send(view.pid, {:now_playing, %{track_id: a.id, set_id: nil}})
    html = render(view)

    assert html =~ "now-playing-disc"
    assert html =~ "ring-primary/40"
  end

  test "compact filters reopen with the chosen folder and keep its result in the list", %{
    conn: conn
  } do
    insert(:track, tag_title: "No forró", genre_folder: "forro_roots")
    insert(:track, tag_title: "Na MPB", genre_folder: "mpb")
    {:ok, view, _html} = live(conn, ~p"/")
    toggle = "#library-filter-toggle"

    assert has_element?(
             view,
             "#{toggle}[aria-controls=library-filter-panel][aria-expanded=false]"
           )

    view |> element(toggle) |> render_click()
    assert has_element?(view, "#{toggle}[aria-expanded=true]")
    view |> element("#library-filter-panel button[phx-value-key=mpb]") |> render_click()
    view |> element(toggle) |> render_click()
    assert has_element?(view, "#{toggle}[aria-expanded=false]")
    assert has_element?(view, "#library-rows", "Na MPB")
    refute has_element?(view, "#library-rows", "No forró")

    view |> element(toggle) |> render_click()

    assert has_element?(
             view,
             "#library-filter-panel button[phx-value-key=mpb][aria-pressed=true]"
           )
  end

  test "the table shows the manual BPM/key override, not the Soundcharts value", %{conn: conn} do
    insert(:track,
      status: :present,
      tag_artist: "Override",
      tag_title: "Manual",
      norm_artist: "override",
      soundcharts_song: build(:soundcharts_song, tempo_bpm: 120.0, camelot: "8A"),
      bpm_manual: 132.0,
      camelot_manual: "11A"
    )

    {:ok, _view, html} = live(conn, ~p"/")
    # Each cell renders a single value, so showing 132/11A proves the manual
    # override clause matched ahead of the Soundcharts 120/8A.
    assert html =~ "132"
    assert html =~ "11A"
  end

  test "shows the suggested gain in the Vol. column for a measured track", %{conn: conn} do
    insert(:track,
      status: :present,
      tag_artist: "A",
      tag_title: "Loud",
      loudness_lufs: -20.0,
      true_peak_dbtp: -8.0
    )

    {:ok, _view, html} = live(conn, ~p"/")
    assert html =~ "Vol. dB"
    assert html =~ "+6.0"
    refute html =~ "+6.0 dB"
  end

  test "filtro Ouro mostra só faixas Ouro", %{conn: conn} do
    insert(:track,
      status: :present,
      gold_status: :confirmed,
      tag_title: "Joia Rara",
      norm_title: "joia rara"
    )

    insert(:track, status: :present, tag_title: "Comum", norm_title: "comum")

    {:ok, view, _} = live(conn, ~p"/")
    html = view |> element("button[phx-click=toggle_gold_filter]") |> render_click()

    assert html =~ "Joia Rara"
    refute html =~ "Comum"
  end

  test "a return deep link loads a bounded window around an off-page track and can browse backwards or forwards",
       %{conn: conn} do
    tracks =
      for i <- 1..302 do
        n = String.pad_leading(Integer.to_string(i), 3, "0")
        insert(:track, genre_folder: "mpb", norm_artist: "a#{n}", norm_title: "t#{n}")
      end

    target = Enum.at(tracks, 96)
    earliest = List.last(tracks)
    latest = hd(tracks)
    library = ~p"/?#{%{genre_folder: "mpb", sort: "artist", dir: "desc"}}"
    path = LibraryNavigation.focus_path(library, target.id)
    {:ok, view, html} = live(conn, path)

    assert html =~ "302 faixas"
    assert has_element?(view, "#library-rows[data-return-focus='#{target.id}']")
    assert has_element?(view, "#library-title-#{target.id}.library-return-anchor")

    assert ["library-title-#{target.id}"] ==
             html
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(".library-return-anchor")
             |> LazyHTML.attribute("id")

    refute has_element?(view, "#library-track-#{earliest.id}")
    refute has_element?(view, "#library-track-#{latest.id}")

    row_ids =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#library-rows [id^=library-track-]")
      |> LazyHTML.attribute("id")

    assert length(row_ids) == 200

    # Ordinary navigation can be interrupted by import or operation broadcasts;
    # they must not reset the off-page return window to the first 100 rows.
    for event <- [
          {:import_progress, %{status: :done}},
          {:tracks_moved, %{moved: 1, failed: 0, batch_id: Ecto.UUID.generate()}},
          {:batch_undone, %{batch_id: Ecto.UUID.generate(), undone: 1, failed: 0}}
        ] do
      send(view.pid, event)
      assert has_element?(view, "#library-rows[data-return-focus='#{target.id}']")
      assert has_element?(view, "#library-track-#{target.id}")
      refute has_element?(view, "#library-track-#{earliest.id}")
      refute has_element?(view, "#library-track-#{latest.id}")
    end

    # If edited metadata changes the return target's rank, load its new page
    # instead of reading every page between the old and new positions.
    assert {:ok, renamed} = Tracks.update(target, %{tag_artist: "ZZZ"})
    assert {:ok, 7} = Tracks.set_rating(earliest.id, 7, origin: :track_detail)

    assert has_element?(
             view,
             "#library-rows[data-return-focus='#{target.id}'][data-first-page='1']"
           )

    send(view.pid, {:import_progress, %{status: :done}})

    assert has_element?(
             view,
             "#library-rows[data-return-focus='#{target.id}'][data-first-page='1']"
           )

    assert has_element?(view, "#library-track-#{earliest.id}")
    refute has_element?(view, "#library-previous")
    refute has_element?(view, "#library-track-#{latest.id}")

    assert {:ok, target} = Tracks.update(renamed, %{tag_artist: "A097"})
    send(view.pid, {:import_progress, %{status: :done}})

    assert has_element?(
             view,
             "#library-rows[data-return-focus='#{target.id}'][data-first-page='2']"
           )

    refute has_element?(view, "#library-track-#{earliest.id}")

    view |> element("#library-previous") |> render_click()
    assert has_element?(view, "#library-track-#{earliest.id}")
    assert has_element?(view, "#library-track-#{target.id}")
    refute has_element?(view, "#library-previous")

    render_hook(view, "load_more", %{})
    assert has_element?(view, "#library-track-#{latest.id}")
    refute has_element?(view, "#library-sentinel")

    send(view.pid, {:import_progress, %{status: :done}})
    assert has_element?(view, "#library-track-#{earliest.id}")
    assert has_element?(view, "#library-track-#{latest.id}")
    assert has_element?(view, "#library-rows[data-return-focus='#{target.id}']")

    # A changed target must not widen the active filters merely to retain focus.
    assert {:ok, _} = Tracks.update(target, %{genre_folder: "forro_roots"})
    send(view.pid, {:import_progress, %{status: :done}})
    refute has_element?(view, "#library-rows[data-return-focus]")
    refute has_element?(view, "#library-track-#{target.id}")
    assert has_element?(view, "#library-track-#{earliest.id}")
    refute has_element?(view, "#library-track-#{latest.id}")
  end

  test "a return target outside current filters falls back to the first result without changing filters",
       %{conn: conn} do
    first = insert(:track, genre_folder: "mpb", norm_artist: "a")
    moved = insert(:track, genre_folder: "forro_roots")
    missing = insert(:track, genre_folder: "mpb", status: :missing)
    base = ~p"/?genre_folder=mpb"

    for target <- [moved.id, missing.id, Ecto.UUID.generate()] do
      {:ok, view, _} = live(conn, LibraryNavigation.focus_path(base, target))
      assert has_element?(view, "#library-track-#{first.id}")
      assert has_element?(view, "#library-remove-genre_folder")
      refute has_element?(view, "#library-rows[data-return-focus]")
      refute has_element?(view, "#library-previous")
    end
  end

  test "paged selection spans every result, survives sorting and excludes tracks outside a changed filter",
       %{conn: conn} do
    tracks =
      for i <- 1..101 do
        n = String.pad_leading(Integer.to_string(i), 3, "0")

        insert(:track,
          status: :present,
          tag_artist: "A#{n}",
          tag_title: "T#{n}",
          norm_artist: "a#{n}",
          norm_title: "t#{n}"
        )
      end

    {:ok, view, html} = live(conn, ~p"/")
    first = List.first(tracks)
    last = List.last(tracks)
    assert html =~ "101 faixas"
    assert has_element?(view, "#library-track-#{first.id}")
    refute has_element?(view, "#library-track-#{last.id}")
    assert html =~ "Carregar mais faixas"

    # Selecting all includes the not-yet-loaded page.
    view
    |> element("#library-track-#{first.id} button[phx-click=toggle_select]")
    |> render_click()

    html = view |> element("#library-batch-bar button[phx-click=select_all]") |> render_click()
    assert html =~ "101 selecionadas"
    assert has_element?(view, "#library-batch-bar")

    html = render_hook(view, "load_more", %{})

    assert has_element?(
             view,
             "#library-track-#{last.id} button[phx-click=toggle_select][aria-pressed=true]"
           )

    assert has_element?(
             view,
             "#library-track-#{last.id} button[phx-click=toggle_select] .hero-check-mini"
           )

    refute html =~ "Carregar mais faixas"

    # Sorting reloads page 1 in the inverse order without losing off-page selections.
    view |> element("button[phx-click=sort][phx-value-by=artist]", "Faixa") |> render_click()
    assert render(view) =~ "101 selecionadas"
    refute has_element?(view, "#library-track-#{first.id}")

    # The new exact result contains the initially off-page selection only.
    html = view |> form("#library-search", %{search: first.id}) |> render_change()
    assert html =~ "1 selecionada"
    assert html =~ "100 faixas saíram da seleção por não estarem mais nos resultados."

    assert has_element?(
             view,
             "#library-track-#{first.id} button[phx-click=toggle_select][aria-pressed=true]"
           )

    refute has_element?(view, "#library-track-#{last.id}")
    # A stale event from an earlier result cannot add a hidden track again.
    render_click(view, "toggle_select", %{"id" => last.id})
    assert render(view) =~ "1 selecionada"
  end

  test "a hostile sort column is ignored, never crashes the view", %{conn: conn} do
    insert(:track, status: :present, tag_title: "Sobrevive")

    {:ok, view, _html} = live(conn, ~p"/")

    render_click(view, "sort", %{"by" => "not_an_existing_atom_xyz"})
    render_click(view, "sort", %{"by" => "delete"})

    assert render(view) =~ "Sobrevive"
  end

  # True if `a` appears before `b` in the rendered HTML.
  defp before?(html, a, b) do
    ia = :binary.match(html, a) |> elem(0)
    ib = :binary.match(html, b) |> elem(0)
    ia < ib
  end
end
