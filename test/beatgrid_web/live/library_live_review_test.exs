defmodule BeatgridWeb.LibraryLiveReviewTest do
  # async: false — quarantine and the suggestion apply move real files under an
  # overridden :library_root, and the genre tag write uses the global Mox stub.
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Phoenix.LiveViewTest
  import Mox
  import Beatgrid.Factory

  alias Beatgrid.Library.{RenameSuggestion, TrackLyrics, Tracks}
  alias Beatgrid.{Loudness, Organization, Repo}

  alias Beatgrid.Workers.{
    AnalyzeWorker,
    GainApplyWorker,
    IntegrityCheckWorker,
    MarkerAnalyzeWorker,
    ReviewApplyWorker,
    VocalReviewWorker
  }

  setup :set_mox_global
  setup :isolate_library_root

  setup tags do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
    insert(:genre_folder, key: "forro", display_name: "Forró", dir_name: "Forró")
    if root = tags[:tmp_dir], do: File.mkdir_p!(Path.join(root, "_Inbox"))
    stub(Beatgrid.Tagging.Mock, :write_genre, fn _path, _genre -> :ok end)
    :ok
  end

  # Nothing for Health to report: lyrics, a trusted exit, a BPM, gain inside tolerance.
  defp healthy(attrs) do
    track =
      insert(
        :track,
        Keyword.merge(
          [
            integrity_status: :ok,
            duration_ms: 200_000,
            cue_points: [%{"ms" => 180_000, "type" => "outro", "label" => "Saída"}],
            bpm_detected: 120.0,
            loudness_lufs: Loudness.target_lufs(),
            true_peak_dbtp: -6.0
          ],
          attrs
        )
      )

    Repo.insert!(%TrackLyrics{
      track_id: track.id,
      sha256: "abc",
      file: %{},
      lines: [%{"ms" => 1_000, "label" => "Olha pro céu"}]
    })

    track
  end

  defp row(track), do: "#library-track-#{track.id}"
  defp check(view, track), do: view |> element("#{row(track)} [data-select]") |> render_click()

  defp move_suggestion(track, to) do
    {:ok, suggestion} =
      Organization.create_suggestion(%{
        track_id: track.id,
        from_rel_path: track.rel_path,
        to_genre_folder: to,
        source: :claude,
        confidence: 0.92
      })

    suggestion
  end

  describe "biblioteca-4: the dense row" do
    test "shows the duration, a bare energy number and no placeholders", %{conn: conn} do
      track =
        healthy(
          tag_title: "Sina",
          tag_artist: "Djavan",
          # The factory skips the changeset, so the sort key is set by hand; without it
          # both rows tie on a nil artist and the order falls to same-millisecond UUIDs.
          norm_artist: "djavan",
          soundcharts_song: build(:soundcharts_song, energy: 0.63)
        )

      bare = insert(:track, tag_title: "Sem dados", tag_artist: nil)

      {:ok, view, html} = live(conn, ~p"/")
      assert has_element?(view, "#{row(track)} .lib-length", "3:20")
      assert has_element?(view, "#{row(track)} [aria-label='Energia 63%']", "63")
      refute has_element?(view, "#{row(track)} [aria-label='Energia 63%']", "%")
      assert has_element?(view, "#{row(bare)} p", "sem artista")
      refute html =~ "sem pasta"
      refute html =~ "SEM MATCH"
      # A track without an artist no longer opens the list.
      assert :binary.match(html, row_id(track)) < :binary.match(html, row_id(bare))
    end
  end

  defp row_id(track), do: "library-track-#{track.id}"

  describe "biblioteca-1: state column and Pendências filter" do
    test "a row shows its problems and a healthy row shows none", %{conn: conn} do
      fine = healthy(tag_title: "Pronta")
      gone = healthy(tag_title: "Sumiu", integrity_status: :missing_file, tags: ["com defeito"])

      {:ok, view, _html} = live(conn, ~p"/")
      refute has_element?(view, "#{row(fine)} [data-health]")
      assert has_element?(view, "#{row(gone)} [data-problem=missing_file]", "Arquivo ausente")
      assert has_element?(view, "#{row(gone)} [data-problem=defective]", "Com defeito")
    end

    test "a narrow row, which has no state column, carries its gravest problem", %{conn: conn} do
      fine = healthy(tag_title: "Pronta")
      gone = healthy(tag_title: "Sumiu", integrity_status: :missing_file, tags: ["com defeito"])

      {:ok, view, _html} = live(conn, ~p"/")
      compact = "#{row(gone)} [data-health-compact]"
      assert has_element?(view, "#{compact} [data-problem=missing_file]", "Arquivo ausente")
      refute has_element?(view, "#{compact} [data-problem=defective]")
      assert has_element?(view, compact, "+1")
      refute has_element?(view, "#{row(fine)} [data-health-compact]")
    end

    test "the filter panel counts each problem and the URL carries the choice", %{conn: conn} do
      fine = healthy(tag_title: "Pronta")
      gone = healthy(tag_title: "Sumiu", integrity_status: :missing_file)

      {:ok, view, _html} = live(conn, ~p"/")
      missing = "#library-problems button[phx-value-problem=missing_file]"
      assert has_element?(view, missing, "1")
      assert has_element?(view, "#library-problems button[phx-value-problem=corrupt][disabled]")

      view |> element(missing) |> render_click()
      assert_patch(view, "/?problema=missing_file")
      assert has_element?(view, row(gone))
      refute has_element?(view, row(fine))
      assert has_element?(view, "#library-remove-problema", "Pendência: Arquivo ausente")
      assert has_element?(view, missing <> "[aria-pressed=true]")

      view |> element("#library-select-filtered", "Selecionar as 1") |> render_click()
      assert has_element?(view, "#library-batch-bar", "1 selecionada")

      view |> element("#library-remove-problema") |> render_click()
      assert_patch(view, "/")
      assert has_element?(view, row(fine))
    end

    test "a deep link filters, a chip click filters and an unknown problem is dropped", %{
      conn: conn
    } do
      fine = healthy(tag_title: "Pronta")
      marked = healthy(tag_title: "Riscada", tags: ["com defeito"])

      {:ok, view, _html} = live(conn, ~p"/?problema=defective")
      assert has_element?(view, row(marked))
      refute has_element?(view, row(fine))

      {:ok, view, _html} = live(conn, ~p"/?problema=nonsense")
      assert has_element?(view, row(fine))
      refute has_element?(view, "#library-remove-problema")

      view
      |> element("#{row(marked)} .lib-state .libwide\\:hidden button[data-problem=defective]")
      |> render_click()

      assert_patch(view, "/?problema=defective")
    end

    test "sorting by Estado lists the gravest first", %{conn: conn} do
      fine = healthy(tag_title: "Pronta", norm_artist: "a")
      marked = healthy(tag_title: "Riscada", norm_artist: "b", tags: ["com defeito"])
      gone = healthy(tag_title: "Sumiu", norm_artist: "c", integrity_status: :missing_file)

      {:ok, view, _html} = live(conn, ~p"/")
      html = view |> element("button[phx-click=sort][phx-value-by=state]") |> render_click()
      assert_patch(view, "/?dir=asc&sort=state")
      [first, second, third] = Enum.map([gone, marked, fine], &:binary.match(html, row_id(&1)))
      assert first < second and second < third
    end
  end

  describe "biblioteca-3: marking on the row" do
    test "a key rates the cursor row, and a selection turns that off", %{conn: conn} do
      track = healthy(tag_title: "Sina")
      other = healthy(tag_title: "Outra")

      {:ok, view, _html} = live(conn, ~p"/")
      render_hook(view, "rate_key", %{"id" => track.id, "n" => "7"})
      assert Tracks.get(track.id).rating == 7
      assert has_element?(view, "#{row(track)} button[phx-click=rating_open]", "7")

      render_hook(view, "rate_key", %{"id" => track.id, "n" => "x"})
      assert Tracks.get(track.id).rating == 7

      check(view, other)
      render_hook(view, "rate_key", %{"id" => track.id, "n" => "2"})
      assert Tracks.get(track.id).rating == 7
    end

    test "an Ouro candidate is confirmed or refused, and a confirmed star undoes", %{conn: conn} do
      yes = healthy(tag_title: "Rara", gold_status: :candidate)
      no = healthy(tag_title: "Comum", gold_status: :candidate)

      {:ok, view, _html} = live(conn, ~p"/")

      view
      |> element("#{row(yes)} button[phx-click=set_gold][phx-value-gold=true]")
      |> render_click()

      view
      |> element("#{row(no)} button[phx-click=set_gold][phx-value-gold=false]")
      |> render_click()

      assert Tracks.get(yes.id).gold_manual == true
      assert Tracks.get(no.id).gold_manual == false
      refute has_element?(view, "#{row(no)} button[phx-click=set_gold]")
      refute has_element?(view, "#{row(no)} button[phx-click=toggle_gold]")

      view |> element("#{row(yes)} button[phx-click=toggle_gold]") |> render_click()
      assert Tracks.get(yes.id).gold_manual == nil

      # G on a candidate confirms it.
      render_hook(view, "toggle_gold", %{"id" => yes.id})
      assert Tracks.get(yes.id).gold_manual == true
    end

    test "tags are added and removed on the row, and D toggles the defect mark", %{conn: conn} do
      track = healthy(tag_title: "Sina", tags: ["pico"])

      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#{row(track)} span[title='Tag pico']")

      view |> element("#library-tag-trigger-#{track.id}") |> render_click()
      view |> form("#library-tag-form-#{track.id}", %{tag: " fim de noite "}) |> render_submit()
      assert Tracks.get(track.id).tags == ["pico", "fim de noite"]
      refute has_element?(view, "#library-tag-actions-#{track.id}")

      view |> element("#library-tag-trigger-#{track.id}") |> render_click()
      view |> element("button[phx-click=remove_tag][phx-value-tag=pico]") |> render_click()
      assert Tracks.get(track.id).tags == ["fim de noite"]

      render_hook(view, "toggle_defect", %{"id" => track.id})
      assert "com defeito" in Tracks.get(track.id).tags
      assert has_element?(view, "#{row(track)} [data-problem=defective]")
      assert has_element?(view, "#library-problems button[phx-value-problem=defective]", "1")

      render_hook(view, "toggle_defect", %{"id" => track.id})
      assert Tracks.get(track.id).tags == ["fim de noite"]
      refute has_element?(view, "#{row(track)} [data-health]")
    end

    test "a mark starts from the stored track, not from the row as it was loaded", %{conn: conn} do
      track = healthy(tag_title: "Sina", tags: ["pico"])

      {:ok, view, _html} = live(conn, ~p"/")
      # The booth tags the track after this list was loaded.
      {:ok, _} = Tracks.update(Tracks.get(track.id), %{tags: ["pico", "fim de noite"]})

      render_hook(view, "toggle_defect", %{"id" => track.id})
      assert Tracks.get(track.id).tags == ["pico", "fim de noite", "com defeito"]

      # ...and marks it itself: D here takes the mark off instead of adding a second one.
      {:ok, _} = Tracks.update(Tracks.get(track.id), %{tags: ["pico", "Com Defeito "]})
      {:ok, view, _html} = live(conn, ~p"/")
      {:ok, _} = Tracks.update(Tracks.get(track.id), %{tags: ["pico"]})

      render_hook(view, "toggle_defect", %{"id" => track.id})
      assert Tracks.get(track.id).tags == ["pico", "com defeito"]

      view |> element("#library-tag-trigger-#{track.id}") |> render_click()
      {:ok, _} = Tracks.update(Tracks.get(track.id), %{tags: ["pico", "com defeito", "xote"]})
      view |> form("#library-tag-form-#{track.id}", %{tag: "raro"}) |> render_submit()
      assert Tracks.get(track.id).tags == ["pico", "com defeito", "xote", "raro"]
    end

    test "only a defect mark re-reads the Pendências counts", %{conn: conn} do
      track = healthy(tag_title: "Sina")
      missing = "#library-problems button[phx-value-problem=missing_file]"

      {:ok, view, _html} = live(conn, ~p"/")
      # A file vanishes behind the list's back: no event tells this screen.
      healthy(tag_title: "Sumiu", integrity_status: :missing_file)

      # Ratings, Ouro and ordinary tags are not health facts, so they reuse the counts.
      render_hook(view, "rate_key", %{"id" => track.id, "n" => "7"})
      render_hook(view, "toggle_gold", %{"id" => track.id})
      render_hook(view, "add_tag", %{"track_id" => track.id, "tag" => "pico"})
      assert has_element?(view, "#{missing}[disabled]", "0")

      render_hook(view, "toggle_defect", %{"id" => track.id})
      assert has_element?(view, "#library-problems button[phx-value-problem=defective]", "1")
      assert has_element?(view, missing, "1")
    end
  end

  describe "biblioteca-2: fixing a selection" do
    test "a row is selected without a mode and Shift+click takes the range", %{conn: conn} do
      [a, b, c] =
        for {title, artist} <- [{"A", "a"}, {"B", "b"}, {"C", "c"}],
            do: healthy(tag_title: title, norm_artist: artist)

      {:ok, view, _html} = live(conn, ~p"/")
      refute has_element?(view, "#library-batch-bar")
      assert has_element?(view, "#{row(a)} [data-select][aria-pressed=false]")

      render_hook(view, "select_range", %{"from" => a.id, "to" => c.id})
      assert has_element?(view, "#library-batch-bar", "3 selecionadas")
      assert has_element?(view, "#{row(b)} [data-select][aria-pressed=true]")

      render_hook(view, "select_range", %{"from" => a.id, "to" => Ecto.UUID.generate()})
      assert has_element?(view, "#library-batch-bar", "3 selecionadas")
    end

    test "each fix says how many tracks take it and queues only those", %{conn: conn} do
      loud = healthy(tag_title: "Baixa", loudness_lufs: -20.0, true_peak_dbtp: -8.0)
      level = healthy(tag_title: "No alvo")

      {:ok, view, _html} = live(conn, ~p"/")
      check(view, loud)
      check(view, level)

      gain = "#library-batch-bar button[phx-value-action=gain]"
      assert has_element?(view, gain, "1")
      # A fix nobody needs stays out, and one the whole selection takes repeats no count.
      refute has_element?(view, "#library-batch-bar button[phx-value-action=lyrics]")
      refute has_element?(view, "#library-batch-bar button[phx-value-action=markers]", "2")
      refute has_element?(view, "#library-keys")

      view |> element(gain) |> render_click()
      assert [%{args: %{"track_id" => queued}}] = all_enqueued(worker: GainApplyWorker)
      assert queued == loud.id
      assert has_element?(view, "#library-job-toast", "Ganho na fila para 1 faixa.")
      assert has_element?(view, "#library-job-toast", "_Backups/Gain")
      assert has_element?(view, "#library-job-toast a[href='/jobs']")

      for {action, worker} <- [
            {"markers", MarkerAnalyzeWorker},
            {"analysis", AnalyzeWorker},
            {"integrity", IntegrityCheckWorker}
          ] do
        view |> element("#library-batch-bar button[phx-value-action=#{action}]") |> render_click()
        assert length(all_enqueued(worker: worker)) == 2
      end

      render_hook(view, "fix_selected", %{"action" => "rm -rf"})
      assert has_element?(view, "#library-batch-bar", "2 selecionadas")
    end

    @tag :tmp_dir
    test "lyrics are queued for the selected tracks without a transcript", %{
      conn: conn,
      tmp_dir: root
    } do
      File.write!(Path.join(root, "_Inbox/muda.mp3"), "audio")

      silent =
        insert(:track, rel_path: "_Inbox/muda.mp3", filename: "muda.mp3", tag_title: "Muda")

      {:ok, view, _html} = live(conn, ~p"/")
      check(view, silent)
      view |> element("#library-batch-bar button[phx-value-action=lyrics]") |> render_click()
      assert [%{args: %{"track_id" => queued}}] = all_enqueued(worker: VocalReviewWorker)
      assert queued == silent.id
    end

    test "a tag and a score reach the whole selection", %{conn: conn} do
      [a, b] = [healthy(tag_title: "A"), healthy(tag_title: "B", tags: ["pico"])]

      {:ok, view, _html} = live(conn, ~p"/")
      check(view, a)
      check(view, b)
      view |> form("#batch-tag", %{tag: "pico"}) |> render_submit()
      assert Tracks.get(a.id).tags == ["pico"]
      assert Tracks.get(b.id).tags == ["pico"]

      view |> form("#batch-rate", %{rating: "9"}) |> render_change()
      assert Tracks.get(a.id).rating == 9
      assert Tracks.get(b.id).rating == 9
    end

    @tag :tmp_dir
    test "quarantine names the tracks, waits for the confirmation and deletes nothing", %{
      conn: conn,
      tmp_dir: root
    } do
      File.write!(Path.join(root, "_Inbox/ruim.mp3"), "bytes")
      bad = healthy(rel_path: "_Inbox/ruim.mp3", filename: "ruim.mp3", tag_title: "Ruim")
      keep = healthy(tag_title: "Boa")

      {:ok, view, _html} = live(conn, ~p"/")
      check(view, bad)

      # Without the confirmation on screen the event does nothing.
      render_hook(view, "quarantine_selected", %{})
      assert Tracks.get(bad.id).status == :present

      view |> element("button[phx-click=quarantine_ask]") |> render_click()
      assert has_element?(view, "#library-quarantine-confirm li", "Ruim")
      assert has_element?(view, "#library-quarantine-confirm", "Nada é apagado")

      view |> element("button[phx-click=quarantine_cancel]") |> render_click()
      refute has_element?(view, "#library-quarantine-confirm")
      assert Tracks.get(bad.id).status == :present

      view |> element("button[phx-click=quarantine_ask]") |> render_click()
      html = view |> element("button[phx-click=quarantine_selected]") |> render_click()

      assert Tracks.get(bad.id).status == :quarantined
      assert File.read!(Path.join(root, "_Quarantine/ruim.mp3")) == "bytes"
      assert html =~ "1 faixa em _Quarantine. Nada foi apagado."
      refute has_element?(view, row(bad))
      assert has_element?(view, row(keep))
      refute has_element?(view, "#library-batch-bar")
    end
  end

  describe "biblioteca-5: a pending suggestion on its row" do
    @tag :tmp_dir
    test "accepting applies through the review job and can be undone", %{
      conn: conn,
      tmp_dir: root
    } do
      File.write!(Path.join(root, "_Inbox/song.mp3"), "audio")
      track = healthy(rel_path: "_Inbox/song.mp3", filename: "song.mp3", tag_title: "Xote")
      suggestion = move_suggestion(track, "mpb")

      {:ok, view, _html} = live(conn, ~p"/")
      offer = "#{row(track)} [data-suggestion='#{suggestion.id}']"
      assert has_element?(view, offer, "MPB")
      assert has_element?(view, offer, "92%")

      # Showing the suggestion moves nothing.
      assert File.exists?(Path.join(root, "_Inbox/song.mp3"))

      view |> element("#{offer} button[phx-click=accept_suggestion]") |> render_click()
      assert File.exists?(Path.join(root, "_Inbox/song.mp3"))
      assert [job] = all_enqueued(worker: ReviewApplyWorker)
      assert job.args == %{"ids" => [suggestion.id]}
      assert render(view) =~ "1 sugestão na fila para aplicar."

      assert :ok = perform_job(ReviewApplyWorker, job.args)
      html = render(view)
      assert html =~ "1 sugestão aplicada no disco."
      assert File.exists?(Path.join(root, "MPB/song.mp3"))
      assert Tracks.get(track.id).genre_folder == "mpb"
      refute has_element?(view, offer)
      assert has_element?(view, "button[phx-click=undo_move]")
    end

    test "refusing rejects the suggestion and leaves the track where it is", %{conn: conn} do
      track = healthy(tag_title: "Xote")
      suggestion = move_suggestion(track, "mpb")

      {:ok, view, _html} = live(conn, ~p"/")
      offer = "#{row(track)} [data-suggestion='#{suggestion.id}']"
      view |> element("#{offer} button[phx-click=reject_suggestion]") |> render_click()

      assert Organization.get(suggestion.id).status == :rejected
      assert all_enqueued(worker: ReviewApplyWorker) == []
      refute has_element?(view, offer)
      refute has_element?(view, "#{row(track)} [data-problem=move_pending]")

      # A suggestion that is not on screen is not accepted by id.
      render_hook(view, "accept_suggestion", %{"id" => suggestion.id})
      assert all_enqueued(worker: ReviewApplyWorker) == []
    end

    test "Outra… sends the chosen folder through the same apply", %{conn: conn} do
      track = healthy(tag_title: "Xote")
      suggestion = move_suggestion(track, "mpb")

      {:ok, view, _html} = live(conn, ~p"/")

      view
      |> element("#{row(track)} [data-suggestion] button[phx-click=folder_menu_toggle]")
      |> render_click()

      view |> element("button[phx-click=move_track][phx-value-to=forro]") |> render_click()
      edited = Organization.get(suggestion.id)
      assert {edited.to_genre_folder, edited.status} == {"forro", :approved}
      assert [%{args: %{"ids" => [id]}}] = all_enqueued(worker: ReviewApplyWorker)
      assert id == suggestion.id
    end

    test "a rename suggestion sits under the artist; the filter accepts them all", %{conn: conn} do
      track = healthy(tag_title: "Xote")

      rename =
        Repo.insert!(%RenameSuggestion{
          track_id: track.id,
          from_rel_path: track.rel_path,
          from_filename: track.filename,
          to_filename: "Artista - Xote.mp3",
          status: :pending
        })

      {:ok, view, _html} = live(conn, ~p"/?problema=rename_pending")

      assert has_element?(
               view,
               "#{row(track)} [data-suggestion='#{rename.id}']",
               "Artista - Xote.mp3"
             )

      assert has_element?(view, "#library-active-filters a[href='/revisao']")

      view |> element("#library-accept-filtered") |> render_click()
      assert [%{args: %{"ids" => [id]}}] = all_enqueued(worker: ReviewApplyWorker)
      assert id == rename.id
    end
  end
end
