defmodule BeatgridWeb.MixesLiveTest do
  use BeatgridWeb.ConnCase, async: true, oban: true

  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  alias Beatgrid.Workers.{MixAnalyzeWorker, MixDownloadWorker}

  test "the recording search follows each entry into detail, including a filter change", %{
    conn: conn
  } do
    mix = insert(:mix, title: "Baile da Aurora", status: :ready)
    insert(:mix_segment, mix: mix, position: 0, title: nil)
    other = insert(:mix, title: "Baile do Cais", status: :ready)
    insert(:mix_segment, mix: other, position: 0, title: nil)

    {:ok, view, _} = live(conn, ~p"/sets-online?revisao=sem_titulo")
    view |> form("#mix-search", query: "aurora") |> render_change()
    index = ~p"/sets-online?busca=aurora&revisao=sem_titulo"
    assert_patch(view, index)
    refute has_element?(view, "#recorded-mix-#{other.id}")

    path = ~p"/sets-online/#{mix.id}?busca=aurora&lista=sem_titulo"
    assert has_element?(view, "#recorded-mix-#{mix.id} a[href='#{path}']")

    for state <- ["biblioteca", "fora"] do
      assert has_element?(view, "#mix-situation-#{mix.id} a[href='#{path}&situacao=#{state}']")
    end

    review = ~p"/sets-online/#{mix.id}?busca=aurora&revisao=sem_titulo"
    assert has_element?(view, "#review-recording-#{mix.id}[href='#{review}']")
    {:ok, detail, _} = live(recycle(conn), review)
    detail |> element("#mix-filter-all") |> render_click()
    assert_patch(detail, path)
    {:ok, restored, _} = live(recycle(conn), path)
    assert has_element?(restored, "#mix-filter-all[aria-current=true]")
    assert has_element?(restored, "#mix-back-recordings[href='#{index}']")

    view |> element("#recordings-all-filter") |> render_click()
    assert_patch(view, ~p"/sets-online?busca=aurora")
    view |> element("#mix-search-clear") |> render_click()
    assert_patch(view, ~p"/sets-online")
    assert has_element?(view, "#recorded-mix-#{other.id}")
  end

  test "the review queue opens the first untitled segment in running order and follows edits", %{
    conn: conn
  } do
    mix = insert(:mix, title: "Baile da Aurora", status: :ready)
    complete = insert(:mix, title: "Baile já revisado", status: :ready)
    insert(:mix_segment, mix: complete, position: 0, title: "Xote")
    insert(:mix_segment, mix: mix, position: 4, title: nil)
    first = insert(:mix_segment, mix: mix, position: 1, title: "  ", artist: "Marinês")
    insert(:mix, title: "Em análise", status: :analyzing)

    {:ok, view, _} = live(conn, ~p"/sets-online")
    assert has_element?(view, "#recorded-mix-#{complete.id}")
    view |> element("#recordings-review-filter") |> render_click()
    assert_patch(view, ~p"/sets-online?revisao=sem_titulo")
    assert has_element?(view, "#recordings-review-filter[aria-current=true]")
    refute has_element?(view, "#recorded-mix-#{complete.id}")
    refute has_element?(view, "#recorded-mixes article", "Em análise")

    link = "#review-recording-#{mix.id}"
    assert has_element?(view, "#{link}[aria-label^='Revisar 2 faixas sem título']", "2")
    review_path = ~p"/sets-online/#{mix.id}?revisao=sem_titulo"
    assert has_element?(view, "#{link}[href='#{review_path}']")
    {:ok, detail, _} = live(recycle(conn), review_path)
    assert has_element?(detail, "#segment-name-#{first.id}[phx-mounted]")
    assert has_element?(detail, "#mix-filter-sem_titulo[aria-current=true]")
    assert has_element?(detail, "#mix-back-recordings[href='/sets-online?revisao=sem_titulo']")
    view |> form("#mix-search", query: "Sem correspondência") |> render_change()
    refute has_element?(view, link)
    view |> element("#mix-search-clear") |> render_click()
    assert has_element?(view, link)

    first |> Ecto.Changeset.change(title: "Xote da Aurora") |> Beatgrid.Repo.update!()
    send(view.pid, {:mix_progress, %{mix_id: mix.id}})
    assert has_element?(view, "#{link}[aria-label^='Revisar 1 faixa sem título']", "1")
    {:ok, updated_detail, _} = live(recycle(conn), review_path)
    refute has_element?(updated_detail, "#segment-name-#{first.id}")
    assert has_element?(updated_detail, "[data-seg] input[data-seg-name][phx-mounted]")
    view |> element("#recordings-all-filter") |> render_click()
    assert_patch(view, ~p"/sets-online")
    assert has_element?(view, "#recorded-mix-#{complete.id}")
  end

  test "lists mixes and renders the import box", %{conn: conn} do
    insert(:mix, title: "Awakenings 2024", dj: "DJ X", status: :ready)

    {:ok, _view, html} = live(conn, ~p"/sets-online")

    assert html =~ "Sets gravados"
    assert html =~ "Awakenings 2024"
    assert html =~ "DJ X"
    assert html =~ "Importar"
  end

  test "lists investigation metadata for imported mixes", %{conn: conn} do
    track = insert(:track, status: :present)

    mix =
      insert(:mix,
        title: "Long Forró Research",
        dj: "DJ Roots",
        source_url: "https://soundcloud.com/dj-roots/long-forro-research",
        duration_ms: 10_800_000,
        status: :ready
      )

    insert(:mix_segment,
      mix: mix,
      position: 0,
      start_ms: 0,
      end_ms: 120_000,
      matched_track_id: track.id
    )

    insert(:mix_segment, mix: mix, position: 1, start_ms: 120_000, end_ms: 240_000)

    {:ok, _view, html} = live(conn, ~p"/sets-online")

    assert html =~ "Long Forró Research"
    assert html =~ "DJ Roots"
    assert html =~ "soundcloud.com/dj-roots/long-forro-research"
    assert html =~ "3:00:00"
    assert html =~ "Faixas"
    assert html =~ "Situação das faixas"
    assert html =~ "Na biblioteca"
  end

  test "each recording shows its three situations as counts that open the filtered detail", %{
    conn: conn
  } do
    track = insert(:track, status: :present)
    mix = insert(:mix, title: "Baile da Aurora", status: :ready)
    paid = ~U[2026-11-01 10:00:00Z]

    insert(:mix_segment, mix: mix, position: 0, title: "Tenho", matched_track_id: track.id)
    insert(:mix_segment, mix: mix, position: 1, title: "Falta", audd_attempted_at: paid)
    insert(:mix_segment, mix: mix, position: 2, title: "Falta outra")
    insert(:mix_segment, mix: mix, position: 3, title: nil, audd_attempted_at: paid)
    empty = insert(:mix, title: "Ainda sem faixas", status: :analyzing)

    {:ok, view, _html} = live(conn, ~p"/sets-online")
    cell = "#mix-situation-#{mix.id}"

    for {state, param, count} <- [{"in_library", "biblioteca", "1"}, {"missing", "fora", "2"}] do
      assert has_element?(view, ~s|#{cell} [data-state=#{state}][style="flex-grow:#{count}"]|)

      assert has_element?(
               view,
               ~s|#{cell} a[href="/sets-online/#{mix.id}?situacao=#{param}"]|,
               count
             )
    end

    assert has_element?(view, ~s|#{cell} [data-state=untitled][style="flex-grow:1"]|)
    assert has_element?(view, "#review-recording-#{mix.id}", "1")
    # AudD: queries already paid over the recording's tracks.
    assert has_element?(view, "#recorded-mix-#{mix.id} dl > div:nth-child(3) > dd", "2/4")
    assert has_element?(view, "#mix-situation-#{empty.id}", "—")
    refute has_element?(view, "#mix-situation-#{empty.id} a")
    assert has_element?(view, "#recordings-legend", "Fora da biblioteca")
  end

  test "recordings that share a title show a handle from their link", %{conn: conn} do
    one =
      insert(:mix,
        title: "Festivalzinho",
        source_url: "https://www.youtube.com/watch?v=ksMusEFzFF4"
      )

    two = insert(:mix, title: "Festivalzinho", source_url: "https://youtu.be/e93f1dISDSU")
    alone = insert(:mix, title: "Único")

    {:ok, view, _html} = live(conn, ~p"/sets-online")
    assert has_element?(view, "#recorded-mix-#{one.id} [data-title-tag]", "ksMusEFzFF4")
    assert has_element?(view, "#recorded-mix-#{two.id} [data-title-tag]", "e93f1dISDSU")
    refute has_element?(view, "#recorded-mix-#{alone.id} [data-title-tag]")
  end

  test "the Para buscar tab lists named tracks missing from the library across recordings", %{
    conn: conn
  } do
    track = insert(:track, status: :present)
    with_audio = insert(:mix, title: "Baile com áudio", audio_path: "/tmp/_Mixes/x.mp3")
    purged = insert(:mix, title: "Baile sem áudio", audio_path: nil)

    wanted =
      insert(:mix_segment,
        mix: with_audio,
        position: 0,
        start_ms: 1_188_000,
        title: "Taieiras",
        artist: "Brazilian & Zé",
        name_source: :fingerprint
      )

    insert(:mix_segment, mix: with_audio, position: 1, title: "Tenho", matched_track_id: track.id)
    insert(:mix_segment, mix: with_audio, position: 2, title: nil)
    typed = insert(:mix_segment, mix: purged, title: "Dança do Bole Bole?", name_source: :manual)

    {:ok, view, _html} = live(conn, ~p"/sets-online")
    assert has_element?(view, "#recordings-wanted-tab", "2")
    view |> element("#recordings-wanted-tab") |> render_click()
    assert_patch(view, ~p"/sets-online?aba=buscar")
    assert has_element?(view, "#recordings-wanted-tab[aria-current=true]")
    refute has_element?(view, "#recordings-scroll")
    refute has_element?(view, "#wanted-tracks", "Tenho")

    row = "#wanted-#{wanted.id}"
    assert has_element?(view, row, "Taieiras")
    assert has_element?(view, row, "Baile com áudio")
    assert has_element?(view, row, "19:48")
    assert has_element?(view, row, "AudD")
    listen = "/sets-online/#{with_audio.id}?t=1188000"
    assert has_element?(view, ~s|#{row} a[href="#{listen}"]|, "Ouvir no set")

    assert has_element?(
             view,
             ~s|#{row} a[href$="search_query=Brazilian+%26+Z%C3%A9+Taieiras"][target=_blank]|,
             "YouTube"
           )

    cut = "/sets-online/#{with_audio.id}?recortar=#{wanted.id}"
    assert has_element?(view, ~s|#{row} a[href="#{cut}"]|, "Recortar")

    assert has_element?(view, "#wanted-#{typed.id}", "manual")
    refute has_element?(view, "#wanted-#{typed.id} a", "Recortar")
    refute has_element?(view, "#wanted-#{typed.id} a", "Ouvir no set")
    assert has_element?(view, "#wanted-#{typed.id}[tabindex='-1']")
    assert has_element?(view, "#wanted-mix-#{purged.id}", "Sem áudio")
    assert has_element?(view, "#wanted-mix-#{purged.id} a", "Abrir gravação")

    Beatgrid.Mixes.link_segment_to_track(wanted, track.id)
    send(view.pid, {:mix_progress, %{mix_id: with_audio.id}})
    refute has_element?(view, row)
    assert has_element?(view, "#recordings-wanted-tab", "1")
  end

  test "searching for a missing song keeps the recording, the offset and a route back", %{
    conn: conn
  } do
    mix =
      insert(:mix,
        title: "Baile do Cais",
        dj: "Ana",
        audio_path: "synthetic.mp3",
        duration_ms: 300_000
      )

    wanted =
      insert(:mix_segment,
        mix: mix,
        title: "Forró na feira",
        artist: "Trio do Norte",
        position: 0,
        start_ms: 60_000,
        end_ms: 120_000
      )

    other =
      insert(:mix_segment,
        mix: mix,
        title: "Outra",
        position: 1,
        start_ms: 120_000,
        end_ms: 180_000
      )

    {:ok, view, _} = live(conn, ~p"/sets-online?aba=buscar")
    query = "norte forro cais"
    view |> form("#mix-search", query: query) |> render_change()
    path = ~p"/sets-online?aba=buscar&q=#{query}"
    assert_patch(view, path)
    assert has_element?(view, "#wanted-#{wanted.id}", "Forró na feira")
    refute has_element?(view, "#wanted-#{other.id}")
    assert has_element?(view, "#recordings-toolbar", "1 de 2 faixas")
    assert has_element?(view, "#wanted-#{wanted.id} [data-interval]")
    listen = ~p"/sets-online/#{mix.id}?q=#{query}&t=60000"
    assert has_element?(view, ~s|#wanted-#{wanted.id} a[href="#{listen}"]|, "Ouvir no set")
    {:ok, detail, _} = live(recycle(conn), listen)
    assert has_element?(detail, ~s|#mix-back-recordings[href="#{path}"]|)
    detail |> element("#mix-filter-fora") |> render_click()
    filtered = assert_patch(detail)
    {:ok, reloaded, _} = live(recycle(conn), filtered)
    assert has_element?(reloaded, ~s|#mix-back-recordings[href="#{path}"]|)
    {:ok, again, _} = live(recycle(conn), path)
    assert has_element?(again, "#mix-query[value='norte forro cais']")
    refute has_element?(again, "#wanted-#{other.id}")
    again |> element("#mix-search-clear") |> render_click()
    assert_patch(again, ~p"/sets-online?aba=buscar")
    assert has_element?(again, "#wanted-#{other.id}")
  end

  test "recording index and detail preserve status, source, clock and coverage contracts", %{
    conn: conn
  } do
    track = insert(:track, status: :present)

    ready =
      insert(:mix,
        status: :ready,
        source: "youtube",
        source_url: "https://youtu.be/recording-contract",
        duration_ms: 10_861_000
      )

    analyzing = insert(:mix, status: :analyzing, duration_ms: 62_000)
    downloading = insert(:mix, status: :downloading, duration_ms: nil)
    {:ok, _} = MixAnalyzeWorker.enqueue(analyzing)
    {:ok, _} = MixDownloadWorker.enqueue(downloading)
    failed = insert(:mix, status: :failed, source: "other", duration_ms: 0)

    for {mix, position, match} <- [
          {ready, 0, track.id},
          {ready, 1, nil},
          {ready, 2, nil},
          {analyzing, 0, nil}
        ] do
      insert(:mix_segment,
        mix: mix,
        position: position,
        start_ms: position * 10_000,
        end_ms: (position + 1) * 10_000,
        matched_track_id: match
      )
    end

    {:ok, index, _html} = live(conn, ~p"/sets-online")

    for {mix, status, tone, source, clock, index_counts, detail_coverage} <- [
          {ready, "Pronto", "green", "Abrir no YouTube", "3:01:01", {1, 0, 2}, "33%"},
          {analyzing, "Analisando…", "primary", "Abrir no SoundCloud", "01:02", {0, 0, 1}, "0%"},
          {downloading, "Baixando…", "primary", "Abrir no SoundCloud", "—", nil, "0%"},
          {failed, "Falhou", "coral", "Abrir gravação original", "00:00", nil, "0%"}
        ] do
      row = "#recorded-mix-#{mix.id}"
      badge = ~s(span[class~="bg-#{tone}/10"][class~="text-#{tone}"])
      source_link = ~s(a[href="#{mix.source_url}"][target=_blank])

      assert has_element?(index, "#{row} #{badge}", status)
      assert has_element?(index, "#{row} #{source_link}", source)
      assert has_element?(index, "#{row} dl > div:first-child > dd", clock)

      case index_counts do
        nil ->
          refute has_element?(index, "#mix-situation-#{mix.id} [style^='flex-grow:']")

        {in_library, missing, untitled} ->
          for {state, count} <- [in_library: in_library, missing: missing, untitled: untitled],
              count > 0 do
            assert has_element?(
                     index,
                     ~s|#mix-situation-#{mix.id} [data-state=#{state}][style="flex-grow:#{count}"]|
                   )
          end
      end

      {:ok, detail, _html} = live(recycle(conn), ~p"/sets-online/#{mix.id}")
      assert has_element?(detail, "header #{badge}", status)
      assert has_element?(detail, "header #{source_link}", source)
      assert has_element?(detail, "dl > div:first-child > dd", clock)
      assert has_element?(detail, "#mix-coverage", detail_coverage)
    end
  end

  test "submitting a SoundCloud URL enqueues a download and shows the new mix", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/sets-online")

    html =
      view
      |> form("#mix-import-form", %{url: "https://soundcloud.com/dj/awesome-set"})
      |> render_submit()

    assert_enqueued(worker: Beatgrid.Workers.MixDownloadWorker)
    assert html =~ "soundcloud.com/dj/awesome-set" or html =~ "Baixando"
  end

  test "imports a youtube url and shows source badge", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/sets-online")
    render_submit(element(view, "#mix-import-form"), %{"url" => "https://youtu.be/a93fldI5DSU"})
    html = render(view)
    assert html =~ "YouTube"
    assert html =~ "Gravação adicionada à fila"
  end

  test "import confirmation links to the new recording even with a search active", %{conn: conn} do
    previous = insert(:mix, title: "Baile anterior", status: :ready)
    {:ok, view, _html} = live(conn, ~p"/sets-online")
    view |> form("#mix-search", query: "Baile anterior") |> render_change()

    url = "https://soundcloud.com/dj/nova-gravacao"
    view |> form("#mix-import-form", url: url) |> render_submit()

    mix = Enum.find(Beatgrid.Mixes.list_mixes(), &(&1.source_url == url))
    assert_enqueued(worker: Beatgrid.Workers.MixDownloadWorker)
    assert has_element?(view, "#mix-query[value='Baile anterior']")
    assert has_element?(view, "#recorded-mix-#{previous.id}")
    refute has_element?(view, "#recorded-mix-#{mix.id}")
    assert has_element?(view, "#mix-import-feedback [role=status]", "Gravação adicionada à fila")

    assert has_element?(
             view,
             "#mix-import-open[href='/sets-online/#{mix.id}']",
             "Abrir ficha"
           )

    result = view |> element("#mix-import-open") |> render_click()
    assert {:ok, _detail, _html} = follow_redirect(result, conn, ~p"/sets-online/#{mix.id}")
  end

  test "existing recording link opens the right detail rather than reimporting", %{conn: conn} do
    url = "https://soundcloud.com/dj/gravacao-existente"
    mix = insert(:mix, title: "Set existente", source_url: url, status: :ready)
    {:ok, view, _html} = live(conn, ~p"/sets-online")
    view |> form("#mix-search", query: "Outro DJ") |> render_change()

    view |> form("#mix-import-form", url: url) |> render_submit()
    refute has_element?(view, "#recorded-mix-#{mix.id}")
    assert has_element?(view, "#mix-query[value='Outro DJ']")
    refute_enqueued(worker: Beatgrid.Workers.MixDownloadWorker)
    assert has_element?(view, "#mix-import-open[href='/sets-online/#{mix.id}']")
    assert has_element?(view, "#mix-import-feedback [role=status]", "Já existe uma gravação")
    assert has_element?(view, "#mix-source-url[value='#{url}']")

    view |> form("#mix-import-form", url: "https://vimeo.com/1") |> render_submit()
    refute has_element?(view, "#mix-import-open")
    assert has_element?(view, "#mix-import-feedback [role=status]", "YouTube ou SoundCloud")
  end

  test "recording title and visible detail action share a single internal link", %{conn: conn} do
    title = String.duplicate("Festival de Forró — ", 9) <> "DJ Raízes"
    url = "https://soundcloud.com/dj/" <> String.duplicate("a", 150)
    mix = insert(:mix, title: title, source_url: url, status: :failed, error: "Falha no download")

    pending =
      insert(:mix,
        title: nil,
        source_url: url <> "-pending",
        status: :downloading
      )

    {:ok, view, _html} = live(conn, ~p"/sets-online")
    row = "#recorded-mix-#{mix.id}"
    detail = "#{row} a[href='/sets-online/#{mix.id}']"

    assert has_element?(view, detail, title)
    assert has_element?(view, detail, "Abrir ficha")
    assert has_element?(view, "#{row} a[href='#{url}'][target=_blank]", "SoundCloud")
    assert has_element?(view, row, "Falha no download")

    assert has_element?(
             view,
             "#recorded-mix-#{pending.id} a[href='/sets-online/#{pending.id}']",
             pending.source_url
           )

    result = view |> element(detail) |> render_click()
    assert {:ok, _detail, _html} = follow_redirect(result, conn, ~p"/sets-online/#{mix.id}")
  end

  test "rejects an unsupported url with a friendly message", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/sets-online")
    render_submit(element(view, "#mix-import-form"), %{"url" => "https://vimeo.com/1"})
    assert render(view) =~ "YouTube ou SoundCloud"
    assert has_element?(view, "input[name=url][value='https://vimeo.com/1']")
  end

  test "the search ignores accents and still finds a pasted link", %{conn: conn} do
    forro = insert(:mix, title: "Forró do Sítio", source_url: "https://youtu.be/aB3-xYz_9")
    other = insert(:mix, title: "Samba na Lapa", source_url: "https://youtu.be/zzz")
    {:ok, view, _html} = live(conn, ~p"/sets-online")

    for query <- ["forro do sitio", "FORRÓ", "youtu.be/aB3-xYz"] do
      view |> form("#mix-search", query: query) |> render_change()
      assert has_element?(view, "#recorded-mix-#{forro.id}"), query
      refute has_element?(view, "#recorded-mix-#{other.id}"), query
    end
  end

  test "searches recordings by title or DJ and can clear the search", %{conn: conn} do
    insert(:mix, title: "Baile de domingo", dj: "DJ Raízes", status: :ready)
    insert(:mix, title: "Outra gravação", dj: "DJ X", status: :ready)

    {:ok, view, _} = live(conn, ~p"/sets-online")
    assert has_element?(view, "#recordings-toolbar #mix-search")
    assert has_element?(view, "#recordings-scroll[role=region]")
    view |> form("#mix-search", query: "raízes") |> render_submit()
    assert has_element?(view, "#recorded-mixes article", "Baile de domingo")
    refute has_element?(view, "#recorded-mixes article", "Outra gravação")
    assert has_element?(view, "#recorded-mixes h2 .sr-only", "1 de 2 gravações")

    assert has_element?(
             view,
             ~s(#mix-search-clear[aria-label="Limpar busca de gravações"])
           )

    view |> element("#mix-search-clear") |> render_click()
    assert has_element?(view, "#recorded-mixes article", "Outra gravação")
  end
end
