defmodule BeatgridWeb.MixLiveTest do
  use BeatgridWeb.ConnCase, async: true, oban: true

  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  alias Beatgrid.Library.Normalize
  alias Beatgrid.Mixes.Segment
  alias Beatgrid.Repo
  alias Beatgrid.Workers.{MixAnalyzeWorker, MixDownloadWorker}

  test "renders the segment timeline with names, BPM, Camelot and the transition map", %{
    conn: conn
  } do
    track = insert(:track, status: :present, tag_artist: "A", tag_title: "One")
    mix = insert(:mix, title: "Live Set", dj: "DJ X", status: :ready)

    insert(:mix_segment,
      mix: mix,
      position: 0,
      start_ms: 0,
      artist: "A",
      title: "One",
      bpm_detected: 124.0,
      camelot_detected: "8A",
      matched_track_id: track.id,
      match_confidence: :high
    )

    insert(:mix_segment,
      mix: mix,
      position: 1,
      start_ms: 270_000,
      artist: "B",
      title: "Two",
      bpm_detected: 126.0,
      camelot_detected: "9A"
    )

    {:ok, view, html} = live(conn, ~p"/sets-online/#{mix.id}")

    assert html =~ "Live Set"
    assert html =~ "A" and html =~ "One" and html =~ "Two"
    assert html =~ "8A" and html =~ "9A"
    # 270_000 ms as mm:ss
    assert html =~ "04:30"
    # matched segment badge
    assert html =~ "Abrir faixa"
    path = "/track/#{track.id}?from=recording&mix_id=#{mix.id}"
    assert has_element?(view, ~s([data-seg] a[href="#{path}"]), "Abrir faixa")
  end

  test "unnamed unmatched segments retain their track number and omit empty YouTube links", %{
    conn: conn
  } do
    mix = insert(:mix, status: :ready)
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0, artist: "Some", title: "Song")
    insert(:mix_segment, mix: mix, position: 1, start_ms: 60_000, artist: nil, title: nil)

    {:ok, _view, html} = live(conn, ~p"/sets-online/#{mix.id}")

    # Only the named, unmatched segment offers a YouTube search.
    assert html =~ "Buscar no YouTube"
    assert html =~ "search_query=Some"
    assert html =~ "Faixa 02 sem título"
    refute html =~ ~s|search_query="|
  end

  test "manual review includes artist-only segments until their title is saved", %{conn: conn} do
    mix = insert(:mix, status: :ready, duration_ms: 180_000)
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0, end_ms: 60_000, title: "Baião")

    unknown =
      insert(:mix_segment,
        mix: mix,
        position: 1,
        start_ms: 60_000,
        end_ms: 120_000,
        artist: "Marinês"
      )

    last = insert(:mix_segment, mix: mix, position: 2, start_ms: 120_000, end_ms: 180_000)

    {:ok, view, _html} = live(conn, ~p"/sets-online/#{mix.id}")
    assert has_element?(view, "#mix-filter-sem_titulo", "2")
    assert has_element?(view, "#mix-segments [data-review-position='1']")
    # An artist typed earlier is kept in the one-line field.
    assert has_element?(view, "#segment-name-#{unknown.id}[value='Marinês - ']")

    view
    |> form("#seg-form-#{unknown.id}", artist: "", title: "Feira de Mangaio")
    |> render_submit()

    assert has_element?(view, "#mix-filter-sem_titulo", "1")
    refute has_element?(view, "#mix-segments [data-review-position='1']")

    view
    |> form("#seg-form-#{last.id}", artist: "Sivuca", title: "")
    |> render_submit()

    assert has_element?(view, "#mix-filter-sem_titulo", "1")

    view
    |> form("#seg-form-#{last.id}", artist: "Sivuca", title: "Baião da feira")
    |> render_submit()

    assert has_element?(view, "#mix-filter-sem_titulo", "0")
    refute has_element?(view, "[data-seg-name]")
    assert has_element?(view, "#mix-review-complete", "Todas as faixas têm título")
  end

  test "invalid manual division reports an error instead of crashing or clearing existing parts",
       %{
         conn: conn
       } do
    mix = insert(:mix, status: :ready, duration_ms: 600_000)
    insert(:dj_part, mix: mix, source: :image, dj_name: "Previous DJ")
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
    # Give both timestamps distinct segment anchors so the invalid name reaches
    # the changeset rather than intentionally collapsing into the first part.
    insert(:mix_segment, mix: mix, position: 1, start_ms: 300_000)
    {:ok, view, _html} = live(conn, ~p"/sets-online/#{mix.id}")

    html =
      render_submit(view, "dj_manual", %{
        "timestamps" => "0:00 A\n5:00 #{String.duplicate("B", 256)}"
      })

    assert html =~ "Não foi possível aplicar a divisão por DJ."
    assert html =~ "Previous DJ"
    refute html =~ "Divisão por DJ aplicada."
  end

  test "redirects to the index when the mix is missing", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/sets-online"}}} =
             live(conn, ~p"/sets-online/#{Ecto.UUID.generate()}")
  end

  test "editing a segment name persists and re-matches the library", %{conn: conn} do
    track =
      insert(:track,
        status: :present,
        tag_artist: "Djavan",
        tag_title: "Sina",
        norm_artist: Normalize.normalize("Djavan"),
        norm_title: Normalize.normalize("Sina")
      )

    mix = insert(:mix, status: :ready)
    seg = insert(:mix_segment, mix: mix, position: 0, start_ms: 0, artist: nil, title: nil)

    {:ok, view, _html} = live(conn, ~p"/sets-online/#{mix.id}")

    editor = "#segment-metadata-#{seg.id}"
    assert has_element?(view, "#{editor}:not([open]) > summary", "Faixa 01 sem título")
    assert has_element?(view, "#{editor} form", "Salvar")

    view
    |> form("#seg-form-#{seg.id}", %{artist: "Djavan", title: "Sina"})
    |> render_submit()

    assert has_element?(view, "#{editor} > summary", "Sina")
    assert has_element?(view, "#{editor} > summary", "Djavan")
    assert_push_event(view, "mix-segment-saved", %{id: saved_id})

    assert saved_id == seg.id

    reloaded = Repo.get(Segment, seg.id)
    assert reloaded.artist == "Djavan" and reloaded.name_source == :manual
    assert reloaded.matched_track_id == track.id
  end

  test "overlong segment metadata leaves the original available for a correction", %{conn: conn} do
    mix = insert(:mix, status: :ready)
    segment = insert(:mix_segment, mix: mix, position: 0, start_ms: 0, title: "Original")
    {:ok, view, _html} = live(conn, ~p"/sets-online/#{mix.id}")

    view
    |> form("#seg-form-#{segment.id}", artist: "", title: String.duplicate("a", 256))
    |> render_submit()

    assert render(view) =~ "até 255 caracteres"
    assert has_element?(view, "#segment-metadata-#{segment.id} > summary", "Original")
    assert Repo.get!(Segment, segment.id).title == "Original"
  end

  test "Re-analisar re-enqueues the analyze worker", %{conn: conn} do
    mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/m.mp3")
    {:ok, view, _html} = live(conn, ~p"/sets-online/#{mix.id}")

    view |> element("button[phx-click=reanalyze]") |> render_click()
    assert_enqueued(worker: MixAnalyzeWorker, args: %{mix_id: mix.id})
  end

  test "renders DJ section headers when dj parts exist", %{conn: conn} do
    mix = insert(:mix, status: :ready, duration_ms: 600_000)
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0, title: "T1")

    insert(:dj_part,
      mix: mix,
      position: 0,
      start_ms: 0,
      end_ms: 600_000,
      dj_name: "DJ A",
      source: :manual
    )

    {:ok, _view, html} = live(conn, ~p"/sets-online/#{mix.id}")
    assert html =~ "DJ A"
  end

  test "manual timestamps create dj sections", %{conn: conn} do
    mix = insert(:mix, status: :ready, duration_ms: 600_000)
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
    insert(:mix_segment, mix: mix, position: 1, start_ms: 300_000)

    {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")
    render_submit(element(view, "#dj-manual-form"), %{"timestamps" => "0:00 A\n5:00 B"})
    assert render(view) =~ "A" and render(view) =~ "B"
  end

  test "DJ image detection refreshes the open set after OCR saves its names", %{conn: conn} do
    mix = insert(:mix, status: :ready, duration_ms: 60_000)
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
    {:ok, view, _html} = live(conn, ~p"/sets-online/#{mix.id}")

    sampler = Beatgrid.Video.FrameSamplerMock
    Mox.expect(sampler, :download_video, fn _, dir -> {:ok, Path.join(dir, "video.mp4")} end)

    Mox.expect(sampler, :extract_frames, fn _, %{dir: dir} ->
      {:ok, [Path.join(dir, "frame.jpg")]}
    end)

    Mox.expect(sampler, :montage, fn _, dest -> {:ok, dest} end)

    Mox.expect(Beatgrid.AI.Mock, :complete, fn _, _, _ ->
      assert render(view) =~ "Lendo frame 1/1"
      {:ok, %{"names" => ["DJ Horizonte"]}}
    end)

    assert :ok = perform_job(Beatgrid.Workers.MixDjVisionWorker, %{mix_id: mix.id})
    assert has_element?(view, ~s(input[aria-label="Renomear DJ: DJ Horizonte"]))
    refute render(view) =~ "Lendo frame 1/1"
  end

  test "shows live analysis progress", %{conn: conn} do
    mix = insert(:mix, status: :analyzing, duration_ms: 600_000)
    {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")
    Beatgrid.Mixes.broadcast(%{mix_id: mix.id, stage: "segments", done: 12, total: 40})
    assert render(view) =~ "12/40"
  end

  describe "progress and reloading the mix" do
    setup %{conn: conn} do
      mix = insert(:mix, status: :analyzing, duration_ms: 600_000)
      seg = insert(:mix_segment, mix: mix, position: 0, start_ms: 0, title: "Nome Antigo")
      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")

      # Stored after the page loaded: only a reload can show it.
      {:ok, _} = Beatgrid.Mixes.update_segment(seg, %{title: "Nome Novo"})
      %{mix: mix, view: view}
    end

    for stage <- ~w(segments boundaries dj_vision) do
      test "a #{stage} tick updates the label without reading the mix again", ctx do
        Beatgrid.Mixes.broadcast(%{mix_id: ctx.mix.id, stage: unquote(stage), done: 3, total: 9})
        html = render(ctx.view)

        assert html =~ "3/9"
        assert html =~ "Nome Antigo"
        refute html =~ "Nome Novo"
      end
    end

    test "a status change reads the mix again", ctx do
      Beatgrid.Mixes.broadcast(%{mix_id: ctx.mix.id, status: :ready})
      assert render(ctx.view) =~ "Nome Novo"
    end

    for stage <- ~w(recognize dj_audio) do
      test "a #{stage} tick follows a stored change, so it reads the mix again", ctx do
        Beatgrid.Mixes.broadcast(%{mix_id: ctx.mix.id, stage: unquote(stage), done: 1, total: 1})
        assert render(ctx.view) =~ "Nome Novo"
      end
    end

    test "the recognition summary reads the mix again", ctx do
      Beatgrid.Mixes.broadcast(%{
        mix_id: ctx.mix.id,
        stage: "recognize_done",
        matched: 1,
        no_match: 0,
        error: 0,
        total: 1
      })

      assert render(ctx.view) =~ "Nome Novo"
    end
  end

  test "format_clock renders a 3-hour mix as H:MM:SS, not as MM:SS", %{conn: conn} do
    # 10_800_000 ms = 3 h exactly; the old MM:SS code would render "180:00"
    mix = insert(:mix, status: :ready, duration_ms: 10_800_000)
    {:ok, _view, html} = live(conn, ~p"/sets-online/#{mix.id}")
    assert html =~ "3:00:00"
    refute html =~ "180:00"
  end

  test "the final untitled chapter reaches the recording end even without an explicit stop", %{
    conn: conn
  } do
    mix =
      insert(:mix, status: :ready, duration_ms: 500_000, audio_path: "set.mp3", wave: <<0, 1>>)

    insert(:mix_segment, mix: mix, title: "Início", start_ms: 0, end_ms: 396_000)
    last = insert(:mix_segment, mix: mix, position: 1, start_ms: 396_000, end_ms: nil)
    {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")

    marker = "[data-segment-marker][data-start-ms='396000'][data-end-ms='500000']"

    assert has_element?(
             view,
             marker <> "[data-state=untitled][href='#segment-metadata-#{last.id}']"
           )

    assert has_element?(view, "[data-wave-untitled]", "1 sem título")
    assert has_element?(view, "[data-seg][data-start-ms='396000'][data-end-ms='500000']", "1:44")
  end

  test "filtering out the next named chapter cannot extend an open chapter", %{conn: conn} do
    mix = insert(:mix, status: :ready, duration_ms: 500_000)
    insert(:mix_segment, mix: mix, start_ms: 0, end_ms: nil)
    insert(:mix_segment, mix: mix, position: 1, title: "Fim", start_ms: 396_000, end_ms: 500_000)

    {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}?revisao=sem_titulo")

    assert has_element?(view, "[data-segment-marker][data-start-ms='0'][data-end-ms='396000']")
    assert has_element?(view, "[data-seg][data-start-ms='0'][data-end-ms='396000']", "06:36")
    refute has_element?(view, "[data-seg][data-start-ms='396000']")
  end

  test "an old recording gets one trace request, and wave events preserve the name editor", %{
    conn: conn
  } do
    mix = insert(:mix, status: :ready, audio_path: "recording.mp3", duration_ms: 120_000)

    seg =
      insert(:mix_segment,
        mix: mix,
        title: nil,
        artist: nil,
        name_source: :fingerprint,
        position: 0,
        start_ms: 0,
        end_ms: 120_000
      )

    {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")
    assert has_element?(view, "canvas[data-recording-wave][role=slider]")
    assert has_element?(view, "#segment-name-#{seg.id}")
    refute has_element?(view, "[data-state=untitled][data-via=true]")
    {:ok, _again, _} = live(conn, ~p"/sets-online/#{mix.id}")
    assert [_] = all_enqueued(worker: Beatgrid.Workers.MixWaveWorker)
    send(view.pid, {:mix_progress, %{mix_id: mix.id, stage: "wave_failed"}})
    assert has_element?(view, "[phx-click=retry_wave]")
    :ok = Beatgrid.Mixes.save_wave(mix.id, mix.audio_path, <<1, 2, 3>>)
    send(view.pid, {:mix_progress, %{mix_id: mix.id, stage: "wave_ready"}})
    assert has_element?(view, "#mix-timeline[data-wave-url]")
    assert has_element?(view, "#segment-name-#{seg.id}")
    refute has_element?(view, "[phx-click=retry_wave]")
  end

  test "a retained trace without audio is navigable but cannot be played or split", %{conn: conn} do
    mix =
      insert(:mix,
        status: :ready,
        audio_path: nil,
        audio_deleted_at: DateTime.utc_now() |> DateTime.truncate(:second),
        duration_ms: 30_000,
        wave: <<0, 1>>
      )

    {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")
    assert has_element?(view, "#mix-timeline[data-wave-url][data-readonly=true] canvas")
    refute has_element?(view, "#mix-audio")
    refute has_element?(view, "[data-mix-split]")
    assert [] = all_enqueued(worker: Beatgrid.Workers.MixWaveWorker)
  end

  test "shows the player bar + per-segment play buttons when audio is present", %{conn: conn} do
    mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3", audio_deleted_at: nil)
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0, end_ms: 60_000)

    {:ok, _view, html} = live(conn, ~p"/sets-online/#{mix.id}")
    assert html =~ ~s(id="mix-audio")
    assert html =~ "/sets-online/#{mix.id}/audio"
    assert html =~ "data-seg-play"
    assert html =~ ~s(data-start-ms="0")
  end

  test "hides the player when the audio was purged", %{conn: conn} do
    mix =
      insert(:mix,
        status: :ready,
        audio_path: nil,
        audio_deleted_at: ~U[2026-06-29 00:00:00Z]
      )

    insert(:mix_segment, mix: mix, position: 0, start_ms: 0, end_ms: 60_000)

    {:ok, _view, html} = live(conn, ~p"/sets-online/#{mix.id}")
    refute html =~ ~s(id="mix-audio")
    refute html =~ "data-seg-play"
    assert html =~ "Áudio apagado"
  end

  # The no-token gate test lives in MixLiveGateTest (async: false) — it flips
  # the global Audd config, which this async module must never do.

  test "via-AudD tag on fingerprint segments", %{conn: conn} do
    mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3")

    insert(:mix_segment,
      mix: mix,
      position: 0,
      start_ms: 0,
      end_ms: 60_000,
      artist: "X",
      title: "Y",
      name_source: :fingerprint
    )

    {:ok, _v, html} = live(conn, ~p"/sets-online/#{mix.id}")
    assert html =~ "via AudD"
  end

  test "player preloads metadata and the segment time is clickable to seek", %{conn: conn} do
    mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3", audio_deleted_at: nil)
    insert(:mix_segment, mix: mix, position: 0, start_ms: 90_000, end_ms: 180_000)
    {:ok, _v, html} = live(conn, ~p"/sets-online/#{mix.id}")
    assert html =~ ~s(preload="metadata")
    # the clock (mm:ss) carries data-seg-play so clicking it seeks
    assert html =~ "data-seg-play"
    assert html =~ ~s(data-start-ms="90000")
  end

  test "detail header exposes source URL and player segment navigation controls", %{conn: conn} do
    mix =
      insert(:mix,
        title: "Festival Research Set",
        source_url: "https://soundcloud.com/dj/festival-research-set",
        status: :ready,
        audio_path: "/tmp/_Mixes/x.mp3",
        audio_deleted_at: nil
      )

    insert(:mix_segment, mix: mix, position: 0, start_ms: 0, end_ms: 90_000)
    insert(:mix_segment, mix: mix, position: 1, start_ms: 90_000, end_ms: 180_000)
    insert(:mix_segment, mix: mix, position: 2, start_ms: 180_000, end_ms: 240_000)

    {:ok, _view, html} = live(conn, ~p"/sets-online/#{mix.id}")

    assert html =~ "Festival Research Set"
    assert html =~ ~s(href="https://soundcloud.com/dj/festival-research-set")
    assert html =~ "Abrir no SoundCloud"
    assert html =~ "Faixa anterior"
    assert html =~ "Próxima faixa"
    assert html =~ "data-mix-prev"
    assert html =~ "data-mix-next"
    assert html =~ ~s(data-segment-starts="0,90000,180000")
  end

  test "set summary cards show DJ count, tracks, duration and library coverage", %{conn: conn} do
    track = insert(:track, status: :present)
    mix = insert(:mix, status: :ready, duration_ms: 600_000)

    insert(:mix_segment,
      mix: mix,
      position: 0,
      start_ms: 0,
      end_ms: 300_000,
      matched_track_id: track.id
    )

    insert(:mix_segment, mix: mix, position: 1, start_ms: 300_000, end_ms: 600_000)

    insert(:dj_part,
      mix: mix,
      position: 0,
      start_ms: 0,
      end_ms: 600_000,
      dj_name: "DJ A",
      source: :image
    )

    {:ok, view, html} = live(conn, ~p"/sets-online/#{mix.id}")
    assert html =~ "Na biblioteca" and html =~ "50%"
    assert html =~ "DJ A" and html =~ "via OCR"
    assert has_element?(view, "#mix-coverage", "50%")
    assert has_element?(view, "#mix-timeline [data-segment-marker]")
  end

  test "analyze_all button enqueues the free pipeline", %{conn: conn} do
    mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3")
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0, end_ms: 60_000)
    {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")
    assert has_element?(view, "button[phx-click=analyze_all][data-confirm*='substituir']")
    view |> element("button[phx-click=analyze_all]") |> render_click()

    assert_enqueued(
      worker: Beatgrid.Workers.MixAnalyzeWorker,
      args: %{mix_id: mix.id, free_djs: true}
    )
  end

  test "rename a DJ divider inline", %{conn: conn} do
    mix = insert(:mix, status: :ready, duration_ms: 600_000)
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0)

    part =
      insert(:dj_part,
        mix: mix,
        position: 0,
        start_ms: 0,
        end_ms: 600_000,
        dj_name: "DJ VHSFNTG",
        source: :image
      )

    {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")
    render_submit(element(view, "#dj-rename-#{part.id}"), %{"name" => "DJ VHANNY"})
    assert render(view) =~ "DJ VHANNY"
    refute render(view) =~ "DJ VHSFNTG"
  end

  test "delete a DJ divider", %{conn: conn} do
    mix = insert(:mix, status: :ready, duration_ms: 600_000)
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0)

    part =
      insert(:dj_part,
        mix: mix,
        position: 0,
        start_ms: 0,
        end_ms: 600_000,
        dj_name: "DJ X",
        source: :image
      )

    {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")
    view |> element("button[phx-click=delete_dj][phx-value-id=\"#{part.id}\"]") |> render_click()
    refute render(view) =~ "DJ X"
  end

  test "delete a DJ divider asks for confirmation first", %{conn: conn} do
    mix = insert(:mix, status: :ready, duration_ms: 600_000)
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0)

    insert(:dj_part,
      mix: mix,
      position: 0,
      start_ms: 0,
      end_ms: 600_000,
      dj_name: "DJ X",
      source: :image
    )

    {:ok, _view, html} = live(conn, ~p"/sets-online/#{mix.id}")
    assert html =~ ~s(data-confirm="Apagar esta divisória?")
  end

  test "rename persists on change/blur, not only on Enter", %{conn: conn} do
    mix = insert(:mix, status: :ready, duration_ms: 600_000)
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0)

    part =
      insert(:dj_part,
        mix: mix,
        position: 0,
        start_ms: 0,
        end_ms: 600_000,
        dj_name: "DJ OLD",
        source: :image
      )

    {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")

    render_change(element(view, "#dj-rename-#{part.id}"), %{
      "part_id" => part.id,
      "name" => "DJ NEW"
    })

    [reloaded] = Beatgrid.Mixes.get_with_dj_parts(mix.id).dj_parts
    assert reloaded.dj_name == "DJ NEW"
  end

  test "rename input carries an accessible label", %{conn: conn} do
    mix = insert(:mix, status: :ready, duration_ms: 600_000)
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0)

    insert(:dj_part,
      mix: mix,
      position: 0,
      start_ms: 0,
      end_ms: 600_000,
      dj_name: "DJ RATA",
      source: :image
    )

    {:ok, _v, html} = live(conn, ~p"/sets-online/#{mix.id}")
    assert html =~ ~s(aria-label="Renomear DJ: DJ RATA")
  end

  describe "audio lifecycle" do
    test "reanalyze with no audio shows an error and does not enqueue analysis", %{conn: conn} do
      mix =
        insert(:mix, status: :ready, audio_path: nil, audio_deleted_at: ~U[2026-06-30 00:00:00Z])

      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")

      # drive the event directly: the handler must guard even if the (disabled) button is bypassed
      render_click(view, "reanalyze")

      refute_enqueued(worker: MixAnalyzeWorker)
      assert render(view) =~ "Áudio apagado"
    end

    test "reprocess buttons are disabled when the audio was deleted", %{conn: conn} do
      mix =
        insert(:mix, status: :ready, audio_path: nil, audio_deleted_at: ~U[2026-06-30 00:00:00Z])

      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")

      assert has_element?(view, "button[phx-click=reanalyze][disabled]")
      assert has_element?(view, "button[phx-click=analyze_all][disabled]")
    end

    test "reprocess buttons are enabled when the audio is present", %{conn: conn} do
      mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3", audio_deleted_at: nil)
      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")

      refute has_element?(view, "button[phx-click=reanalyze][disabled]")
      refute has_element?(view, "button[phx-click=analyze_all][disabled]")
    end

    test "delete_audio purges the file (confirmed) and keeps the analysis", %{conn: conn} do
      mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3", audio_deleted_at: nil)
      insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
      {:ok, view, html} = live(conn, ~p"/sets-online/#{mix.id}")

      assert html =~ "data-confirm"
      assert has_element?(view, "button[phx-click=delete_audio].text-ink-muted")

      view |> element("button[phx-click=delete_audio]") |> render_click()

      reloaded = Beatgrid.Mixes.get_mix(mix.id)
      assert reloaded.audio_path == nil
      assert reloaded.audio_deleted_at != nil
      # segments (analysis) preserved
      assert Beatgrid.Mixes.get_with_segments(mix.id).segments != []
    end

    test "shows 'baixar áudio de novo' when deleted and re-downloads restore-only", %{conn: conn} do
      mix =
        insert(:mix, status: :ready, audio_path: nil, audio_deleted_at: ~U[2026-06-30 00:00:00Z])

      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")

      assert has_element?(view, "button[phx-click=redownload_audio]")
      render_click(view, "redownload_audio")

      assert_enqueued(
        worker: Beatgrid.Workers.MixDownloadWorker,
        args: %{mix_id: mix.id, restore_only: true}
      )
    end

    test "a first download that failed or was cancelled can be asked for again", %{conn: conn} do
      failed = insert(:mix, status: :failed, error: "Falha no download")
      {:ok, cancelled} = Beatgrid.Mixes.import_url("https://soundcloud.com/dj/cancelado")
      {:ok, waiting, _} = live(conn, ~p"/sets-online/#{cancelled.id}")
      assert has_element?(waiting, "header", "Baixando…")
      refute has_element?(waiting, "button[phx-click=redownload_audio]")
      [job] = all_enqueued(worker: MixDownloadWorker)
      :ok = Beatgrid.Jobs.cancel(job.id)

      for mix <- [failed, cancelled] do
        {:ok, view, html} = live(conn, ~p"/sets-online/#{mix.id}")
        refute html =~ "Baixando…"
        refute html =~ "Áudio apagado (análise"
        view |> element("button", "Baixar áudio de novo") |> render_click()
        assert has_element?(view, "header", "Baixando…")
        refute has_element?(view, "button[phx-click=redownload_audio]")
      end

      downloads = all_enqueued(worker: MixDownloadWorker)

      assert MapSet.new(downloads, & &1.args["mix_id"]) == MapSet.new([failed.id, cancelled.id])
      refute Enum.any?(downloads, & &1.args["restore_only"])
    end

    test "restoring deleted audio can be asked for again after a cancellation", %{conn: conn} do
      mix = insert(:mix, status: :ready, audio_deleted_at: ~U[2026-06-30 00:00:00Z])
      insert(:mix_segment, mix: mix, title: "Xote")
      {:ok, _} = Beatgrid.Mixes.redownload_audio(mix)
      [job] = all_enqueued(worker: MixDownloadWorker)
      :ok = Beatgrid.Jobs.cancel(job.id)

      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")
      assert has_element?(view, "header", "Pronto")
      view |> element("button", "Baixar áudio de novo") |> render_click()
      assert [%{args: %{"restore_only" => true}}] = all_enqueued(worker: MixDownloadWorker)
    end

    test "deleting the audio a queued job needs explains why it stays", %{conn: conn} do
      mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3")
      {:ok, _} = Beatgrid.Mixes.reanalyze_tracks(mix)
      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")

      assert view |> element("button[phx-click=delete_audio]") |> render_click() =~
               "Áudio mantido"

      assert Beatgrid.Mixes.get_mix(mix.id).audio_path == "/tmp/_Mixes/x.mp3"
    end

    test "the page says when nothing was replaced, no DJ was found or the tracklist was not read",
         %{conn: conn} do
      mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3")
      {:ok, view, html} = live(conn, ~p"/sets-online/#{mix.id}")
      refute html =~ "descrição não foi lida"

      Beatgrid.Mixes.broadcast(%{mix_id: mix.id, status: :ready, stage: "analysis_kept"})
      assert render(view) =~ "a análise não substituiu nada"
      Beatgrid.Mixes.broadcast(%{mix_id: mix.id, stage: "dj_none"})
      assert render(view) =~ "Nenhum DJ encontrado"

      {:ok, _} = Beatgrid.Mixes.update_mix(mix, %{error: "tracklist_unread"})
      {:ok, _view, html} = live(conn, ~p"/sets-online/#{mix.id}")
      assert html =~ "descrição não foi lida"
    end

    test "no re-download button while the audio is present", %{conn: conn} do
      mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3", audio_deleted_at: nil)
      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")
      refute has_element?(view, "button[phx-click=redownload_audio]")
    end
  end

  describe "recognition controls" do
    # AudD is configured by default in tests (config/test.exs); don't mutate that global
    # here — this module is async and would race other modules' gate tests.
    test "the retry button appears after recognition without a result and forces a retry",
         %{conn: conn} do
      mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3")

      insert(:mix_segment,
        mix: mix,
        position: 0,
        start_ms: 0,
        artist: nil,
        title: nil,
        audd_attempted_at: ~U[2026-06-30 00:00:00Z]
      )

      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")

      assert has_element?(
               view,
               ~s(button[phx-click=recognize_retry_all][data-confirm*="cobrança"])
             )

      render_click(view, "recognize_retry_all")

      assert_enqueued(
        worker: Beatgrid.Workers.MixRecognizeWorker,
        args: %{mix_id: mix.id, retry_all: true}
      )
    end

    test "shows the paid confirmation on batch recognition and on the segment action", %{
      conn: conn
    } do
      mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3")
      insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
      {:ok, view, _html} = live(conn, ~p"/sets-online/#{mix.id}")

      assert has_element?(view, ~s(button[phx-click=recognize_all][data-confirm*="cobrança"]))
      assert has_element?(view, ~s(button[phx-click=recognize_seg][data-confirm*="cobrança"]))
    end

    test "the retry button stays hidden before recognition has been tried", %{conn: conn} do
      mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3")
      insert(:mix_segment, mix: mix, position: 0, start_ms: 0, artist: nil, title: nil)
      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")
      refute has_element?(view, "button[phx-click=recognize_retry_all]")
    end

    test "an unnamed segment shows when AudD returned no result", %{conn: conn} do
      mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3")

      insert(:mix_segment,
        mix: mix,
        position: 0,
        start_ms: 0,
        artist: nil,
        title: nil,
        audd_attempted_at: ~U[2026-06-30 00:00:00Z]
      )

      {:ok, view, html} = live(conn, ~p"/sets-online/#{mix.id}")
      assert html =~ "AudD sem resultado"
      assert has_element?(view, "[data-seg] span.text-ink-muted", "AudD sem resultado")
    end

    test "shows the recognition summary when the batch finishes", %{conn: conn} do
      mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3")
      insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")

      Beatgrid.Mixes.broadcast(%{
        mix_id: mix.id,
        stage: "recognize_done",
        matched: 3,
        no_match: 34,
        error: 0,
        total: 37
      })

      assert render(view) =~ "3 reconhecida"
      assert render(view) =~ "34 sem resultado"
    end
  end

  describe "recortes" do
    test "links to the finished cut in the library", %{conn: conn} do
      mix = insert(:mix, status: :ready)
      track = insert(:track, status: :present)
      seg = insert(:mix_segment, mix: mix, position: 0, start_ms: 0, end_ms: 60_000)
      {:ok, view, _html} = live(conn, ~p"/sets-online/#{mix.id}")

      assert {:ok, _} = Beatgrid.Mixes.update_segment(seg, %{matched_track_id: track.id})

      send(
        view.pid,
        {:mix_progress, %{stage: "cut_done", mix_id: mix.id, title: "Teste", track_id: track.id}}
      )

      path = "/track/#{track.id}?from=recording&mix_id=#{mix.id}"
      assert has_element?(view, ~s(a[href="#{path}"]), "Abrir faixa do recorte")
      assert has_element?(view, ~s([data-seg] a[href="#{path}"]), "Abrir faixa")
      assert has_element?(view, "#mix-coverage", "100%")
    end

    @tag :tmp_dir
    test "the segment cut control opens the panel prefilled from the segment and queues the cut",
         %{
           conn: conn,
           tmp_dir: tmp
         } do
      audio = Path.join(tmp, "set.mp3")
      File.write!(audio, "mp3")
      mix = insert(:mix, status: :ready, audio_path: audio, duration_ms: 3_600_000)

      insert(:mix_segment,
        mix: mix,
        position: 0,
        start_ms: 43_000,
        end_ms: 90_000,
        artist: "Zé",
        title: "Perdida"
      )

      {:ok, view, html} = live(conn, ~p"/sets-online/#{mix.id}")
      assert html =~ "Recortar trecho"

      seg = Repo.get_by!(Segment, mix_id: mix.id)
      html = view |> element("button[phx-value-segment='#{seg.id}']") |> render_click()

      # prefilled as ONE pasteable range plus the segment's name
      assert html =~ "Novo recorte"
      assert html =~ ~s(value="00:43-01:30")
      assert html =~ ~s(value="Perdida")
      # the preview window starts 15s before the cut (the mark buttons' origin)
      assert html =~ ~s(data-window-start="28000")
      assert has_element?(view, "#recorte-preview button[data-recorte-copy]")

      assert has_element?(
               view,
               "#recorte-preview button[phx-click=recorte_mode][aria-pressed=true].text-primary-soft"
             )

      assert has_element?(view, "#recorte-editor button[phx-click=close_recorte]")
      refute has_element?(view, "button[phx-value-segment='#{seg.id}'][data-confirm]")
      assert has_element?(view, "button[phx-value-segment='#{seg.id}'][data-recorte-confirm]")

      html =
        view
        |> element("form[phx-submit=create_recorte]")
        |> render_submit(%{
          "range" => "00:43-01:30",
          "artist" => "Zé",
          "title" => "Perdida",
          "folder" => ""
        })

      assert html =~ "Recorte na fila"
      assert_enqueued(worker: Beatgrid.Workers.MixCutWorker, args: %{mix_id: mix.id})
    end

    @tag :tmp_dir
    test "long lists retain the exact recorte opener across draft replacement and dismissal", %{
      conn: conn,
      tmp_dir: tmp
    } do
      audio = Path.join(tmp, "set.mp3")
      File.write!(audio, "mp3")
      mix = insert(:mix, status: :ready, audio_path: audio, duration_ms: 3_600_000)

      segments =
        for position <- 0..130 do
          insert(:mix_segment,
            mix: mix,
            position: position,
            start_ms: position * 20_000,
            end_ms: (position + 1) * 20_000,
            title: "Faixa #{position + 1}"
          )
        end

      [first | _] = segments
      last = List.last(segments)
      {:ok, view, _html} = live(conn, ~p"/sets-online/#{mix.id}")
      opener = "#recorte-open-#{last.id}"
      assert has_element?(view, "#{opener}[aria-controls=recorte-editor][aria-expanded=false]")
      assert has_element?(view, "#mix-study-overview #mix-study-transport")
      assert has_element?(view, "#mix-track-toolbar #mix-tracklist-heading")
      assert has_element?(view, "#mix-track-scroll[role=region] #mix-segments")
      assert has_element?(view, "#mix-study-tools[aria-label]")
      assert has_element?(view, "#mix-study-tools details > .booth-panel #dj-manual-form")
      assert has_element?(view, "#mix-to-tracks[href='#mix-tracklist-heading']")
      assert has_element?(view, "#mix-to-timeline[href='#mix-timeline-heading']")
      assert has_element?(view, "#mix-back-to-tracks[href='#mix-tracklist-heading']")
      assert has_element?(view, "#mix-back-to-timeline[href='#mix-timeline-heading']")

      view |> element(opener) |> render_click()
      assert has_element?(view, "#recorte-title[tabindex='-1']")
      refute has_element?(view, "#recorte-range[phx-mounted]")
      assert has_element?(view, "#{opener}[aria-expanded=true]")

      assert has_element?(
               view,
               "#recorte-editor[data-origin-id='recorte-open-#{last.id}'][data-draft-version='1']"
             )

      assert has_element?(view, "#recorte-editor input[name=title][value='Faixa 131']")
      render_change(view, "recorte_change", %{"title" => "Rascunho"})
      assert has_element?(view, "#recorte-editor[data-draft-version='1']")
      view |> element(opener) |> render_click()
      assert has_element?(view, "#recorte-editor[data-draft-version='2']")
      view |> element("#recorte-open-#{first.id}") |> render_click()
      assert has_element?(view, "#{opener}[aria-expanded=false]")

      assert has_element?(
               view,
               "#recorte-editor[data-origin-id='recorte-open-#{first.id}'][data-draft-version='3']"
             )

      view |> element("#recorte-close") |> render_click()
      refute has_element?(view, "#recorte-editor")
      assert has_element?(view, "#recorte-open-#{first.id}[aria-expanded=false]")
      view |> element(opener) |> render_click()
      view |> element("#recorte-close") |> render_click()
      assert has_element?(view, "#{opener}[aria-expanded=false]")

      view |> element("#recorte-open-free") |> render_click()
      assert has_element?(view, "#recorte-editor .booth-context")

      assert has_element?(
               view,
               "#mix-study-tools #recorte-editor[data-origin-id='recorte-open-free']"
             )

      view |> element("#recorte-close") |> render_click()
      assert has_element?(view, "#recorte-open-free[aria-expanded=false]")
      refute_enqueued(worker: Beatgrid.Workers.MixCutWorker)
    end

    @tag :tmp_dir
    test "discard checks compare the actual fields against each newly opened draft", %{
      conn: conn,
      tmp_dir: tmp
    } do
      audio = Path.join(tmp, "set.mp3")
      File.write!(audio, "mp3")
      mix = insert(:mix, status: :ready, audio_path: audio, duration_ms: 180_000)

      segment =
        insert(:mix_segment,
          mix: mix,
          position: 0,
          start_ms: 60_000,
          end_ms: 120_000,
          title: "Outra faixa"
        )

      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")
      view |> element("button", "Recortar trecho") |> render_click()
      assert has_element?(view, "#recorte-editor[data-initial-title=''][data-initial-range='']")

      assert has_element?(
               view,
               "#recorte-editor button[phx-click=close_recorte][data-recorte-confirm]"
             )

      refute has_element?(view, "#recorte-editor button[phx-click=close_recorte][data-confirm]")

      render_change(view, "recorte_change", %{
        "range" => "01:00-02:00",
        "artist" => "DJ",
        "title" => "Nova"
      })

      assert has_element?(view, "#recorte-editor[data-initial-title=''][data-initial-range='']")
      assert has_element?(view, "#recorte-editor input[name=title][value='Nova']")

      render_click(view, "close_recorte")
      refute has_element?(view, "#recorte-editor")
      view |> element("button", "Recortar trecho") |> render_click()
      assert has_element?(view, "#recorte-editor[data-initial-title=''][data-initial-artist='']")
      assert has_element?(view, "#recorte-editor input[name=title][value='']")

      render_change(view, "recorte_change", %{"title" => "Rascunho"})
      view |> element("button[phx-value-segment='#{segment.id}']") |> render_click()

      assert has_element?(
               view,
               "#recorte-editor[data-initial-title='Outra faixa'][data-initial-range='01:00-02:00']"
             )

      assert has_element?(view, "#recorte-editor input[name=title][value='Outra faixa']")
    end

    @tag :tmp_dir
    test "a pasted range is accepted with spaces, dashes or arrows", %{conn: conn, tmp_dir: tmp} do
      view = open_recorte(conn, tmp)

      for pasted <- [
            "1:00:05-1:01:17",
            "1:00:05 - 1:01:17",
            "1:00:05 → 1:01:17",
            "1:00:05 1:01:17"
          ] do
        html = render_change(view, "recorte_change", %{"range" => pasted, "title" => "X"})
        assert html =~ "1:00:05 → 1:01:17"
        assert html =~ ~s(data-range="1:00:05-1:01:17")
      end
    end

    @tag :tmp_dir
    test "marking from the preview sets an exact absolute time", %{conn: conn, tmp_dir: tmp} do
      view = open_recorte(conn, tmp)
      render_change(view, "recorte_change", %{"range" => "1:00:00-1:02:00", "title" => "X"})

      # the DJ heard the song start 20s into the context preview
      html = render_hook(view, "mark_recorte", %{"field" => "start", "ms" => 3_605_000})
      assert html =~ ~s(value="1:00:05-1:02:00")

      html = render_hook(view, "mark_recorte", %{"field" => "end", "ms" => 3_677_000})
      assert html =~ ~s(value="1:00:05-1:01:17")
      assert html =~ "1:00:05 → 1:01:17 · 01:12"
    end

    @tag :tmp_dir
    test "the preview toggles between context and the exact cut", %{conn: conn, tmp_dir: tmp} do
      view = open_recorte(conn, tmp)

      html =
        render_change(view, "recorte_change", %{"range" => "1:00:00-1:02:00", "title" => "X"})

      # context mode: 15s of run-up, and marks are measured from there
      assert html =~ ~s(data-window-start="3585000")
      assert html =~ "from=3585000&amp;to=3735000"

      html = view |> element("button[phx-value-mode=exact]") |> render_click()

      # exact mode: the player IS the cut, so marks measure from its start
      assert html =~ ~s(data-window-start="3600000")
      assert html =~ "from=3600000&amp;to=3720000"
    end

    @tag :tmp_dir
    test "the ±5s buttons move one end and keep the range pasteable", %{conn: conn, tmp_dir: tmp} do
      view = open_recorte(conn, tmp)
      render_change(view, "recorte_change", %{"range" => "1:00:05-1:01:17", "title" => "X"})

      html =
        view
        |> element("button[phx-value-field=start][phx-value-delta='-5000']")
        |> render_click()

      assert html =~ ~s(value="1:00:00-1:01:17")
    end

    @tag :tmp_dir
    test "an unparseable range keeps the panel open and blocks the cut", %{
      conn: conn,
      tmp_dir: tmp
    } do
      view = open_recorte(conn, tmp)

      html = render_change(view, "recorte_change", %{"range" => "abc", "title" => "X"})
      assert html =~ "aceita 3:59:14-4:00:50"
      refute html =~ "recorte-preview"

      html =
        view
        |> element("form[phx-submit=create_recorte]")
        |> render_submit(%{"range" => "abc", "artist" => "", "title" => "X", "folder" => ""})

      assert html =~ "Tempos inválidos"
      assert html =~ "Novo recorte"
      refute_enqueued(worker: Beatgrid.Workers.MixCutWorker)
    end

    @tag :tmp_dir
    test "a delayed submit after closing the editor keeps the recording page alive", %{
      conn: conn,
      tmp_dir: tmp
    } do
      view = open_recorte(conn, tmp)
      view |> element("#recorte-close") |> render_click()
      params = %{"draft_version" => "1", "range" => "00:10-00:30", "title" => "Descartado"}
      render_submit(view, "create_recorte", params)
      refute has_element?(view, "#recorte-editor")
      refute_enqueued(worker: Beatgrid.Workers.MixCutWorker)
    end

    @tag :tmp_dir
    test "a late event from one segment cannot edit, close or submit its replacement", %{
      conn: conn,
      tmp_dir: tmp
    } do
      path = Path.join(tmp, "show.mp3")
      File.write!(path, "fixture")
      mix = insert(:mix, status: :ready, duration_ms: 120_000, audio_path: path)

      first =
        insert(:mix_segment,
          mix: mix,
          position: 0,
          start_ms: 0,
          end_ms: 30_000,
          title: "Primeiro"
        )

      second =
        insert(:mix_segment,
          mix: mix,
          position: 1,
          start_ms: 30_000,
          end_ms: 60_000,
          title: "Segundo"
        )

      {:ok, view, _html} = live(conn, ~p"/sets-online/#{mix.id}")
      view |> element("#recorte-open-#{first.id}") |> render_click()
      view |> element("#recorte-open-#{second.id}") |> render_click()
      stale = %{"draft_version" => "1", "range" => "00:00-00:30", "title" => "Primeiro"}

      render_submit(view, "create_recorte", stale)
      refute_enqueued(worker: Beatgrid.Workers.MixCutWorker)
      render_change(view, "recorte_change", stale)

      render_click(
        view,
        "nudge_recorte",
        Map.merge(stale, %{"field" => "start", "delta" => "5000"})
      )

      render_click(view, "recorte_mode", Map.put(stale, "mode", "exact"))
      render_hook(view, "mark_recorte", Map.merge(stale, %{"field" => "end", "ms" => 45_000}))
      render_click(view, "close_recorte", stale)
      refute_enqueued(worker: Beatgrid.Workers.MixCutWorker)
      assert has_element?(view, "#recorte-form input[name=title][value=Segundo]")
      assert has_element?(view, "#recorte-editor[data-draft-version='2']")

      view |> element("#recorte-form") |> render_submit()

      assert_enqueued(
        worker: Beatgrid.Workers.MixCutWorker,
        args: %{
          mix_id: mix.id,
          segment_id: second.id,
          title: "Segundo",
          start_ms: 30_000,
          end_ms: 60_000
        }
      )
    end

    defp open_recorte(conn, tmp) do
      audio = Path.join(tmp, "set.mp3")
      File.write!(audio, "mp3")
      mix = insert(:mix, status: :ready, audio_path: audio, duration_ms: 7_200_000)

      {:ok, view, _html} = live(conn, ~p"/sets-online/#{mix.id}")
      view |> element("button", "Recortar trecho") |> render_click()
      view
    end
  end
end
