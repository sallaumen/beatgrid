defmodule BeatgridWeb.TrackLiveBenchTest do
  # async: false — the quarantine test points the global :library_root at a tmp dir.
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  alias Beatgrid.Library.{FileInfo, Marker, TrackLyrics, Tracks}
  alias Beatgrid.{Playback, Repo}
  alias Beatgrid.Workers.{GainApplyWorker, IntegrityCheckWorker, LoudnessWorker}

  setup :isolate_library_root

  @secret "Costura a garoa de cobre"

  defp auto(ms, type, extra \\ %{}),
    do: Map.merge(%{"ms" => ms, "type" => type, "source" => "auto", "label" => nil}, extra)

  defp bench(attrs \\ []) do
    insert(
      :track,
      Keyword.merge(
        [duration_ms: 200_000, analyzed_at: ~U[2026-01-01 00:00:00Z], integrity_status: :ok],
        attrs
      )
    )
  end

  defp lyrics(track, lines),
    do: Repo.insert!(%TrackLyrics{track_id: track.id, sha256: "abc", file: %{}, lines: lines})

  defp open(conn, track) do
    {:ok, view, html} = live(conn, ~p"/track/#{track.id}")
    {view, html}
  end

  describe "faixa-1: final sagrado" do
    test "the switch writes the field, tells the booth and shows on the header and the exit",
         %{conn: conn} do
      track = bench(cue_points: [auto(180_000, "outro", %{"drop_db" => 7.0})])
      Playback.subscribe_markers()
      {view, _} = open(conn, track)

      assert has_element?(view, "#track-sacred-toggle[role=switch][aria-checked=false]")
      refute has_element?(view, "#track-sacred-badge")

      view |> element("#track-sacred-toggle") |> render_click()

      assert Tracks.get(track.id).sacred_ending
      id = track.id
      assert_receive {:markers_changed, ^id}
      assert has_element?(view, "#track-sacred-toggle[aria-checked=true]")
      assert has_element?(view, "header #track-sacred-badge", "Final sagrado")
      assert has_element?(view, "#track-exit[data-verdict=sacred]", "A saída é ignorada")
      assert has_element?(view, "#track-tabpanel-markers", "ignorada pelo Auto")

      view |> element("#track-sacred-toggle") |> render_click()
      refute Tracks.get(track.id).sacred_ending
      refute has_element?(view, "#track-sacred-badge")
    end
  end

  describe "faixa-2: marking and adjusting" do
    test "four typed marking controls stay disabled until this tab plays the track", %{conn: conn} do
      {view, _} = open(conn, bench())

      for {type, key} <- [{"intro", "I"}, {"cue", "C"}, {"vocal", "V"}, {"outro", "O"}] do
        assert has_element?(
                 view,
                 "fieldset#track-add-marker[disabled] button[data-mark-type=#{type}][aria-keyshortcuts=#{key}][phx-click*='#{type}']"
               )
      end
    end

    test "a typed time moves the marker; a malformed or outside one is refused in place",
         %{conn: conn} do
      track = bench(cue_points: [auto(600, "intro"), %{"ms" => 30_000, "label" => "virada"}])
      {view, _} = open(conn, track)
      form = "#track-markers form[phx-submit=move_marker]:has(input[value='0:30,000'])"

      view |> form(form, position: "0:37,250") |> render_submit()

      assert [_, %{"ms" => 37_250, "label" => "virada"} = moved] = Tracks.get(track.id).cue_points
      refute Marker.auto?(moved)
      assert has_element?(view, "#track-markers input[name=position][value='0:37,250']")

      form = "#track-markers form[phx-submit=move_marker]:has(input[value='0:37,250'])"
      view |> form(form, position: "2:88") |> render_submit()
      assert has_element?(view, "#track-marker-error[role=alert]", "0:37,250")
      view |> form(form, position: "9:00,000") |> render_submit()
      assert has_element?(view, "#track-marker-error[role=alert]", "dentro da faixa")
      assert [_, ^moved] = Tracks.get(track.id).cue_points
    end

    test "nudges step a tenth of a second or to the neighbouring analysed beat", %{conn: conn} do
      track =
        bench(
          cue_points: [%{"ms" => 30_000, "label" => nil}],
          beat_times_ms: [29_480, 30_010, 30_540]
        )

      {view, _} = open(conn, track)
      nudge = fn attr -> "#track-markers button[phx-click=nudge_marker][#{attr}]" end

      view |> element(nudge.("phx-value-delta_ms='100'")) |> render_click()
      assert [%{"ms" => 30_100}] = Tracks.get(track.id).cue_points
      view |> element(nudge.("phx-value-beats='1'")) |> render_click()
      assert [%{"ms" => 30_540}] = Tracks.get(track.id).cue_points
      view |> element(nudge.("phx-value-beats='-1'")) |> render_click()
      assert [%{"ms" => 30_010}] = Tracks.get(track.id).cue_points
    end

    test "the ruler places markers and voiced stretches without printing a word", %{conn: conn} do
      track = bench(cue_points: [auto(100_000, "cue")])
      lyrics(track, [%{"ms" => 50_000, "end_ms" => 60_000, "label" => @secret}])
      {view, _} = open(conn, track)

      ruler = view |> element("#track-ruler") |> render()
      assert ruler =~ "left:50.0%"
      assert ruler =~ "left:25.0%;width:5.0%"
      refute ruler =~ @secret
    end

    test "the ruler carries the waveform of the record on screen", %{conn: conn} do
      track = bench(cue_points: [])
      {view, _} = open(conn, track)

      assert has_element?(
               view,
               ~s(#track-ruler canvas#track-wave-#{track.id}[data-src^="/audio/#{track.id}/waveform"])
             )
    end
  end

  describe "faixa-3: exit verdict" do
    test "an exit inside the last phrase says so with times only and moves past the voice",
         %{conn: conn} do
      track = bench(cue_points: [auto(150_000, "outro", %{"drop_db" => 7.1})])

      lyrics(track, [
        %{"ms" => 148_000, "end_ms" => 152_000, "voice_end_ms" => 151_000, "label" => @secret}
      ])

      {view, _} = open(conn, track)
      verdict = view |> element("#track-exit") |> render()

      assert verdict =~ "Corta frase."
      assert verdict =~ "2:31,000"
      assert verdict =~ "queda 7,1 dB"
      assert verdict =~ "restam 50,0 s"
      refute verdict =~ @secret

      view |> element("#track-exit-move", "Mover saída para 2:31,500") |> render_click()

      assert [%{"ms" => 151_500, "type" => "outro", "source" => "manual"}] =
               Tracks.get(track.id).cue_points

      assert has_element?(view, "#track-exit[data-verdict=clear]", "A marca é sua")
    end

    test "a track without an exit, and one whose exit has no measured fall", %{conn: conn} do
      {view, _} = open(conn, bench())
      assert has_element?(view, "#track-exit[data-verdict=no_outro]", "Sem saída marcada.")
      assert has_element?(view, "#track-exit button[phx-click=detect_markers]")

      {view, _} = open(conn, bench(cue_points: [auto(180_000, "outro")]))

      assert has_element?(
               view,
               "#track-exit[data-verdict=no_drop]",
               "O Auto espera o último som."
             )
    end
  end

  describe "faixa-4: health strip" do
    test "reads the shared health and starts the missing work on this one track", %{conn: conn} do
      track = bench(integrity_status: :unchecked, quality_issues: [:missing_tags, :low_bitrate])
      {view, html} = open(conn, track)

      refute html =~ "Ganho recomendado</dt>"
      assert has_element?(view, "#track-health-file", "Não verificado")

      assert has_element?(
               view,
               "#track-health-quality a[href='#track-versions']",
               "Bitrate baixo"
             )

      assert has_element?(view, "#track-health-quality", "Sem tags")
      assert has_element?(view, "#track-health-lyrics", "Sem transcrição")
      # no trusted outro only means the record plays out: not a warning on its own
      refute has_element?(view, "#track-health-markers", "Sem saída")

      view |> element("#track-health-volume button", "Medir") |> render_click()
      assert_enqueued(worker: LoudnessWorker, args: %{track_id: track.id})
      assert has_element?(view, "#track-health-volume [role=status]", "Na fila")
      refute has_element?(view, "#track-health-volume button")

      view |> element("#track-health-file button", "Verificar agora") |> render_click()
      assert_enqueued(worker: IntegrityCheckWorker, args: %{track_id: track.id})
    end

    test "a broken file the DJ repaired elsewhere shows its new verdict when the check ends",
         %{conn: conn} do
      track = bench(integrity_status: :corrupt)
      {view, _} = open(conn, track)
      view |> element("#track-health-file button", "Verificar agora") |> render_click()
      assert has_element?(view, "#track-health-file [role=status]", "Na fila")

      {:ok, _} = Tracks.update(track, %{integrity_status: :ok})
      send(view.pid, {:integrity_checked, Ecto.UUID.generate()})
      assert has_element?(view, "#track-health-file [role=status]", "Na fila")
      send(view.pid, {:integrity_checked, track.id})
      assert has_element?(view, "#track-health-file", "Íntegro")
      refute has_element?(view, "#track-health-file button")
      refute has_element?(view, "#track-health-file [role=status]")
    end

    test "a file the scan could not read opens as corrupt, whatever the integrity check says",
         %{conn: conn} do
      for integrity <- [:unchecked, :ok] do
        {view, _} =
          open(conn, bench(integrity_status: integrity, quality_issues: [:corrupt]))

        assert has_element?(view, "#track-health-file", "Corrompido")
        assert has_element?(view, "#track-health-file button", "Verificar agora")
        refute has_element?(view, "#play-track")
        refute has_element?(view, "#track-use-in-set")
      end
    end

    test "pending gain is applied through the batch worker, after a confirmation", %{conn: conn} do
      track = bench(loudness_lufs: -22.0, true_peak_dbtp: -9.0)
      {view, _} = open(conn, track)

      assert has_element?(view, "#track-health-volume", "Falta +")

      view
      |> element("#track-health-volume button[data-confirm]", "Aplicar ganho")
      |> render_click()

      assert [%{args: %{"track_id" => id, "batch_id" => batch}}] =
               all_enqueued(worker: GainApplyWorker)

      assert id == track.id and is_binary(batch)
    end

    test "a healthy, applied track reads as ready", %{conn: conn} do
      track =
        bench(
          loudness_lufs: Beatgrid.Loudness.target_lufs(),
          true_peak_dbtp: -6.0,
          gain_applied_at: ~U[2026-01-01 00:00:00Z],
          gain_applied_db: 7.6,
          bpm_detected: 120.0,
          cue_points: [%{"ms" => 180_000, "type" => "outro", "label" => nil}]
        )

      lyrics(track, [%{"ms" => 1_000, "label" => @secret}])
      {view, _} = open(conn, track)

      assert has_element?(view, "#track-health-file", "Íntegro")
      assert has_element?(view, "#track-health-quality", "Sem pendências")
      assert has_element?(view, "#track-health-volume", "+7.6 dB aplicado")
      assert has_element?(view, "#track-health-lyrics", ~r{1 linha\b})
      assert has_element?(view, "#track-health-markers", "Conferidos")
      refute has_element?(view, "#track-health button")
      refute view |> element("#track-health") |> render() =~ @secret
    end
  end

  describe "faixa-5: reviewing what the detector marked" do
    test "confirm keeps the position and marks the row; a repeated cue becomes the chorus",
         %{conn: conn} do
      repeated = auto(50_000, "cue", %{"role" => "repeated_vocal", "repeat_ms" => 118_700})
      track = bench(cue_points: [auto(600, "intro"), repeated])
      {view, _} = open(conn, track)

      assert has_element?(view, "#track-review-count", "2 de 2 por conferir")
      assert has_element?(view, "#track-markers", "refrão? repete em 1:58,700")
      # A repeated cue is confirmed as the chorus or discarded, never silently made manual.
      refute has_element?(view, "button[phx-click=confirm_marker][phx-value-ms='50000']")

      view |> element("button[phx-click=confirm_marker][phx-value-ms='600']") |> render_click()

      assert [%{"ms" => 600, "source" => "manual", "detected_ms" => 600}, ^repeated] =
               Tracks.get(track.id).cue_points

      assert has_element?(view, "#track-marker-600", "conferido")
      assert has_element?(view, "#track-review-count", "1 de 2 por conferir")

      view |> element("button[phx-click=confirm_chorus][phx-value-ms='50000']") |> render_click()

      assert [_, %{"ms" => 50_000, "role" => "chorus", "source" => "manual"}] =
               Tracks.get(track.id).cue_points

      refute has_element?(view, "#track-review-count")
      refute has_element?(view, "#chorus-review")
    end

    test "sequence review auditions each pending marker and takes Enter, arrows and Backspace",
         %{conn: conn} do
      track = bench(cue_points: [auto(600, "intro"), auto(60_000, "cue"), auto(180_000, "outro")])
      {view, _} = open(conn, track)

      view |> element("#track-review-start") |> render_click()
      assert_push_event(view, "track:audition", %{at_ms: 0})
      assert has_element?(view, "#track-workspace[data-reviewing]")
      assert has_element?(view, "#track-review-status[role=status]", "Enter")

      render_hook(view, "review_key", %{"key" => "Enter"})
      assert_push_event(view, "track:audition", %{at_ms: 56_000})

      render_hook(view, "review_key", %{"key" => "ArrowRight"})
      assert_push_event(view, "track:audition", %{at_ms: 56_100})
      render_hook(view, "review_key", %{"key" => "Enter"})
      assert_push_event(view, "track:audition", %{at_ms: 176_000})

      render_hook(view, "review_key", %{"key" => "Backspace"})

      assert [
               %{"ms" => 600, "source" => "manual"},
               %{"ms" => 60_100, "source" => "manual", "detected_ms" => 60_000}
             ] = Tracks.get(track.id).cue_points

      refute has_element?(view, "#track-workspace[data-reviewing]")
      assert has_element?(view, "#track-review-done[role=status]")
      refute has_element?(view, "#track-review-start")
    end

    test "the transcript is the second tab of the same panel", %{conn: conn} do
      track = bench()
      lyrics(track, [%{"ms" => 1_000, "label" => @secret}])
      {view, _} = open(conn, track)

      assert has_element?(view, "#track-tab-markers[role=tab][aria-selected=true]")
      assert has_element?(view, "#track-tabpanel-lyrics[hidden]")
      view |> element("#track-tab-lyrics", "Letra") |> render_click()
      assert has_element?(view, "#track-tab-lyrics[aria-selected=true]")
      refute has_element?(view, "#track-tabpanel-lyrics[hidden]")
      assert has_element?(view, "#track-tabpanel-markers[hidden]")
    end
  end

  describe "faixa-6: removing a track" do
    @tag :tmp_dir
    test "quarantine is the default and keeps the audio; deletion stays separate and confirmed",
         %{conn: conn, tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "_Inbox"))
      path = Path.join(root, "_Inbox/song.mp3")
      File.write!(path, "audio")

      track =
        bench(
          rel_path: "_Inbox/song.mp3",
          filename: "song.mp3",
          content_sha256: FileInfo.sha256(path)
        )

      {view, _} = open(conn, track)

      refute has_element?(view, "button[phx-click=delete_track]")
      view |> element("#track-remove button[phx-click=prepare_delete]") |> render_click()
      assert has_element?(view, "[role=alertdialog]", "O arquivo sai do disco e não tem volta.")
      assert has_element?(view, "[role=alertdialog] button[phx-click=delete_track]")
      view |> element("#cancel-delete") |> render_click()
      refute has_element?(view, "button[phx-click=delete_track]")
      refute has_element?(view, "#track-quarantine[data-confirm]")

      view |> element("#track-quarantine", "Mover para a quarentena") |> render_click()

      moved = Tracks.get(track.id)
      assert moved.status == :quarantined
      assert File.read!(Path.join(root, moved.rel_path)) == "audio"
      assert has_element?(view, "#track-notice", "quarentena")
      refute has_element?(view, "#track-quarantine")
      assert has_element?(view, "#track-health-file a[href='/resgate#arquivo-#{track.id}']")
    end
  end
end
