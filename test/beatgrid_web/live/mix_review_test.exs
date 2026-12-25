defmodule BeatgridWeb.MixReviewTest do
  @moduledoc "The recording detail as a review bench: situation, name, link, AudD, merge and split."
  use BeatgridWeb.ConnCase, async: true, oban: true

  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  alias Beatgrid.Library.Normalize
  alias Beatgrid.Mixes.Segment
  alias Beatgrid.Repo
  alias Beatgrid.Workers.MixRecognizeWorker

  @paid ~U[2026-11-01 10:00:00Z]

  defp present_track(artist, title, attrs \\ []) do
    defaults = [
      status: :present,
      tag_artist: artist,
      tag_title: title,
      genre_folder: "Forró Roots",
      bpm_detected: 96.4,
      norm_artist: Normalize.normalize(artist),
      norm_title: Normalize.normalize(title)
    ]

    insert(:track, Keyword.merge(defaults, attrs))
  end

  defp recording(_ctx) do
    track = present_track("Elino Julião", "Mossoró")
    mix = insert(:mix, status: :ready, duration_ms: 400_000, audio_path: "/tmp/_Mixes/x.mp3")

    untitled =
      insert(:mix_segment,
        mix: mix,
        position: 0,
        start_ms: 0,
        end_ms: 62_000,
        title: nil,
        bpm_detected: 126.8,
        camelot_detected: "8A",
        audd_attempted_at: @paid
      )

    missing =
      insert(:mix_segment,
        mix: mix,
        position: 1,
        start_ms: 62_000,
        end_ms: 138_000,
        artist: "Brazilian beats",
        title: "Taieiras",
        name_source: :fingerprint,
        bpm_detected: 96.0,
        camelot_detected: "8A",
        audd_attempted_at: @paid
      )

    owned =
      insert(:mix_segment,
        mix: mix,
        position: 2,
        start_ms: 138_000,
        end_ms: 300_000,
        artist: "Elino Julião",
        title: "Mossoró",
        name_source: :manual,
        matched_track_id: track.id,
        match_confidence: :high,
        bpm_detected: 96.0,
        camelot_detected: "3B"
      )

    fresh = insert(:mix_segment, mix: mix, position: 3, start_ms: 300_000, end_ms: 400_000)

    %{mix: mix, track: track, untitled: untitled, missing: missing, owned: owned, fresh: fresh}
  end

  defp row(view, seg), do: element(view, "[data-seg]:has(#segment-metadata-#{seg.id})")
  defp row_html(view, seg), do: view |> row(seg) |> render()

  defp option_values(view, track) do
    [bpm, key] =
      for cell <- ["span:nth-child(3)", "span:nth-child(4)"] do
        view
        |> element("button[data-link-option][phx-value-track='#{track.id}'] > #{cell}")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()
        |> String.trim()
      end

    {bpm, key}
  end

  describe "one line per track, by situation" do
    setup :recording

    test "each row states its situation, duration and one next step", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      untitled = row_html(view, ctx.untitled)
      assert untitled =~ "Sem título" and untitled =~ "01:02"
      assert untitled =~ ~s(id="segment-name-#{ctx.untitled.id}")
      assert untitled =~ "AudD sem resultado"

      missing = row_html(view, ctx.missing)
      assert missing =~ "Fora da biblioteca" and missing =~ "01:16"
      assert missing =~ "via AudD" and missing =~ "YouTube" and missing =~ "Recortar"
      refute missing =~ "data-seg-name"

      owned = row_html(view, ctx.owned)
      assert owned =~ "Na biblioteca" and owned =~ "02:42" and owned =~ "Abrir faixa"
      # A track already in the library has nothing to cut.
      refute owned =~ "open_recorte"
      # Cutting an untitled track stays possible from the row's editor.
      assert has_element?(
               view,
               "#segment-metadata-#{ctx.untitled.id} #recorte-open-#{ctx.untitled.id}",
               "Recortar este trecho"
             )
    end

    test "the exchange is a mono measurement in pt-BR; a distant key says nothing", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      assert has_element?(
               view,
               "[data-seg]:has(#segment-metadata-#{ctx.missing.id}) .font-mono",
               "−30,8"
             )

      assert row_html(view, ctx.missing) =~ "mesmo tom"
      refute render(view) =~ "tom distante"
      refute row_html(view, ctx.owned) =~ "mesmo tom"
    end

    test "filters count each situation and narrow the list", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      for {id, count} <- [all: 4, sem_titulo: 2, fora: 1, biblioteca: 1] do
        assert has_element?(view, "#mix-filter-#{id}", Integer.to_string(count))
      end

      view |> element("#mix-filter-fora") |> render_click()
      assert_patch(view, ~p"/sets-online/#{ctx.mix.id}?situacao=fora")
      assert has_element?(view, "#mix-filter-fora[aria-current=true]")
      assert has_element?(view, "#segment-metadata-#{ctx.missing.id}")
      refute has_element?(view, "#segment-metadata-#{ctx.owned.id}")
      # Hidden rows still shape the exchange of the visible one.
      assert row_html(view, ctx.missing) =~ "−30,8"

      {:ok, empty, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}?situacao=biblioteca")

      Repo.get!(Segment, ctx.owned.id)
      |> Ecto.Changeset.change(matched_track_id: nil)
      |> Repo.update!()

      send(empty.pid, {:mix_progress, %{mix_id: ctx.mix.id}})
      assert has_element?(empty, "#mix-filter-empty", "Nenhuma faixa nesta situação")
    end
  end

  describe "naming in sequence" do
    setup :recording

    test "Enter on the one-line field saves and moves to the next untitled track", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      view
      |> form("#seg-name-#{ctx.untitled.id}", name: "Trio Nordestino - Forró pesado")
      |> render_submit()

      saved = Repo.get!(Segment, ctx.untitled.id)

      assert {saved.artist, saved.title, saved.name_source} ==
               {"Trio Nordestino", "Forró pesado", :manual}

      # The paid attempt is history, not a name: it stays.
      assert saved.audd_attempted_at == @paid

      next_id = ctx.fresh.id
      assert_push_event(view, "mix-review-next", %{id: ^next_id, start_ms: 300_000})
      refute has_element?(view, "#segment-name-#{ctx.untitled.id}")
      assert has_element?(view, "#mix-filter-sem_titulo", "1")
    end

    test "an empty line skips without saving and the review wraps around", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      view |> form("#seg-name-#{ctx.fresh.id}", name: "  ") |> render_submit()

      first_id = ctx.untitled.id
      assert_push_event(view, "mix-review-next", %{id: ^first_id})
      assert is_nil(Repo.get!(Segment, ctx.fresh.id).title)
    end

    test "an overlong name is refused and the field stays", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      html =
        view
        |> form("#seg-name-#{ctx.untitled.id}", name: String.duplicate("a", 256))
        |> render_submit()

      assert html =~ "até 255 caracteres"
      assert has_element?(view, "#segment-name-#{ctx.untitled.id}")
    end
  end

  describe "linking to the library" do
    setup :recording

    test "typing lists present tracks; choosing one saves its name and the link", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      view |> form("#seg-name-#{ctx.untitled.id}", name: "mosso") |> render_change()

      option = "#segment-link-#{ctx.untitled.id} button[data-link-option]"
      assert has_element?(view, option, "Mossoró")
      assert has_element?(view, option, "Elino Julião")
      assert has_element?(view, option, "Forró Roots")
      assert has_element?(view, "#{option} .font-mono", "96")
      # Nothing is linked by typing.
      assert is_nil(Repo.get!(Segment, ctx.untitled.id).matched_track_id)

      view |> element(option) |> render_click()

      linked = Repo.get!(Segment, ctx.untitled.id)
      assert {linked.artist, linked.title} == {"Elino Julião", "Mossoró"}
      assert linked.matched_track_id == ctx.track.id
      refute has_element?(view, "#segment-link-#{ctx.untitled.id}")
      assert_push_event(view, "mix-review-next", %{})
    end

    test "a title that matches alone is offered, and the DJ confirms it", ctx do
      present_track("Luiz Wanderley", "Taieiras")
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      opener = "#segment-link-open-#{ctx.missing.id}"
      assert has_element?(view, opener, "1 possível na biblioteca")
      assert is_nil(Repo.get!(Segment, ctx.missing.id).matched_track_id)

      view |> element(opener) |> render_click()
      assert has_element?(view, "#segment-link-query-#{ctx.missing.id}[value=Taieiras]")

      view
      |> element("#segment-link-#{ctx.missing.id} button[data-link-option]")
      |> render_click()

      linked = Repo.get!(Segment, ctx.missing.id)
      assert linked.artist == "Luiz Wanderley" and not is_nil(linked.matched_track_id)
      assert row_html(view, ctx.missing) =~ "Na biblioteca"
    end

    test "an option shows the same BPM and key as the rest of the app", ctx do
      song = insert(:soundcharts_song, tempo_bpm: 62.0, camelot: "8A")
      measured = [soundcharts_song: song, bpm_detected: 124.0, camelot_detected: "5A"]
      catalogued = present_track("Luiz Wanderley", "Taieiras", measured)

      corrected =
        present_track("Marinês", "Taieiras", measured ++ [bpm_manual: 63.0, camelot_manual: "9A"])

      unmeasured = present_track("Trio Nordestino", "Taieiras", bpm_detected: nil)

      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")
      view |> element("#segment-link-open-#{ctx.missing.id}") |> render_click()

      assert option_values(view, catalogued) == {"62", "8A"}
      assert option_values(view, corrected) == {"63", "9A"}
      assert option_values(view, unmeasured) == {"", "—"}
    end

    test "without a library match the row offers a search; a linked row can be unlinked", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      assert has_element?(
               view,
               "#segment-metadata-#{ctx.missing.id} #segment-link-open-#{ctx.missing.id}",
               "Vincular a uma faixa da biblioteca"
             )

      view |> element("#segment-link-open-#{ctx.missing.id}") |> render_click()
      assert has_element?(view, "#segment-link-#{ctx.missing.id}", "Nenhuma faixa presente")

      view
      |> form("#segment-link-form-#{ctx.missing.id}", name: "mossoró")
      |> render_change()

      assert has_element?(
               view,
               "#segment-link-#{ctx.missing.id} button[data-link-option]",
               "Mossoró"
             )

      view
      |> element("#segment-link-#{ctx.missing.id} button[phx-click=close_link]")
      |> render_click()

      refute has_element?(view, "#segment-link-#{ctx.missing.id}")

      view
      |> element("#segment-metadata-#{ctx.owned.id} button[phx-click=unlink_segment]")
      |> render_click()

      unlinked = Repo.get!(Segment, ctx.owned.id)
      assert is_nil(unlinked.matched_track_id) and unlinked.title == "Mossoró"
      assert row_html(view, ctx.owned) =~ "Fora da biblioteca"
    end

    test "a track that left the library meanwhile is refused with a reason", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      html =
        render_click(view, "link_segment", %{
          "segment" => ctx.untitled.id,
          "track" => Ecto.UUID.generate()
        })

      assert html =~ "não está mais na biblioteca"
      assert is_nil(Repo.get!(Segment, ctx.untitled.id).matched_track_id)
    end
  end

  describe "AudD spend" do
    setup :recording

    test "the strip counts queries and every button says how many it will make", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      assert has_element?(
               view,
               "#mix-audd-counts",
               "2 consultadas · 1 com nome · 1 sem resultado · 1 nunca consultada"
             )

      assert has_element?(view, "#mix-audd-fresh", "Consultar 1 faixa nova")
      assert has_element?(view, ~s|#mix-audd-fresh[data-confirm*="Consultar 1 faixa no AudD"]|)
      assert has_element?(view, "#mix-audd-repeat", "Repetir 1 consulta já paga")

      # The retry also takes the never-queried track: the confirmation gives the real total.
      assert has_element?(view, ~s|#mix-audd-repeat[data-confirm*="2 consultas no total"]|)
      assert has_element?(view, ~s|#mix-audd-repeat[data-confirm*="acertou 1 de 2"]|)
      refute_enqueued(worker: MixRecognizeWorker)
    end

    test "with nothing new the button is disabled and a stale click spends nothing", ctx do
      Repo.get!(Segment, ctx.fresh.id)
      |> Ecto.Changeset.change(audd_attempted_at: @paid)
      |> Repo.update!()

      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")
      assert has_element?(view, "#mix-audd-fresh[disabled]", "Nada novo para consultar")

      assert render_click(view, "recognize_all") =~ "Nada novo para consultar no AudD."
      refute_enqueued(worker: MixRecognizeWorker)
    end

    test "a never-queried row costs one query; a no-result row warns before paying again", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      first =
        ~s|[data-seg]:has(#segment-metadata-#{ctx.fresh.id}) button[phx-click=recognize_seg]|

      assert has_element?(view, first, "AudD · 1 consulta")
      assert has_element?(view, ~s|#{first}[data-confirm*="1 consulta"]|)

      # Already paid: the row only reports it. Repeating lives in the row's editor.
      row = "[data-seg]:has(#segment-metadata-#{ctx.untitled.id})"
      assert has_element?(view, "#{row} > div:last-of-type span", "AudD sem resultado")
      refute has_element?(view, "#{row} > div:last-of-type button[phx-click=recognize_seg]")

      again = "#segment-metadata-#{ctx.untitled.id} button[phx-click=recognize_seg]"
      assert has_element?(view, again, "Consultar de novo (paga outra vez)")
      assert has_element?(view, ~s|#{again}[data-confirm*="outra cobrança"]|)
      refute_enqueued(worker: MixRecognizeWorker)

      view |> element(again) |> render_click()

      assert_enqueued(
        worker: MixRecognizeWorker,
        args: %{mix_id: ctx.mix.id, segment_id: ctx.untitled.id}
      )
    end

    test "Não é essa clears an AudD name and keeps the query on record", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      view
      |> element(
        "[data-seg] button[phx-click=reject_recognition][phx-value-id='#{ctx.missing.id}']"
      )
      |> render_click()

      cleared = Repo.get!(Segment, ctx.missing.id)
      assert {cleared.artist, cleared.title, cleared.name_source} == {nil, nil, nil}
      assert cleared.audd_attempted_at == @paid
      assert row_html(view, ctx.missing) =~ "AudD sem resultado"
      assert has_element?(view, "#mix-audd-counts", "0 com nome · 2 sem resultado")
      # Only names that came from AudD can be rejected this way.
      refute has_element?(view, "button[phx-click=reject_recognition]")
    end

    test "the batch result stays until the DJ closes it", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      Beatgrid.Mixes.broadcast(%{
        mix_id: ctx.mix.id,
        stage: "recognize_done",
        matched: 1,
        no_match: 4,
        error: 0,
        total: 5
      })

      assert has_element?(
               view,
               "#mix-audd-result",
               "1 reconhecida · 4 sem resultado · 0 erros (de 5)"
             )

      Beatgrid.Mixes.broadcast(%{mix_id: ctx.mix.id, status: :recognized})
      assert has_element?(view, "#mix-audd-result", "1 reconhecida")

      view |> element("#mix-audd-result button") |> render_click()
      refute has_element?(view, "#mix-audd-result")
    end
  end

  describe "merge" do
    setup :recording

    test "a hidden predecessor must be shown before merging from either action", ctx do
      {:ok, fresh_segment} =
        Beatgrid.Mixes.update_segment(ctx.fresh, %{title: "Mossoró", artist: "Elino Julião"})

      {:ok, view, _} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}?situacao=fora")
      fresh = "#segment-metadata-#{ctx.fresh.id}"
      hint = "[data-seg]:has(#{fresh}) [data-same-song]"
      refute has_element?(view, "#segment-metadata-#{ctx.owned.id}")

      for selector <- [fresh, hint] do
        refute has_element?(view, "#{selector} button[phx-click=merge_segment]")
        assert has_element?(view, "#{selector} button[phx-click=show_previous]", "02:18")
        assert has_element?(view, "#{selector} button[phx-click=show_previous]", "Mossoró")
      end

      version = Beatgrid.Mixes.merge_version(ctx.owned, fresh_segment)
      render_click(view, "merge_segment", %{"id" => ctx.fresh.id, "version" => version})
      assert Repo.get(Segment, ctx.fresh.id)
      view |> element("#{hint} button") |> render_click()
      assert_patch(view, ~p"/sets-online/#{ctx.mix.id}")
      previous_id = ctx.owned.id
      assert_push_event(view, "mix-show-previous", %{id: ^previous_id})
      assert has_element?(view, "#segment-metadata-#{ctx.owned.id}")
      assert has_element?(view, "#{hint} button[phx-click=merge_segment]")
      assert length(Repo.all(Segment)) == 4
    end

    test "a change made by another window keeps both rows and refreshes the list", ctx do
      {:ok, view, _} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")
      {:ok, _} = Beatgrid.Mixes.update_segment(ctx.owned, %{title: "Nova edição"})

      view
      |> element("#segment-metadata-#{ctx.fresh.id} button[phx-click=merge_segment]")
      |> render_click()

      assert has_element?(view, "#segment-metadata-#{ctx.owned.id}", "Nova edição")
      assert render(view) =~ "Confira as duas faixas"
      assert Repo.get(Segment, ctx.fresh.id)
    end

    test "the same song twice in a row offers the merge; undo puts both back", ctx do
      {:ok, _} =
        Beatgrid.Mixes.update_segment(ctx.fresh, %{title: "mossoro", artist: "ELINO JULIÃO"})

      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")
      hint = "[data-seg]:has(#segment-metadata-#{ctx.fresh.id}) [data-same-song]"
      assert has_element?(view, hint, "Mesma música da faixa anterior")

      refute has_element?(
               view,
               "[data-seg]:has(#segment-metadata-#{ctx.owned.id}) [data-same-song]"
             )

      view |> element("#{hint} button") |> render_click()

      refute Repo.get(Segment, ctx.fresh.id)
      assert Repo.get!(Segment, ctx.owned.id).end_ms == 400_000
      assert has_element?(view, "#mix-segment-undo", "Faixas 3 e 4 juntadas. 3 faixas no set.")
      assert has_element?(view, "#mix-filter-all", "3")

      view |> element("#mix-segment-undo button") |> render_click()
      assert Repo.get!(Segment, ctx.fresh.id).start_ms == 300_000
      assert Repo.get!(Segment, ctx.owned.id).end_ms == 300_000
      refute has_element?(view, "#mix-segment-undo")
      assert has_element?(view, "#mix-filter-all", "4")
    end

    test "any other edit ends the undo window", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      view
      |> element("#segment-metadata-#{ctx.fresh.id} button[phx-click=merge_segment]")
      |> render_click()

      assert has_element?(view, "#mix-segment-undo")

      view |> form("#seg-name-#{ctx.untitled.id}", name: "Xote") |> render_submit()
      refute has_element?(view, "#mix-segment-undo")
      render_click(view, "undo_segment_edit")
      refute Repo.get(Segment, ctx.fresh.id)
    end

    test "the first track has no merge; a track that opens a DJ's part is refused", ctx do
      insert(:dj_part, mix: ctx.mix, position: 0, start_ms: 0, end_ms: 138_000, dj_name: "A")

      insert(:dj_part,
        mix: ctx.mix,
        position: 1,
        start_ms: 138_000,
        end_ms: 400_000,
        dj_name: "B"
      )

      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")

      refute has_element?(
               view,
               "#segment-metadata-#{ctx.untitled.id} button[phx-click=merge_segment]"
             )

      merge = "#segment-metadata-#{ctx.owned.id} button[phx-click=merge_segment]"
      assert has_element?(view, merge, "Juntar com a anterior")

      assert view |> element(merge) |> render_click() =~ "abre a parte de um DJ"
      assert Repo.get!(Segment, ctx.owned.id).start_ms == 138_000
      assert Repo.get!(Segment, ctx.missing.id).end_ms == 138_000
    end
  end

  describe "split at the player position" do
    setup :recording

    # The full-length player's clock drifts on long MP3s, so its reading is only a
    # proposal: nothing is stored until the DJ confirms the time on screen.
    test "the player's time opens a confirmation and writes nothing", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")
      assert has_element?(view, "#mix-player button#mix-split-here[data-mix-split]")

      render_hook(view, "split_at", %{"ms" => 201_337})

      assert has_element?(view, "#mix-split-confirm", "Dividir a Mossoró em")
      assert has_element?(view, "#mix-split-title .font-mono", "03:21")
      assert has_element?(view, "#mix-split-apply:not([disabled])", "Dividir em 03:21")
      assert has_element?(view, "#mix-split-confirm", "O arquivo de áudio não é alterado")
      assert length(Repo.all(Segment)) == 4
      assert Repo.get!(Segment, ctx.owned.id).end_ms == 300_000
    end

    test "the preview is cut by the server at the exact time that will be stored", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")
      render_hook(view, "split_at", %{"ms" => 201_337})

      src = "/sets-online/#{ctx.mix.id}/audio?from=201337&to=211337"
      assert has_element?(view, ~s|audio#mix-split-preview[preload=none][src="#{src}"]|)

      # The DJ hears the drift and moves the point; preview and button follow.
      view |> element("#mix-split-confirm button[phx-value-delta='-5000']") |> render_click()
      view |> element("#mix-split-confirm button[phx-value-delta='1000']") |> render_click()
      src = "/sets-online/#{ctx.mix.id}/audio?from=197337&to=207337"
      assert has_element?(view, ~s|audio#mix-split-preview[src="#{src}"]|)

      view |> element("#mix-split-apply") |> render_click()

      assert Repo.get!(Segment, ctx.owned.id).end_ms == 197_337
      new = Repo.get_by!(Segment, mix_id: ctx.mix.id, start_ms: 197_337)
      assert {new.end_ms, new.title, new.position} == {300_000, nil, 3}
      assert Repo.get!(Segment, ctx.fresh.id).position == 4
      refute has_element?(view, "#mix-split-confirm")
      assert has_element?(view, "#mix-segment-undo", "Faixa 3 dividida em 03:17")

      view |> element("#mix-segment-undo button") |> render_click()
      assert Repo.get!(Segment, ctx.owned.id).end_ms == 300_000
      refute Repo.get(Segment, new.id)
    end

    test "closer than five seconds to a limit cannot be confirmed", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}")
      render_hook(view, "split_at", %{"ms" => 140_000})

      assert has_element?(view, "#mix-split-apply[disabled]")
      assert has_element?(view, "#mix-split-confirm", "pelo menos 5 s")
      refute has_element?(view, "#mix-split-preview")

      # A forged confirmation is still refused by the domain.
      assert render_click(view, "confirm_split") =~ "pelo menos 5 s"
      assert length(Repo.all(Segment)) == 4

      view |> element("#mix-split-confirm button[phx-click=cancel_split]") |> render_click()
      refute has_element?(view, "#mix-split-confirm")
    end
  end

  describe "links from the index" do
    setup :recording

    test "?t= positions the player and ?recortar= opens the cut on that track", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}?t=62000")
      assert has_element?(view, "#mix-player[data-start-at='62000']")

      {:ok, cut, _html} =
        live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}?recortar=#{ctx.missing.id}")

      assert has_element?(cut, "#recorte-editor[data-origin-id='recorte-open-#{ctx.missing.id}']")
      assert has_element?(cut, "#recorte-editor input[name=title][value=Taieiras]")

      {:ok, plain, _html} = live(ctx.conn, ~p"/sets-online/#{ctx.mix.id}?t=abc&recortar=nada")
      refute has_element?(plain, "#mix-player[data-start-at]")
      refute has_element?(plain, "#recorte-editor")
    end
  end
end
