defmodule BeatgridWeb.DiscotecagemLiveTest do
  # The console reports a shared process-owned now-playing pointer.
  use BeatgridWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  alias Beatgrid.Library.{Health, TrackLyrics, Tracks}
  alias Beatgrid.Playback
  alias Beatgrid.Repo
  alias Beatgrid.Sets
  alias Beatgrid.Sets.RecSetQuery

  defp set_with_tracks(names_bpms) do
    {:ok, set} = Sets.create("Festa")

    tracks =
      for {title, bpm} <- names_bpms do
        track =
          insert(:track,
            status: :present,
            tag_title: title,
            bpm_detected: bpm,
            duration_ms: 200_000,
            cue_points: [%{"ms" => 150_000, "type" => "outro", "source" => "auto"}]
          )

        {:ok, _} = Sets.append(set, track)
        track
      end

    {:ok, _} = Sets.connect_all(set)
    {set, tracks}
  end

  defp open_console(conn, set) do
    {:ok, view, _html} = live(conn, ~p"/discotecagem")
    render_change(view, "select_set", %{"set_id" => set.id})
    view
  end

  test "standby only offers unblocked records on a vacant deck and never starts it", %{conn: conn} do
    {set, [first]} = set_with_tracks([{"Agora", 110.0}])
    other = insert(:track, tag_title: "Depois", status: :present)
    bad = insert(:track, tag_title: "Quebrada", integrity_status: :corrupt, status: :present)
    view = open_console(conn, set)
    refute has_element?(view, "[data-standby]")
    render_hook(view, "set_loop", %{"on" => false})
    render_click(view, "play_set", %{})
    refute has_element?(view, "[data-standby][phx-value-track_id='#{first.id}']")
    refute has_element?(view, "[data-standby][phx-value-track_id='#{bad.id}']")
    assert_push_event(view, "dj_load", %{deck: "a", autoplay: true})
    view |> element("[data-standby][phx-value-track_id='#{other.id}']") |> render_click()
    assert_push_event(view, "dj_load", %{deck: "b", autoplay: false})
    assert Playback.now_playing() == %{track_id: first.id, set_id: set.id}
  end

  test "same-name sets stay distinguishable in the booth picker and open by id", %{conn: conn} do
    {:ok, first} = Sets.create_filled("Baile", [insert(:track, tag_title: "Feira de Mangaio")])
    {:ok, second} = Sets.create_filled("Baile", [insert(:track, tag_title: "Sala de Reboco")])
    {:ok, single} = Sets.create("Passagem de som")
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    for {set, opening} <- [{first, "Feira de Mangaio"}, {second, "Sala de Reboco"}] do
      option = "#dj-set-picker option[value='#{set.id}']"
      assert has_element?(view, option, "Baile · Abre com #{opening}")
      view |> form("#dj-set-picker", %{set_id: set.id}) |> render_change()
      assert_patch(view, ~p"/discotecagem?set=#{set.id}")
      assert has_element?(view, "#dj-set-picker option[selected][value='#{set.id}']")
    end

    assert has_element?(
             view,
             "#dj-set-picker option[value='#{single.id}']",
             ~r/^\s*Passagem de som\s*$/
           )

    opener = insert(:track, tag_title: "Asa Branca")
    {:ok, _} = Sets.append(first, opener)
    :ok = Sets.move(first, opener, :top)
    assert has_element?(view, "#dj-set-picker option[value='#{first.id}']", "Abre com Asa Branca")
    {:ok, _} = Sets.rename(second, "Outro baile")
    assert has_element?(view, "#dj-set-picker option[value='#{second.id}']", "Outro baile")
    refute has_element?(view, "#dj-set-picker option[value='#{first.id}']", "Abre com")
  end

  test "Marcar keeps a cue at the deck's needle on the track, and refuses a position past its end",
       %{conn: conn} do
    track = insert(:track, status: :present, tag_title: "Cantada", duration_ms: 180_000)
    {:ok, view, _html} = live(conn, ~p"/discotecagem")
    render_click(view, "load_deck", %{"deck" => "a", "track_id" => track.id})
    render_hook(view, "deck_loaded", %{"deck" => "a", "track_id" => track.id})

    render_hook(view, "mark_cue", %{"deck" => "a", "ms" => 42_500})
    assert [%{"ms" => 42_500}] = Beatgrid.Repo.reload!(track).cue_points
    assert_push_event(view, "dj_markers", %{})

    render_hook(view, "mark_cue", %{"deck" => "a", "ms" => 180_000})
    assert [%{"ms" => 42_500}] = Beatgrid.Repo.reload!(track).cue_points

    # A deck with nothing loaded, or a deck that is not a deck, marks nothing.
    render_hook(view, "mark_cue", %{"deck" => "b", "ms" => 1_000})
    render_hook(view, "mark_cue", %{"deck" => "c", "ms" => 1_000})
    assert length(Beatgrid.Repo.reload!(track).cue_points) == 1
  end

  test "a loaded deck carries its stored lyrics to the wave and lists each timed line",
       %{conn: conn} do
    sung = insert(:track, status: :present, tag_title: "Cantada", duration_ms: 180_000)
    plain = insert(:track, status: :present, tag_title: "Instrumental", duration_ms: 180_000)
    lines = [%{"ms" => 12_000, "end_ms" => 15_000, "label" => "Olha pro céu"}]
    Repo.insert!(%TrackLyrics{track_id: sung.id, sha256: "a", file: %{}, lines: lines})

    {:ok, view, _html} = live(conn, ~p"/discotecagem")
    render_click(view, "load_deck", %{"deck" => "b", "track_id" => sung.id})
    assert_push_event(view, "dj_load", %{deck: "b", track: %{lyrics: ^lines}})

    render_hook(view, "deck_loaded", %{"deck" => "b", "track_id" => sung.id})
    assert has_element?(view, "#dj-lyrics-b button[data-lyric-ms='12000']", "Olha pro céu")
    assert has_element?(view, "#dj-lyrics-b button[data-lyric-ms='12000']", "0:12")

    assert has_element?(view, "#dj-lyrics-b summary", "1 linha")

    render_hook(view, "deck_loaded", %{"deck" => "a", "track_id" => plain.id})
    refute has_element?(view, "#dj-lyrics-a")
    assert has_element?(view, "#dj-deck-a [title='Sem letra transcrita']", "Letra")
  end

  test "a sung phrase finds the track and loads it cued at that line, stopped", %{conn: conn} do
    sung = insert(:track, status: :present, tag_title: "Sem pista", duration_ms: 180_000)
    insert(:track, status: :present, tag_title: "Instrumental", duration_ms: 180_000)

    lines = [
      %{"ms" => 4_000, "label" => "Vem dançar comigo"},
      %{"ms" => 62_000, "label" => "Olha pro céu, meu amor"}
    ]

    Repo.insert!(%TrackLyrics{track_id: sung.id, sha256: "a", file: %{}, lines: lines})

    {:ok, view, _html} = live(conn, ~p"/discotecagem")
    render_change(form(view, "#dj-lib-search", %{"q" => "olha pro ceu"}))

    row = "#dj-library-track-#{sung.id}"
    assert has_element?(view, "#dj-lib-list li", "Sem pista")
    refute has_element?(view, "#dj-lib-list li", "Instrumental")
    assert has_element?(view, "#{row} .dj-source-lyric", "1:02")
    assert has_element?(view, "#{row} .dj-source-lyric mark", "Olha pro céu")

    view
    |> element("#{row} .dj-source-lyric button[phx-value-deck=b]")
    |> render_click()

    id = sung.id

    assert_push_event(view, "dj_load", %{
      deck: "b",
      track: %{id: ^id},
      autoplay: false,
      at_ms: 62_000
    })

    # A position from the client is a number inside the recording, or the start.
    for bad <- ["abc", "-5"] do
      render_click(view, "load_deck", %{"deck" => "a", "track_id" => id, "at_ms" => bad})
      assert_push_event(view, "dj_load", %{deck: "a", autoplay: false, at_ms: 0})
    end
  end

  test "a verse past the end of the recording loads at the start and says so", %{conn: conn} do
    short = insert(:track, status: :present, tag_title: "Regravada", duration_ms: 60_000)
    unmeasured = insert(:track, status: :present, tag_title: "Sem duração", duration_ms: nil)
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    # Without a measured duration the engine clamps against the decoded file.
    html =
      render_click(view, "load_deck", %{
        "deck" => "b",
        "track_id" => unmeasured.id,
        "at_ms" => "62000"
      })

    assert_push_event(view, "dj_load", %{deck: "b", autoplay: false, at_ms: 62_000})
    refute html =~ "fica depois do fim"

    html =
      render_click(view, "load_deck", %{"deck" => "a", "track_id" => short.id, "at_ms" => "62000"})

    assert_push_event(view, "dj_load", %{deck: "a", autoplay: false, at_ms: 0})
    assert html =~ "O verso de 1:02 fica depois do fim da faixa (1:00)"
  end

  test "a phrase sung more than once steps through its verses and loads the chosen one",
       %{conn: conn} do
    sung = insert(:track, status: :present, tag_title: "Refrão", duration_ms: 180_000)

    lines = [
      %{"ms" => 62_000, "label" => "Olha pro céu, meu amor"},
      %{"ms" => 90_000, "label" => "Olha pro céu de novo"},
      %{"ms" => 150_000, "label" => "olha pro ceu"}
    ]

    Repo.insert!(%TrackLyrics{track_id: sung.id, sha256: "a", file: %{}, lines: lines})
    {:ok, view, _html} = live(conn, ~p"/discotecagem")
    render_change(form(view, "#dj-lib-search", %{"q" => "olha pro ceu"}))

    row = "#dj-library-track-#{sung.id}"

    step = fn dir ->
      view |> element("#{row} button[phx-value-dir='#{dir}']") |> render_click()
    end

    # The row itself carries the line, so the controller's LOAD lands on it too.
    assert has_element?(view, "#{row}[data-lyric-ms='62000'] .dj-source-lyric", "1/3")

    step.(1)
    assert has_element?(view, "#{row}[data-lyric-ms='90000'] .dj-source-lyric", "2/3")
    # One polite announcement for the list, written only by the step (not per row).
    assert has_element?(view, "#dj-lib-announce[aria-live=polite]", "Verso 2 de 3, em 1:30")
    refute has_element?(view, "#dj-lib-list [aria-live]")
    assert has_element?(view, "#{row} .dj-source-lyric", "de novo")
    assert has_element?(view, "#{row} .dj-source-lyric button[phx-value-at_ms='90000']")

    # Back from the first verse is the last one: the final chorus is one press away.
    step.(-1)
    step.(-1)
    assert has_element?(view, "#{row}[data-lyric-ms='150000'] .dj-source-lyric", "3/3")

    render_change(form(view, "#dj-lib-search", %{"q" => "olha pro"}))
    assert has_element?(view, "#{row}[data-lyric-ms='62000'] .dj-source-lyric", "1/3")
  end

  test "a sung deck reads where the voice comes in and where it stops", %{conn: conn} do
    sung = insert(:track, status: :present, tag_title: "Cantada", duration_ms: 180_000)
    open_end = insert(:track, status: :present, tag_title: "Sem fim", duration_ms: 180_000)

    lines = [
      %{"ms" => 12_900, "end_ms" => 15_000, "voice_end_ms" => 14_200, "label" => "Olha pro céu"},
      %{"ms" => 150_000, "end_ms" => 156_000, "voice_end_ms" => 154_300, "label" => "Adeus"}
    ]

    Repo.insert!(%TrackLyrics{track_id: sung.id, sha256: "a", file: %{}, lines: lines})

    Repo.insert!(%TrackLyrics{
      track_id: open_end.id,
      sha256: "b",
      file: %{},
      lines: [%{"ms" => 8_000, "label" => "Sozinha"}]
    })

    {:ok, view, _html} = live(conn, ~p"/discotecagem")
    refute has_element?(view, "#dj-voice-a")

    render_hook(view, "deck_loaded", %{"deck" => "b", "track_id" => sung.id})
    # The entry floors and the exit rounds up: the reading never promises silence early.
    assert has_element?(view, "#dj-voice-b .font-mono", "0:12–2:35")
    assert has_element?(view, "#dj-voice-b[title*='0:25 de final sem voz']")
    # The same sentence without a mouse: read aloud in place, and written in the opened list.
    assert has_element?(view, "#dj-voice-b .sr-only", "0:25 de final sem voz")
    assert has_element?(view, "#dj-voice-b [aria-hidden=true] .font-mono", "0:12–2:35")
    assert has_element?(view, "#dj-lyrics-b .booth-lyrics-sheet", "0:25 de final sem voz")

    render_hook(view, "deck_loaded", %{"deck" => "a", "track_id" => open_end.id})
    assert view |> element("#dj-voice-a .font-mono") |> render() =~ ~r/>\s*0:08\s*</
    assert has_element?(view, ".dj-tool-shortcuts", "Letra")
    # booth_keys.js draws the list and the marks; the page only gives it the place and the switch.
    assert has_element?(view, "#dj-keys[hidden][phx-update=ignore]")
  end

  test "a song found by its title loads from the start even when it also sings the phrase",
       %{conn: conn} do
    titled = insert(:track, status: :present, tag_title: "Olha pro Céu", duration_ms: 180_000)
    lines = [%{"ms" => 62_000, "label" => "Olha pro céu, meu amor"}]
    Repo.insert!(%TrackLyrics{track_id: titled.id, sha256: "a", file: %{}, lines: lines})

    {:ok, view, _html} = live(conn, ~p"/discotecagem")
    render_change(form(view, "#dj-lib-search", %{"q" => "olha pro"}))

    row = "#dj-library-track-#{titled.id}"
    assert has_element?(view, "#{row} .dj-source-lyric", "1:02")
    refute has_element?(view, "#{row}[data-lyric-ms]")
  end

  test "the booth distinguishes a completed silent transcript from a missing one", %{conn: conn} do
    track = insert(:track, status: :present, duration_ms: 180_000)
    {:ok, view, _html} = live(conn, ~p"/discotecagem")
    load = %{"deck" => "a", "track_id" => track.id}
    render_click(view, "load_deck", load)
    assert_push_event(view, "dj_load", %{track: %{transcribed: false, lyrics: []}})

    Repo.insert!(%TrackLyrics{track_id: track.id, sha256: "a", file: %{}, lines: []})
    send(view.pid, {:lyrics_changed, track.id})
    assert_push_event(view, "dj_lyrics", %{transcribed: true, lyrics: []})
    render_click(view, "load_deck", %{load | "deck" => "b"})
    assert_push_event(view, "dj_load", %{track: %{transcribed: true, lyrics: []}})
  end

  test "lyrics finished while a deck is loaded reach that deck without a reload",
       %{conn: conn} do
    track = insert(:track, status: :present, tag_title: "Cantada", duration_ms: 180_000)
    {:ok, view, _html} = live(conn, ~p"/discotecagem")
    render_click(view, "load_deck", %{"deck" => "a", "track_id" => track.id})
    render_hook(view, "deck_loaded", %{"deck" => "a", "track_id" => track.id})
    refute has_element?(view, "#dj-lyrics-a")

    lines = [%{"ms" => 12_000, "label" => "Olha pro céu"}]
    Repo.insert!(%TrackLyrics{track_id: track.id, sha256: "a", file: %{}, lines: lines})
    track_id = track.id
    send(view.pid, {:lyrics_changed, track_id})

    assert_push_event(view, "dj_lyrics", %{track_id: ^track_id, lyrics: ^lines})
    assert has_element?(view, "#dj-lyrics-a button[data-lyric-ms='12000']", "Olha pro céu")
  end

  test "renders the console: decks, mixer, and the set picker", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/discotecagem")

    assert html =~ "Discotecagem"
    assert html =~ "Deck A"
    assert html =~ "Deck B"
    assert html =~ "Crossfader"
    assert html =~ "Controladora MIDI"
    assert html =~ "Escolher set…"
    assert has_element?(view, "#dj-mixer #dj-master-peak[aria-live=off]", ~r/^\s*$/)

    # headphone cue: per-deck PFL buttons + the routable phones output block
    for deck <- ["a", "b"] do
      assert has_element?(
               view,
               ~s(#dj-pfl-#{deck}[aria-label="Pré-escuta do deck #{String.upcase(deck)}"][aria-pressed="false"])
             )
    end

    assert html =~ "Fone (cue)"
    assert has_element?(view, "#dj-out-device.h-8")
    assert has_element?(view, "#dj-cue-device.h-8")
    assert has_element?(view, "#dj-out-device[aria-describedby=dj-out-recovery]")
    assert has_element?(view, "#dj-out-recovery[role=status]")
  end

  test "both decks identify each pad and disable the empty deck's controls", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    for deck <- ["a", "b"] do
      side = String.upcase(deck)

      for slot <- 1..4 do
        assert has_element?(
                 view,
                 ~s(button#dj-pad-#{deck}-#{slot}[type=button][title="Hot cue #{slot}"])
               )

        assert has_element?(view, "#dj-padlab-#{deck}-#{slot}.min-w-0.truncate")

        assert has_element?(
                 view,
                 "#dj-pad-#{deck}-#{slot}[disabled] .sr-only",
                 "Hot cue #{slot} do deck #{side}"
               )
      end

      for beats <- [1, 2, 4, 8] do
        unit = if beats == 1, do: "tempo", else: "tempos"

        assert has_element?(
                 view,
                 ~s(#dj-loops-#{deck}[disabled] #dj-loop-#{deck}-#{beats}[aria-label="Loop de #{beats} #{unit} no deck #{side}"][aria-pressed="false"])
               )
      end

      for {kind, name} <- [{"eco", "Eco na voz"}, {"salao", "Salão"}, {"radio", "Rádio"}] do
        assert has_element?(
                 view,
                 ~s(#dj-throws-#{deck} button#dj-throw-#{deck}-#{kind}[type=button][data-throw=#{kind}][data-state=off][aria-pressed="false"][aria-label="#{name} no deck #{side}"])
               )

        # The block picker is a disclosure (a group of buttons), not a menu.
        assert has_element?(
                 view,
                 ~s(#dj-throw-#{deck}-#{kind}[aria-expanded="false"][aria-controls="dj-blocks-#{deck}"])
               )

        refute has_element?(view, ~s(#dj-throw-#{deck}-#{kind}[aria-haspopup]))
      end

      refute has_element?(view, ~s(#dj-throws-#{deck} #dj-copilot-#{deck}))

      assert has_element?(
               view,
               ~s(#dj-jog-#{deck} svg#dj-fxring-#{deck}[data-mode=idle][aria-hidden=true])
             )

      assert has_element?(view, ~s(#dj-fxring-#{deck} path[data-mark="4"]))
    end
  end

  test "passage score panels adapt to their own width instead of the viewport", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    # One Auto for both decks: FX Auto in the header opens the bandeja, closed at first.
    assert has_element?(
             view,
             ~s(#dj-fxauto-group[role=group] button#dj-fxauto[aria-pressed="false"])
           )

    assert has_element?(
             view,
             ~s(#dj-fxsheet-toggle[aria-expanded="false"][aria-controls="dj-fxsheet"])
           )

    assert has_element?(view, ~s(#dj-fxsheet[hidden][aria-labelledby="dj-fxsheet-title"]))
    assert has_element?(view, ~s(#dj-fxsheet [data-sheet-pedals="voz"]))
    assert has_element?(view, ~s(#dj-fxsheet [data-sheet-pedals="banda"]))

    for id <- ["dj-room-score", "dj-rehearsal-score"] do
      assert has_element?(view, ~s(##{id}[class~="@container"]))
      assert has_element?(view, ~s(##{id} [data-score-metrics][class~="@md:grid-cols-3"]))
      refute has_element?(view, ~s(##{id} [data-score-metrics][class~="sm:grid-cols-3"]))
    end

    assert has_element?(
             view,
             ~s(#dj-room-score [data-score-reference-metrics][class~="@md:grid-cols-3"])
           )
  end

  test "the rehearsal title and close button stay outside the scrolling controls", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    dialog = "dialog#dj-rehearse-dialog[aria-labelledby=dj-rehearse-title]"
    assert has_element?(view, "#{dialog} > header #dj-rehearse-title", "Ensaiar a próxima")

    assert has_element?(
             view,
             ~s(#{dialog} > header button[data-close][aria-label="Fechar ensaio"])
           )

    assert has_element?(view, "#{dialog} > .overflow-y-auto canvas[data-wave=out]")
    assert has_element?(view, "#{dialog} > .overflow-y-auto button[data-replay-final]")
    assert has_element?(view, "#{dialog} > .overflow-y-auto button[data-arm]")
  end

  test "rehearsing opens a private comparison without binding a live transition", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    assert has_element?(view, ~s(button[aria-controls="dj-rehearse-dialog"]), "Ensaiar a próxima")
    assert has_element?(view, "#dj-rehearse-dialog canvas[data-wave=out]")
    assert has_element?(view, "#dj-rehearse-dialog canvas[data-wave=in]")

    assert has_element?(
             view,
             "#dj-rehearse-dialog canvas[data-gains][aria-describedby='dj-rehearsal-timing']"
           )

    assert has_element?(view, "#dj-rehearsal-timing[data-timing]")
    assert has_element?(view, "#dj-rehearse-dialog [data-timing]")

    assert has_element?(
             view,
             "#dj-room-score [data-score-panel][hidden]",
             "Último ensaio levado à pista"
           )

    assert has_element?(view, "#dj-room-score details[data-score-reference][hidden] summary")
    refute has_element?(view, "#dj-rehearsal-score [data-score-reference]")

    assert has_element?(
             view,
             "#dj-transitions + div #dj-program-score [data-score-panel][hidden]"
           )

    assert has_element?(view, "#dj-program-score [data-score-pair][hidden]")
    refute has_element?(view, "#dj-program-score [data-score-reference]")

    assert has_element?(view, "#dj-rehearsal [data-reservation] + #dj-room-score")
    refute has_element?(view, "#dj-rehearse-dialog #dj-room-score")

    assert has_element?(
             view,
             "#dj-rehearse-dialog [data-cue-assist][hidden] [data-cue-check]",
             "Verificar encaixe"
           )

    assert has_element?(view, "#dj-rehearse-dialog [data-cue-try][hidden]", "Experimentar ajuste")
    assert has_element?(view, "#dj-rehearse-dialog [data-cue-restore][hidden]", "Restaurar CUE")
    assert has_element?(view, "#dj-rehearse-dialog [data-cue-note][aria-live=polite]")

    assert has_element?(
             view,
             "#dj-rehearse-dialog details [data-sync-hint][hidden]",
             "O SYNC precisa do BPM dos dois decks."
           )

    manual = "#dj-rehearse-dialog details:not([open]) [data-side=into] [data-cue-manual]"
    assert has_element?(view, manual <> " button[data-cue-step=earlier]", "25 ms mais cedo")
    assert has_element?(view, manual <> " button[data-cue-step=later]", "25 ms mais tarde")
    refute has_element?(view, "#dj-rehearse-dialog [data-side=out] [data-cue-manual]")

    assert has_element?(
             view,
             "#dj-rehearse-dialog #dj-rehearsal-score [data-score-panel][hidden]"
           )

    assert has_element?(view, "#dj-rehearse-dialog button[data-copy-mix][disabled]")

    for side <- ["out", "into"] do
      assert has_element?(view, "#dj-rehearse-dialog fieldset[data-side=#{side}][disabled]")

      assert has_element?(
               view,
               "#dj-rehearse-dialog [data-side=#{side}] button[data-pulse-sync][hidden][disabled]"
             )
    end

    for side <- ["out", "into"], key <- ["rate", "level", "tone", "filter"] do
      id = "rehearsal-#{side}-#{key}"
      assert has_element?(view, "#dj-rehearse-dialog label[for=#{id}]")
      assert has_element?(view, "#dj-rehearse-dialog input##{id}[data-mix=#{key}]")
    end

    assert has_element?(view, "#dj-rehearse-dialog input[value=cut]")
    assert has_element?(view, "#dj-rehearse-dialog input[value=blend]")

    assert has_element?(view, "#dj-rehearse-dialog input[value=bass_swap][disabled]")
    assert has_element?(view, "#dj-rehearse-dialog [data-bass-plot][hidden] canvas[role=img]")
    assert has_element?(view, "#dj-rehearse-dialog label[for=dj-compare-with]", "Comparar com")
    assert has_element?(view, "#dj-rehearse-dialog select[data-pan] option", "Só esquerda")

    for kind <- ["cut", "blend", "bass_swap"] do
      assert has_element?(view, "#dj-compare-with option[value=#{kind}]")
      assert has_element?(view, "#dj-rehearse-dialog label [data-score-for=#{kind}][hidden]")
    end

    assert has_element?(
             view,
             "#dj-rehearse-dialog button[data-listen][disabled]",
             "Ouvir no fone"
           )

    assert has_element?(view, "#dj-rehearse-dialog [data-listen-both][disabled]", "Ouvir as duas")

    assert has_element?(
             view,
             "#dj-rehearse-dialog [data-replay-final][hidden][disabled][aria-describedby=dj-rehearse-status]",
             "Ouvir do início no fone"
           )

    assert has_element?(view, "#dj-rehearse-status[role=status]")

    assert has_element?(
             view,
             "#dj-rehearse-dialog [data-listen-both][aria-controls=dj-heard-differences]"
           )

    assert has_element?(view, "table#dj-heard-differences[hidden] caption", "Diferenças no fone")
    assert has_element?(view, "#dj-heard-differences th[scope=col]", "Leitura")

    refute has_element?(
             view,
             "#dj-heard-differences[aria-live], #dj-heard-differences [aria-live]"
           )

    assert has_element?(view, "#dj-rehearse-dialog [data-arm][disabled]", "Armar esta passagem")

    assert has_element?(
             view,
             "#dj-rehearse-dialog [data-arm] + button[data-select-compared][hidden][aria-controls=dj-rehearsal-arm]"
           )

    assert has_element?(
             view,
             "[data-reservation][hidden] [data-confirm][disabled]",
             "Confirmar para a pista"
           )

    assert has_element?(view, "[data-reservation] [data-disarm]", "Desarmar")
    assert has_element?(view, "[data-reservation] [role=timer][aria-live=off][hidden]")
    assert has_element?(view, "#dj-passage-arrival[role=status]")

    refute has_element?(
             view,
             "#dj-rehearse-dialog [data-dj-fire], #dj-rehearse-dialog [phx-click]"
           )
  end

  test "each play button owns the pointer target and names its deck", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    for deck <- ["a", "b"] do
      button =
        ~s|button#dj-play-#{deck}[type=button][aria-label="Reprodução do deck #{String.upcase(deck)}"][aria-pressed=false]:not([disabled])|

      icon = "span#dj-playicon-#{deck}.hero-play-solid.pointer-events-none[aria-hidden=true]"
      assert has_element?(view, "#{button} > #{icon}")
    end
  end

  test "unavailable transition and scratch readouts remain legible on tinted chips", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    assert has_element?(view, "#dj-tdir.text-ink-muted", "—")
    assert has_element?(view, "#dj-scratch-target.text-ink-muted", "—")
  end

  test "the waveform bank exposes the unarmed track FX control before audio starts", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    assert has_element?(
             view,
             "#dj-waves #dj-show-toggle[aria-pressed=false]",
             "FX de pulso"
           )

    assert has_element?(view, "#dj-show-timeline [role=status]")
  end

  test "booth controls name their deck and keep actions outside disclosure summaries", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    for deck <- ["a", "b"],
        {control, label} <- [{"cue", "Cue"}, {"sync", "Sync"}, {"vinil", "Modo vinil"}] do
      assert has_element?(
               view,
               ~s(#dj-#{control}-#{deck}[aria-label="#{label} do deck #{String.upcase(deck)}"])
             )
    end

    assert has_element?(view, "#dj-details-trans #dj-tlen")
    assert has_element?(view, "#dj-details-trans #dj-tlen-num")
    refute has_element?(view, "#dj-details-trans summary input")
    assert has_element?(view, "#dj-rehearse-dialog header #dj-rehearse-status[role=status]")

    for action <- ~w(data-listen data-listen-both data-arm) do
      assert has_element?(
               view,
               "#dj-rehearse-dialog button[#{action}][aria-describedby=dj-rehearse-status]"
             )
    end
  end

  test "stands each deck over its pads and the Passagem between them; the crates stay in the workspace",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    assert has_element?(
             view,
             "#dj-console #dj-instruments > .dj-passage-col > #dj-tools > #dj-details-trans[name=dj-tools][open][phx-mounted]"
           )

    assert has_element?(
             view,
             "#dj-tools > #dj-details-scratch[name=dj-tools][phx-mounted]:not([open])"
           )

    assert has_element?(
             view,
             "#dj-tools > #dj-details-midi[name=dj-tools][phx-mounted]:not([open])"
           )

    # The Próxima card heads the Passagem, not the mixer.
    assert has_element?(view, "#dj-instruments .dj-passage-col > #dj-next-empty + #dj-tools")
    refute has_element?(view, "#dj-mixer #dj-next-empty")

    for selector <- ~w(#dj-transitions #dj-rehearsal #dj-scratch #dj-midi) do
      assert has_element?(view, "#dj-instruments #dj-tools #{selector}")
    end

    for selector <- ~w(#dj-queue-panel #dj-lib-list) do
      assert has_element?(view, "#dj-workspaces #{selector}")
    end

    # Pads under their deck, client-owned; the channel knobs sit in the mixer.
    for d <- ~w(a b) do
      assert has_element?(
               view,
               "#dj-instruments > #dj-padbank-#{d} #dj-pads-client-#{d}[phx-update=ignore] #dj-throws-#{d}"
             )

      # One bank at a time behind ARIA tabs: FX first; eight cues; loops with ½ and the controls.
      assert has_element?(view, "#dj-padmode-#{d}-fx[role=tab][aria-selected=true][tabindex='0']")

      assert has_element?(
               view,
               "#dj-padmode-#{d}-loop[role=tab][aria-controls=dj-loops-#{d}][aria-selected=false]"
             )

      assert has_element?(view, "#dj-padpanel-#{d}-cues[role=tabpanel][hidden] #dj-pad-#{d}-8")
      refute has_element?(view, "#dj-pad-#{d}-9")

      assert has_element?(
               view,
               "fieldset#dj-loops-#{d}[role=tabpanel][disabled][hidden] #dj-loop-#{d}-0\\.5"
             )

      assert has_element?(
               view,
               "#dj-loopstrip-#{d}[disabled] #dj-quickloop-#{d}[aria-pressed=false]"
             )

      assert has_element?(view, "#dj-loophalf-#{d}")
      assert has_element?(view, "#dj-loopdouble-#{d}")

      for action <- ~w(half double reloop) do
        assert has_element?(view, "#dj-loops-#{d} #dj-loopctl-#{d}-#{action}")
      end

      assert has_element?(
               view,
               "#dj-pads-client-#{d} [role=tablist] ~ #dj-markcue-#{d}[disabled]"
             )

      for {kind, key} <- [
            {"eco", "E"},
            {"salao", "S"},
            {"radio", "R"},
            {"plateia", "P"},
            {"subida", "U"},
            {"pingpong", "G"}
          ] do
        assert has_element?(
                 view,
                 "#dj-padpanel-#{d}-fx #dj-throws-#{d} #dj-throw-#{d}-#{kind}[data-throw=#{kind}][aria-keyshortcuts='#{key} Shift+#{key}']"
               )
      end

      for knob <- ~w(filter echofx tom) do
        assert has_element?(view, "#dj-mixer .dj-mix-knobs[data-channel=#{d}] #dj-#{knob}-#{d}")
      end

      assert has_element?(view, "#dj-deck-#{d} .booth-deck-pitch #dj-vinil-#{d}")
    end

    assert has_element?(
             view,
             "#dj-workspace-expand[aria-expanded=false][aria-controls=dj-workspace-dock]"
           )

    assert has_element?(view, "#dj-workspace-dock #dj-workspace-collapse", "Voltar à cabine")
    assert has_element?(view, "#dj-workspace-dock #dj-workspaces")
    assert has_element?(view, "#dj-console #dj-audio-rack #dj-audio-a")
    assert has_element?(view, "#dj-console #dj-audio-rack #dj-audio-b")
  end

  test "motion belongs to the booth disclosures rather than instrument signals", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    for tool <- ~w(trans scratch midi) do
      assert has_element?(view, "#dj-details-#{tool} > .dj-tool-body.booth-panel")
    end

    assert has_element?(view, "#dj-rehearse-dialog.booth-sheet")
    assert has_element?(view, "#dj-trip.booth-sheet")
    assert has_element?(view, "#dj-workspace-expand.booth-feedback.booth-press")

    refute has_element?(
             view,
             "#dj-toast.transition-all, #dj-echo-light.transition-all, #dj-scratch-pad.transition-all"
           )
  end

  test "the two waveform lanes expose independent media status before a load", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    for deck <- ["a", "b"] do
      assert has_element?(view, "#dj-waves #dj-media-status-#{deck}[role=status]", "Vazio")
      wait = "dj-pitch-wait-#{deck}"
      assert has_element?(view, "#dj-deck-#{deck} ##{wait}:empty")
      assert has_element?(view, "#dj-pitch-#{deck}[aria-describedby='#{wait}']")
      assert has_element?(view, "#dj-sync-#{deck}[aria-describedby='#{wait}']")
      refute has_element?(view, "##{wait}[aria-live], ##{wait}[role=status], ##{wait}[title]")

      assert has_element?(
               view,
               ~s(#dj-wave-#{deck}[aria-label="Forma de onda do deck #{String.upcase(deck)}"])
             )
    end
  end

  test "the preparation report follows the selected set and its disclosure button", %{conn: conn} do
    {set, _tracks} = set_with_tracks([{"Um", 100.0}])
    view = open_console(conn, set)

    view |> element("button[phx-click=preflight]") |> render_click()
    assert has_element?(view, ~s(button[aria-expanded=true][aria-controls=dj-preflight]))
    assert has_element?(view, "#dj-preflight", "Arquivo ausente")

    # The missing file is dealt with from here: its seat opens for another recording.
    assert has_element?(view, "#dj-preflight li button[data-preflight-swap]", "Trocar")

    render_click(view, "swap_start", %{
      "set_id" => set.id,
      "track_id" => hd(Sets.tracks(set)).id
    })

    assert has_element?(view, "[data-swap][aria-pressed=true]", "Cancelar troca")

    view |> element("button[aria-controls=dj-preflight]") |> render_click()
    refute has_element?(view, "#dj-preflight")
    assert has_element?(view, "button[phx-click=preflight][aria-expanded=false]")

    view |> element("button[phx-click=preflight]") |> render_click()
    view |> form("#dj-set-picker", %{set_id: ""}) |> render_change()
    refute has_element?(view, "#dj-preflight")
    refute has_element?(view, "button[phx-click=play_set]")
    assert has_element?(view, "button[phx-click=stop_all]")
  end

  test "an open preparation report follows edits in the set editor, including an emptied queue",
       %{conn: conn} do
    {set, [first]} = set_with_tracks([{"Abertura", 100.0}])
    view = open_console(conn, set)
    view |> element("button[phx-click=preflight]") |> render_click()
    assert has_element?(view, "#dj-preflight li", "Abertura")

    next = insert(:track, status: :present, tag_title: "Saideira")
    {:ok, _} = Sets.append(set, next)
    assert has_element?(view, "#dj-preflight li", "Saideira")
    :ok = Sets.remove(set, first)
    refute has_element?(view, "#dj-preflight li", "Abertura")

    :ok = Sets.remove(set, next)
    assert has_element?(view, "#dj-preflight", "O set está vazio.")
    refute has_element?(view, "#dj-preflight li")

    view |> element("button[aria-controls=dj-preflight]") |> render_click()
    {:ok, _} = Sets.append(set, first)
    assert has_element?(view, "#dj-queue-list li", "Abertura")
    refute has_element?(view, "#dj-preflight")
  end

  test "deleting the checked set in another tab disarms the queue and leaves the current track on air",
       %{conn: conn} do
    {set, [a, _b]} = set_with_tracks([{"Baião", 112.0}, {"Xote", 116.0}])
    view = open_console(conn, set)
    render_click(view, "play_set")
    render_hook(view, "deck_started", %{"track_id" => a.id, "deck" => "a"})
    render_click(view, "preflight")
    assert has_element?(view, "#dj-preflight")

    {:ok, _} = Sets.delete(set)
    assert_push_event(view, "dj_set", %{id: nil})
    assert_push_event(view, "dj_hint_clear", %{})
    refute has_element?(view, "#dj-preflight")
    refute has_element?(view, "#dj-set-picker option[value='#{set.id}']")
    assert Playback.now_playing() == %{track_id: a.id, set_id: nil}
  end

  test "deselecting the set does not take the identical pointer back from another player",
       %{conn: conn} do
    {set, [track]} = set_with_tracks([{"Baião", 112.0}])
    view = open_console(conn, set)
    render_click(view, "play_set")

    pointer = %{track_id: track.id, set_id: set.id}
    Playback.set_now_playing(pointer)

    view |> form("#dj-set-picker", %{set_id: ""}) |> render_change()
    assert_push_event(view, "dj_set", %{id: nil})
    assert Playback.now_playing() == pointer
  end

  test "automatic recovery loads belong to the selected set, not a later queue",
       %{conn: conn} do
    {set, [first, next]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)
    set_id = set.id
    next_id = next.id
    render_click(view, "play_set")
    assert_push_event(view, "dj_load", %{deck: "a", autoplay: true, set_id: ^set_id})

    render_hook(view, "deck_error", %{"deck" => "a", "track_id" => first.id})

    assert_push_event(view, "dj_load", %{
      deck: "b",
      autoplay: true,
      set_id: ^set_id,
      track: %{id: ^next_id}
    })

    view |> form("#dj-set-picker", %{set_id: ""}) |> render_change()
    assert_push_event(view, "dj_set", %{id: nil})
  end

  test "checking a set reports missing audio and the report can be dismissed", %{conn: conn} do
    {set, [_a, _b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)

    html = render_click(view, "preflight", %{})
    # fixture tracks have no files on disk, so the check flags them
    assert html =~ "faixas com pendência"
    assert html =~ "Arquivo ausente"

    html = render_click(view, "close_preflight", %{})
    refute html =~ "faixas com pendência"
  end

  test "the transitions palette lists the classics and follows the AUTO switch", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/discotecagem")

    for {key, label} <- [
          {"cut", "Corte"},
          {"fade", "Fade"},
          {"crossfade", "Xfade"},
          {"echo", "Eco"},
          {"filter", "Filtro"},
          {"lowpass", "Afunda"},
          {"bass_swap", "Grave"},
          {"brake", "Freio"},
          {"scratch_cut", "Rasgo"},
          {"spinback", "Rebob"},
          {"chirp", "Chirp"},
          {"transform", "Transf"},
          {"scribble", "Risca"}
        ] do
      assert html =~ ~s(data-dj-fire="#{key}")
      assert html =~ label
    end

    # the live FX section: per-deck filter/echo/vinyl-tone + master punch + loops
    assert html =~ "Efeitos"
    assert html =~ "dj-filter-a"
    assert html =~ "dj-echofx-b"
    assert html =~ "dj-punch"
    assert html =~ "dj-tom-a"
    assert html =~ "dj-loop-b-4"

    # Serato-style waveform lanes at the top of the console
    assert html =~ "dj-wave-a"
    assert html =~ "dj-wave-b"

    # the shortcut-feedback toast pill (hook-owned, hidden by default)
    assert html =~ "dj-toast"

    # The console reports its choice. A duplicate report leaves the switch alone.
    assert has_element?(view, "[data-auto=true] .dj-fire-legend-note", "adianta o AUTO")
    assert has_element?(view, "button[data-dj-auto][aria-pressed=true]")
    render_hook(view, "set_auto", %{"on" => false})
    render_hook(view, "set_auto", %{"on" => false})
    assert has_element?(view, "#dj-details-trans .dj-tool-body[data-auto=false]")
    assert has_element?(view, "button[data-dj-auto][aria-pressed=false]")
  end

  test "playing a set loads deck A and shows the queue with the pointer", %{conn: conn} do
    {set, [_a, _b]} = set_with_tracks([{"Abertura", 100.0}, {"Segunda", 104.0}])
    view = open_console(conn, set)

    html = render_click(view, "play_set", %{})

    assert html =~ "Abertura"
    # the queue tab shows live progress while the set plays
    assert html =~ "Fila 1/2"
    # the next entry is announced in the mixer's next-up card
    assert html =~ "Próxima"
    assert html =~ "Segunda"

    # the client gets the first track (autoplay) and the revocable hint
    assert_push_event(view, "dj_load", %{deck: "a", autoplay: true, track: %{title: "Abertura"}})
    assert_push_event(view, "dj_hint", %{track: %{title: "Segunda"}})
  end

  test "opening the armed pair explains waiting beyond a detected outro", %{conn: conn} do
    {set, [_a, b]} = set_with_tracks([{"Primeira", 120.0}, {"Segunda", 120.0}])

    {:ok, _} =
      Tracks.update(b, %{cue_points: [%{"type" => "intro", "source" => "auto", "ms" => 250}]})

    {:ok, _} = Sets.connect_all(set)
    view = open_console(conn, set)
    render_click(view, "play_set", %{})

    assert has_element?(view, "#dj-next-card .dj-mix-next-detail [data-timing-reason]", "50 s")
    assert has_element?(view, "#dj-next-card .dj-mix-next-detail [data-timing-reason]", "fim")

    assert has_element?(
             view,
             "#dj-next-card .dj-mix-next-detail [data-alternative-type]",
             "XFADE"
           )

    assert has_element?(view, "#dj-next-kind", "CORTE")

    assert has_element?(
             view,
             "#dj-technique-options [data-suggested]",
             "Alternativa pelos sinais deste par · XFADE"
           )

    refute has_element?(view, ~s(#dj-technique-options [data-techniques~="cut"]))
  end

  test "the armed next card says when the two voices cross, and follows new lyrics",
       %{conn: conn} do
    {set, [a, b]} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}])
    {:ok, _} = Sets.connect(set, b, %{"type" => "crossfade", "breather" => false})

    Repo.insert!(%TrackLyrics{
      track_id: a.id,
      sha256: "x",
      file: %{},
      lines: [%{"ms" => 151_000, "end_ms" => 157_000, "label" => "Adeus, meu bem"}]
    })

    view = open_console(conn, set)
    render_click(view, "play_set", %{})

    assert has_element?(view, "#dj-next-voices-glance", "vozes ?")
    assert has_element?(view, "#dj-next-voices[data-voice-clash=unknown]")
    # The planned transition reads on the card face, beside the countdown.
    assert has_element?(view, "#dj-next-card > summary #dj-next-kind", "XFADE")

    Repo.insert!(%TrackLyrics{
      track_id: b.id,
      sha256: "x",
      file: %{},
      lines: [%{"ms" => 1_000, "end_ms" => 9_000, "label" => "Cheguei agora"}]
    })

    send(view.pid, {:lyrics_changed, b.id})

    assert has_element?(view, "#dj-next-card summary #dj-next-voices-glance", "0:06")
    assert has_element?(view, "#dj-next-voices li", "«Cheguei agora»")
  end

  test "the next card explains every automatic technique against the current pair", %{conn: conn} do
    {set, _tracks} = set_with_tracks([{"Saída", 120.0}, {"Entrada", 122.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})

    assert has_element?(view, "#dj-technique-options summary", "Outras transições")
    assert has_element?(view, "#dj-technique-options [data-suggested]", "CORTE")

    for kind <- ~w(brake lowpass echo filter fade crossfade bass_swap) do
      assert has_element?(view, "#dj-technique-options [data-techniques~=\"#{kind}\"]", "marcas")
    end

    assert has_element?(view, "#dj-technique-options [data-manual-techniques]", "disparo do DJ")
  end

  test "travel mode receives the same transition label as the booth and starts without playback",
       %{conn: conn} do
    {set, [_a, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    {:ok, _} = Sets.connect(set, b, %{"type" => "cut"})
    view = open_console(conn, set)
    assert has_element?(view, "#trip-now-live #trip-transport-label", "Sem reprodução")
    render_click(view, "play_set", %{})

    assert_push_event(view, "dj_hint", %{
      transition: %{"type" => "cut"},
      transition_label: "CORTE"
    })
  end

  test "homonymous recordings remain identifiable in both decks, the queue, library and next card",
       %{conn: conn} do
    {:ok, set} = Sets.create("Duas versões")

    [a, b] =
      for path <- ["MPB/Sina - estúdio.mp3", "_Inbox/Sina - ao vivo.mp3"] do
        track =
          insert(:track,
            status: :present,
            tag_title: "Sina",
            tag_artist: "Djavan",
            rel_path: path,
            filename: Path.basename(path),
            bpm_detected: 100.0,
            duration_ms: 180_000,
            cue_points: [%{"ms" => 150_000, "type" => "outro", "source" => "auto"}]
          )

        {:ok, _} = Sets.append(set, track)
        track
      end

    view = open_console(conn, set)
    render_click(view, "play_set", %{})

    assert_push_event(view, "dj_load", %{
      track: %{rel_path: path_a, identity_key: ["sina", "djavan"]}
    })

    assert_push_event(view, "dj_hint", %{
      track: %{rel_path: path_b, identity_key: ["sina", "djavan"]}
    })

    assert {path_a, path_b} == {a.rel_path, b.rel_path}
    render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => b.id})

    for {deck, track} <- [{"a", a}, {"b", b}] do
      assert has_element?(view, "#dj-deck-#{deck} [data-version-path]", track.rel_path)

      assert has_element?(
               view,
               "#dj-deck-#{deck} a[href='/track/#{track.id}?set_id=#{set.id}'][target='_blank']"
             )

      assert has_element?(view, "#dj-queue-track-#{track.id} [data-version-path]", track.rel_path)

      assert has_element?(
               view,
               "#dj-library-track-#{track.id} [data-version-path]",
               track.rel_path
             )

      assert has_element?(
               view,
               "#dj-queue-track-#{track.id} [data-loaded-deck='#{deck}']",
               "Deck #{String.upcase(deck)}"
             )

      assert has_element?(
               view,
               "#dj-queue-track-#{track.id} button[phx-value-deck=a][aria-label*='#{track.rel_path}']"
             )
    end

    for track <- [a, b], rail <- ["queue", "library"] do
      assert has_element?(
               view,
               "#dj-#{rail}-track-#{track.id} a[href='/track/#{track.id}?set_id=#{set.id}'][target='_blank']"
             )
    end

    assert has_element?(view, "#dj-next-card [data-version-path]", b.rel_path)
    assert has_element?(view, "#trip-now-live[role=status][aria-live=polite] #trip-version")
    assert has_element?(view, "#trip-next-live[role=status][aria-live=polite] #trip-next-artist")
    assert has_element?(view, "#trip-next-live #trip-next-version")
    refute has_element?(view, "#trip-now-live #trip-pos")
    refute has_element?(view, "#trip-next-live #trip-countdown")
    assert has_element?(view, "#dj-next-card", "Fila #2")
    assert has_element?(view, "#dj-queue-list a[target='_blank']", "Sina")
    assert has_element?(view, "a[href='/set/#{set.id}'][target='_blank']", "Editar set")
  end

  test "a booth track consultation retains the active set context without disconnecting the booth",
       %{conn: conn} do
    {set, [_member]} = set_with_tracks([{"Membro", 100.0}])

    avulsa =
      insert(:track,
        status: :present,
        tag_title: "Avulsa",
        bpm_detected: 100.0,
        duration_ms: 180_000
      )

    view = open_console(conn, set)
    render_hook(view, "deck_loaded", %{"deck" => "b", "track_id" => avulsa.id})
    path = ~p"/track/#{avulsa.id}?#{%{set_id: set.id}}"
    assert has_element?(view, "#dj-deck-b a[href='#{path}'][target='_blank']")
    assert has_element?(view, "#dj-library-track-#{avulsa.id} a[href='#{path}'][target='_blank']")

    {:ok, ficha, _html} = live(conn, path)
    assert has_element?(ficha, "a[href^='/set/#{set.id}?faixa=']", "Voltar ao set · #{set.name}")

    {:ok, picker, _html} =
      ficha
      |> element("#track-use-in-set", "Usar neste set")
      |> render_click()
      |> follow_redirect(conn)

    assert has_element?(picker, "#set-add-proposed-track[phx-value-set_id='#{set.id}']")
    assert has_element?(picker, "#set-proposed-track a[href='#{path}']", "Voltar à ficha")
    # The title already names this recording: the file stays in the hint.
    refute has_element?(view, "#dj-deck-b [data-version-path]")
    assert has_element?(view, "#dj-deck-b [title='#{avulsa.rel_path}']")

    render_change(view, "select_set", %{"set_id" => ""})
    assert has_element?(view, "#dj-deck-b a[href='/track/#{avulsa.id}'][target='_blank']")

    assert has_element?(
             view,
             "#dj-library-track-#{avulsa.id} a[href='/track/#{avulsa.id}'][target='_blank']"
           )
  end

  test "only the armed recording offers its reviewed chorus for a manual pickup", %{conn: conn} do
    {set, [a, b]} = set_with_tracks([{"Um", 110.0}, {"Dois", 112.0}])
    chorus = %{"type" => "cue", "role" => "chorus", "source" => "manual", "ms" => 76_000}
    auto = %{chorus | "source" => "auto", "ms" => 65_000}
    {:ok, _} = Tracks.update(b, %{cue_points: [auto, chorus]})
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})
    refute has_element?(view, "[data-chorus-cue]")
    render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => b.id})
    assert has_element?(view, "#dj-next-card [data-chorus-cue='76000']", "Preparar refrão")
    assert has_element?(view, "#dj-next-card [data-chorus-cue=reset]")
    refute has_element?(view, "[data-chorus-cue='65000']")
  end

  test "the current queue locator follows the track through reorder and disappears off-set", %{
    conn: conn
  } do
    {set, [first, current]} = set_with_tracks([{"Abertura", 100.0}, {"Despedida", 105.0}])
    outside = insert(:track, tag_title: "Outro baile")
    view = open_console(conn, set)
    refute has_element?(view, "#dj-queue-locate-current")
    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => current.id})
    control = "#dj-queue-locate-current[aria-controls='dj-queue-track-#{current.id}']"
    assert has_element?(view, control)
    assert has_element?(view, "#dj-queue-track-#{current.id}[aria-current='step']")
    refute has_element?(view, "#dj-queue-track-#{first.id}[aria-current]")
    :ok = Sets.move(set, current, :up)
    assert has_element?(view, control)

    assert has_element?(
             view,
             "#dj-queue-track-#{current.id}[data-position='1'][aria-current='step']"
           )

    render_hook(view, "deck_started", %{"deck" => "b", "track_id" => outside.id})
    refute has_element?(view, "#dj-queue-locate-current")
    refute has_element?(view, "#dj-queue-list [aria-current]")
  end

  test "queue status and position follow track identity after a live reorder and stop", %{
    conn: conn
  } do
    {set, [a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Três", 108.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})

    assert has_element?(
             view,
             "#dj-queue-track-#{a.id} [data-queue-state=current]",
             "Atual do set"
           )

    assert has_element?(view, "#dj-queue-track-#{b.id} [data-queue-state=next]", "Próxima")

    :ok = Sets.move(set, c, :up)

    assert has_element?(
             view,
             "#dj-queue-track-#{c.id}[data-position='2'] [data-queue-state=next]",
             "Próxima"
           )

    assert has_element?(view, "#dj-queue-track-#{b.id}[data-position='3']")
    refute has_element?(view, "#dj-queue-track-#{b.id} [data-queue-state=next]")
    assert has_element?(view, "#dj-queue-cue", "Três")

    assert has_element?(
             view,
             "#dj-queue-cue button[aria-controls='dj-queue-track-#{c.id}']",
             "Localizar"
           )

    assert has_element?(view, "#dj-next-card", "Três")
    assert has_element?(view, "#dj-next-card", "Fila #2")

    render_click(view, "stop_all", %{})
    refute has_element?(view, "#dj-queue-cue")
    refute has_element?(view, "#dj-queue-list [data-queue-state=current]")
    refute has_element?(view, "#dj-queue-list [data-queue-state=next]")
  end

  test "starting over is offered only while nothing plays", %{conn: conn} do
    {set, [one, two]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)
    start = "button[phx-click=play_set]:not(.invisible):not([disabled])"
    assert has_element?(view, start)

    # The second click of a double click leaves before the page hears of the first.
    render_click(view, "play_set")
    assert_push_event(view, "dj_load", %{deck: "a", autoplay: true})
    refute has_element?(view, start)
    render_click(view, "play_set")
    refute_push_event(view, "dj_load", %{autoplay: true}, 50)

    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => one.id})

    render_hook(view, "transition_started", %{
      "from_track_id" => one.id,
      "to_track_id" => two.id,
      "deck" => "b"
    })

    refute has_element?(view, start)
    render_click(view, "play_set")
    assert has_element?(view, "#dj-queue-track-#{two.id} [data-queue-state=current]")

    render_hook(view, "console_idle", %{})
    assert has_element?(view, start)
    render_hook(view, "deck_started", %{"deck" => "b", "track_id" => two.id})
    refute has_element?(view, start)

    # A record from outside the set is music all the same.
    loose = insert(:track, status: :present, duration_ms: 90_000)
    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => loose.id})
    refute has_element?(view, start)

    render_hook(view, "track_ended", %{"track_id" => loose.id})
    assert has_element?(view, start)
    render_click(view, "play_set")
    assert_push_event(view, "dj_load", %{deck: "a", autoplay: true})
  end

  test "a booth that reconnects with music on does not offer to start over", %{conn: conn} do
    {set, [one, _two]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)

    render_hook(view, "console_resync", %{
      "playing_track_id" => one.id,
      "deck" => "a",
      "decks" => %{"a" => one.id, "b" => nil},
      "auto" => true,
      "set_id" => set.id
    })

    assert has_element?(view, "button[phx-click=play_set].invisible[disabled]")
  end

  test "a missing room preserves the set pointer across restart clicks and reconnects", %{
    conn: conn
  } do
    {set, [one, two]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)
    render_click(view, "play_set")
    render_hook(view, "deck_started", %{"deck" => "b", "track_id" => two.id})
    render_hook(view, "room_output", %{"available" => false})
    assert has_element?(view, "button[phx-click=play_set].invisible[disabled]")
    render_click(view, "play_set")
    assert has_element?(view, "#dj-queue-track-#{two.id} [data-queue-state=current]")

    render_click(view, "stop_all")
    refute has_element?(view, "#dj-queue-list [data-queue-state=current]")
    view = open_console(conn, set)
    render_hook(view, "console_resync", %{"room_available" => false, "set_id" => set.id})
    assert has_element?(view, "button[phx-click=play_set][disabled]")
    render_hook(view, "room_output", %{"available" => true})
    refute has_element?(view, "button[phx-click=play_set][disabled]")
    refute has_element?(view, "#dj-queue-list [data-queue-state=current]")
    render_click(view, "play_set")
    assert has_element?(view, "#dj-queue-track-#{one.id} [data-queue-state=current]")
  end

  test "an empty selected queue does not claim the last track is playing", %{conn: conn} do
    {:ok, empty} = Sets.create("Vazio")
    view = open_console(conn, empty)
    assert has_element?(view, "button[phx-click=play_set][disabled]")
    assert has_element?(view, "#dj-queue-panel", "Este set não tem faixas.")

    refute has_element?(view, "#dj-next-empty", "Última faixa do set")
  end

  test "a record from outside the set is followed by the queue, from where it stood", %{
    conn: conn
  } do
    {set, [_a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Tres", 108.0}])
    [x, y] = for title <- ~w(Avulsa Outra), do: insert(:track, status: :present, tag_title: title)
    view = open_console(conn, set)
    render_click(view, "play_set", %{})

    for {track, deck} <- [{x, "b"}, {y, "a"}] do
      render_hook(view, "deck_started", %{"deck" => deck, "track_id" => track.id})
      {source, next} = {track.id, b.id}
      assert_push_event(view, "dj_hint", %{source_track_id: ^source, planned_track_id: ^next})
      refute has_element?(view, "#dj-next-empty")
    end

    # The last of the set played, and the DJ does not want it again.
    render_hook(view, "set_loop", %{"on" => false})
    render_hook(view, "deck_started", %{"deck" => "b", "track_id" => c.id})
    assert has_element?(view, "#dj-next-empty", "Última faixa do set")
    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => x.id})
    assert has_element?(view, "#dj-next-empty", "O set já acabou")

    # A process that lost everything does not start the set over.
    {:ok, back, _} = live(conn, ~p"/discotecagem?set=#{set.id}")

    render_hook(back, "console_resync", %{
      "deck" => "a",
      "decks" => %{"a" => x.id, "b" => c.id},
      "playing_track_id" => x.id,
      "set_id" => set.id,
      "auto" => true,
      "loop" => false,
      "played" => [b.id, c.id, x.id]
    })

    refute_push_event(back, "dj_hint", %{})
    assert has_element?(back, "#dj-next-empty", "O set já acabou")
  end

  test "transition_started advances the pointer and re-arms the following hint", %{conn: conn} do
    {set, [a, b, c]} =
      set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Tres", 108.0}])

    view = open_console(conn, set)
    render_click(view, "play_set", %{})

    html =
      render_hook(view, "transition_started", %{
        "from_track_id" => a.id,
        "to_track_id" => b.id,
        "type" => "echo",
        "deck" => "b"
      })

    # pointer moved to Dois; the new hint announces Tres
    assert html =~ "Dois"
    assert html =~ "Tres"
    assert Sets.entry_after(set.id, b.id).track.id == c.id
  end

  test "the set starts over after its last record unless the DJ switches the loop off", %{
    conn: conn
  } do
    {set, [a, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)
    assert has_element?(view, "#dj-set-loop[aria-pressed=true]")
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{track: %{title: "Dois"}})

    render_hook(view, "transition_started", %{
      "from_track_id" => a.id,
      "to_track_id" => b.id,
      "type" => "echo",
      "deck" => "b"
    })

    assert_push_event(view, "dj_hint", %{track: %{title: "Um"}, position: 1, transition: passage})
    assert passage["enabled"]

    render_hook(view, "set_loop", %{"on" => false})
    assert_push_event(view, "dj_hint_clear", %{})
    assert has_element?(view, "#dj-set-loop[aria-pressed=false]")

    # The browser's stored choice arrives on mount and on reconnect.
    render_hook(view, "set_loop", %{"on" => true})
    assert_push_event(view, "dj_hint", %{track: %{title: "Um"}})
    assert has_element?(view, "#dj-set-loop[aria-pressed=true]")
  end

  test "a reconnect keeps the loop the browser reports", %{conn: conn} do
    {set, [_a, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{set.id}")

    render_hook(view, "console_resync", %{
      "deck" => "b",
      "decks" => %{"a" => nil, "b" => b.id},
      "playing_track_id" => b.id,
      "set_id" => set.id,
      "auto" => true,
      "loop" => false
    })

    refute_push_event(view, "dj_hint", %{})
    assert has_element?(view, "#dj-set-loop[aria-pressed=false]")
  end

  test "a hand fire (T/viagem) teaches the pair its REAL point; palette and ended don't",
       %{conn: conn} do
    {set, [a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Tres", 108.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})

    # derived from = 150s (the outro); firing at 120s is a 30s human correction
    html =
      render_hook(view, "transition_started", %{
        "from_track_id" => a.id,
        "to_track_id" => b.id,
        "type" => "echo",
        "deck" => "b",
        "origin" => "hint",
        "set_id" => set.id,
        "at_ms" => 120_000
      })

    assert html =~ "Ponto aprendido"
    entry_b = Enum.find(Sets.entries(set), &(&1.track.id == b.id))
    assert entry_b.transition["learned_from_ms"] == 120_000

    # a palette fire has no pair intent; a dry "ended" cut is the track dying,
    # not a choice — neither may overwrite the pair's timing
    for origin <- ["palette", "ended"] do
      render_hook(view, "transition_started", %{
        "from_track_id" => b.id,
        "to_track_id" => c.id,
        "type" => "cut",
        "deck" => "a",
        "origin" => origin,
        "at_ms" => 120_000
      })
    end

    entry_c = Enum.find(Sets.entries(set), &(&1.track.id == c.id))
    refute Map.has_key?(entry_c.transition, "learned_from_ms")
  end

  test "a delayed fire report learns only the set that armed the pair", %{conn: conn} do
    {original, [a, b]} = set_with_tracks([{"Abertura", 100.0}, {"Chegada", 104.0}])
    {:ok, other} = Sets.create_filled(original.name, [a, b])

    view = open_console(conn, original)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{set_id: armed_set_id})
    assert armed_set_id == original.id

    render_change(view, "select_set", %{"set_id" => other.id})

    report = %{
      "from_track_id" => a.id,
      "to_track_id" => b.id,
      "deck" => "b",
      "origin" => "hint",
      "at_ms" => 120_000,
      "set_id" => armed_set_id
    }

    refute render_hook(view, "transition_started", report) =~ "Ponto aprendido"

    # A client already mounted before the set ID was added can still report the audible
    # handoff, but it cannot identify the set whose saved transition it would change.
    render_hook(view, "transition_started", Map.delete(report, "set_id"))
    refute Sets.entry_after(other.id, a.id).transition["learned_from_ms"]
    assert Sets.entry_after(original.id, a.id).transition["learned_from_ms"] == 120_000
  end

  test "an audible transition reacquires quiet mode for both a library record and a rescued deck",
       %{
         conn: conn
       } do
    {set, [first, _]} = set_with_tracks([{"Começo", 100.0}, {"Segue", 104.0}])
    guest = insert(:track, status: :present)
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    render_hook(view, "console_idle", %{})
    refute Playback.quiet_mode_active?()

    render_hook(view, "transition_started", %{
      "deck" => "b",
      "from_track_id" => first.id,
      "to_track_id" => guest.id,
      "type" => "cut"
    })

    assert Playback.quiet_mode_active?()
    assert Playback.now_playing() == %{track_id: guest.id, set_id: nil}

    render_hook(view, "console_idle", %{})
    render_hook(view, "transition_cancelled", %{"track_id" => first.id, "deck" => "a"})
    assert Playback.quiet_mode_active?()
    assert Playback.now_playing() == %{track_id: first.id, set_id: set.id}
  end

  test "a failed landing gives the floor back without offering the broken record again", %{
    conn: conn
  } do
    {set, [a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Tres", 108.0}])
    {a_id, b_id, c_id} = {a.id, b.id, c.id}
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_load", %{deck: "a", track: %{id: ^a_id}})
    assert_push_event(view, "dj_hint", %{track: %{id: ^b_id}})

    render_hook(view, "transition_started", %{
      "from_track_id" => a.id,
      "to_track_id" => b.id,
      "type" => "echo",
      "deck" => "b"
    })

    assert_push_event(view, "dj_hint", %{track: %{id: ^c_id}, source_track_id: ^b_id})

    render_hook(view, "transition_cancelled", %{
      "track_id" => a.id,
      "deck" => "a",
      "failed_track_id" => b.id
    })

    assert Playback.now_playing() == %{track_id: a.id, set_id: set.id}
    assert_push_event(view, "dj_hint", %{track: %{id: ^c_id}, source_track_id: ^a_id})
    refute_push_event(view, "dj_hint", %{track: %{id: ^b_id}})
    refute_push_event(view, "dj_load", _)
  end

  test "transition_cancelled rewinds the pointer and re-arms the original hint", %{conn: conn} do
    {set, [a, b, _c]} =
      set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Tres", 108.0}])

    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{track: %{title: "Dois"}})

    render_hook(view, "transition_started", %{
      "from_track_id" => a.id,
      "to_track_id" => b.id,
      "type" => "crossfade",
      "deck" => "b"
    })

    assert_push_event(view, "dj_hint", %{track: %{title: "Tres"}})

    html = render_hook(view, "transition_cancelled", %{"track_id" => a.id, "deck" => "a"})

    # the rescued track is the pointer again and Dois is the armed hint once more
    assert html =~ "Fila 1/3"
    assert_push_event(view, "dj_hint", %{track: %{title: "Dois"}})
  end

  test "a Próxima removed while AUTO was firing it still hands the set to the next seat",
       %{conn: conn} do
    {set, [a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Tres", 108.0}])
    {b_id, c_id} = {b.id, c.id}
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})
    render_hook(view, "queue_remove", %{"set_id" => set.id, "track_id" => b.id})

    render_hook(view, "transition_started", %{
      "from_track_id" => a.id,
      "to_track_id" => b.id,
      "type" => "cut",
      "deck" => "b",
      "set_id" => set.id
    })

    assert_push_event(view, "dj_hint", %{track: %{id: ^c_id}, source_track_id: ^b_id})
  end

  test "a broken Próxima never arms the record on air as its own next", %{conn: conn} do
    {set, [a, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    {a_id, b_id} = {a.id, b.id}
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{track: %{id: ^b_id}})

    render_hook(view, "deck_error", %{"deck" => "b", "track_id" => b.id})
    refute_push_event(view, "dj_hint", %{track: %{id: ^a_id}})
  end

  test "broken files are not tried again and again", %{conn: conn} do
    {set, [_a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Tres", 108.0}])
    {b_id, c_id} = {b.id, c.id}
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{track: %{id: ^b_id}})

    render_hook(view, "deck_error", %{"deck" => "b", "track_id" => b.id})
    assert_push_event(view, "dj_hint", %{track: %{id: ^c_id}})
    render_hook(view, "deck_error", %{"deck" => "b", "track_id" => c.id})
    assert_push_event(view, "dj_hint_clear", _)
    refute_push_event(view, "dj_hint", _)
  end

  test "AUTO leaving after recorded silence teaches the pair nothing", %{conn: conn} do
    {set, [a, b, _c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Tres", 108.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})

    fire = %{
      "from_track_id" => a.id,
      "to_track_id" => b.id,
      "type" => "cut",
      "deck" => "b",
      "origin" => "window",
      "set_id" => set.id,
      "at_ms" => 150_500
    }

    refute render_hook(view, "transition_started", fire) =~ "Ponto aprendido"

    again = open_console(conn, set)
    render_click(again, "play_set", %{})
    postponed = Map.put(fire, "postponed", true)
    assert render_hook(again, "transition_started", postponed) =~ "Ponto aprendido"
  end

  test "a record the DJ left on the other deck comes before the queue", %{conn: conn} do
    {set, [a, _b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    [x, y] = for title <- ~w(Avulsa Outra), do: insert(:track, status: :present, tag_title: title)
    view = open_console(conn, set)

    for {track, deck} <- [{x, "a"}, {y, "b"}],
        do: render_hook(view, "deck_loaded", %{"deck" => deck, "track_id" => track.id})

    {first, waiting, planned} = {x.id, y.id, a.id}
    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => x.id})
    assert_push_event(view, "dj_hint", %{track: %{id: ^waiting}, source_track_id: ^first})

    # The connection fell between LOAD and PLAY.
    {:ok, back, _} = live(conn, ~p"/discotecagem?set=#{set.id}")
    decks = %{"a" => x.id, "b" => y.id}
    render_hook(back, "console_resync", %{"decks" => decks, "set_id" => set.id, "auto" => true})
    render_hook(back, "deck_started", %{"deck" => "a", "track_id" => x.id})
    assert_push_event(back, "dj_hint", %{track: %{id: ^waiting}, source_track_id: ^first})

    # Its file does not open: the queue takes the deck, once.
    render_hook(view, "deck_error", %{"deck" => "b", "track_id" => y.id, "was_playing" => false})
    assert_push_event(view, "dj_hint", %{track: %{id: ^planned}, source_track_id: ^first})
    refute_push_event(view, "dj_hint", %{})
  end

  test "only what the DJ left on the other deck comes before the queue", %{conn: conn} do
    {set, [a, _b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    [x, y] = for title <- ~w(Avulsa Outra), do: insert(:track, status: :present, tag_title: title)
    view = open_console(conn, set)
    render_change(view, "select_set", %{"set_id" => ""})

    # Two records mixed by hand with no set open: the first one has played.
    for {track, deck} <- [{x, "a"}, {y, "b"}] do
      render_hook(view, "deck_loaded", %{"deck" => deck, "track_id" => track.id})
      render_hook(view, "deck_started", %{"deck" => deck, "track_id" => track.id})
    end

    {on_air, first, again} = {y.id, a.id, x.id}
    render_change(view, "select_set", %{"set_id" => set.id})
    assert_push_event(view, "dj_hint", %{track: %{id: ^first}, source_track_id: ^on_air})

    # Loaded again by hand, it is what the DJ wants next, though it played before.
    render_click(view, "stop_all", %{})

    for {track, deck} <- [{x, "a"}, {y, "b"}],
        do: render_hook(view, "deck_loaded", %{"deck" => deck, "track_id" => track.id})

    render_hook(view, "deck_started", %{"deck" => "b", "track_id" => y.id})
    assert_push_event(view, "dj_hint", %{track: %{id: ^again}, planned_track_id: ^first})
  end

  test "a record from outside the set that breaks on air is followed only with Auto", %{
    conn: conn
  } do
    {set, [_a, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    outside = insert(:track, status: :present, tag_title: "Avulsa")
    next = b.id

    for auto? <- [false, true] do
      view = open_console(conn, set)
      render_click(view, "play_set", %{})
      assert_push_event(view, "dj_load", %{autoplay: true})
      render_hook(view, "set_auto", %{"on" => auto?})
      render_hook(view, "deck_started", %{"deck" => "b", "track_id" => outside.id})
      broken = %{"deck" => "b", "track_id" => outside.id, "was_playing" => true}
      render_hook(view, "deck_error", broken)

      if auto?,
        do: assert_push_event(view, "dj_load", %{track: %{id: ^next}, autoplay: true}),
        else: refute_push_event(view, "dj_load", %{autoplay: true})

      # It broke while there was no server, and the browser reports it on return.
      {:ok, back, _} = live(conn, ~p"/discotecagem?set=#{set.id}")

      render_hook(back, "console_resync", %{
        "decks" => %{"a" => nil, "b" => outside.id},
        "set_id" => set.id,
        "auto" => auto?,
        "played" => [hd(Sets.entries(set)).track.id],
        "ended" => %{"deck" => "b", "track_id" => outside.id}
      })

      if auto?,
        do: assert_push_event(back, "dj_load", %{track: %{id: ^next}, autoplay: true}),
        else: refute_push_event(back, "dj_load", %{autoplay: true})
    end
  end

  test "a record removed earlier and loaded by hand takes no turn", %{conn: conn} do
    {set, [a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Tres", 108.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    render_hook(view, "queue_remove", %{"set_id" => set.id, "track_id" => b.id})

    for {from, to, deck} <- [{a, c, "b"}, {c, b, "a"}] do
      render_hook(view, "transition_started", %{
        "from_track_id" => from.id,
        "to_track_id" => to.id,
        "type" => "cut",
        "deck" => deck
      })
    end

    {source, first} = {b.id, a.id}
    assert_push_event(view, "dj_hint", %{source_track_id: ^source, planned_track_id: ^first})
  end

  test "turning the loop on keeps the exit the DJ has just moved", %{conn: conn} do
    {set, [a, _b, _c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Tres", 108.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{track: %{title: "Dois"}})

    outro = %{"type" => "outro", "ms" => 170_000, "source" => "manual"}
    {:ok, _} = Tracks.update(a, %{cue_points: [outro]})
    render_hook(view, "set_loop", %{"on" => true})

    assert_push_event(view, "dj_hint", %{transition: %{"from_ms" => 170_000}})
  end

  test "playing reconnect preserves an actual manual preload and never sends the superseded plan first",
       %{conn: conn} do
    {set, [a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Três", 106.0}])
    manual = insert(:track, status: :present, tag_title: "Escolha do DJ", duration_ms: 90_000)
    {:ok, _} = Sets.set_breather(set, b, true)

    payload = %{
      "decks" => %{"a" => a.id, "b" => manual.id},
      "deck" => "a",
      "playing_track_id" => a.id,
      "set_id" => set.id,
      "auto" => true,
      "has_hint" => true,
      "manual_hint" => %{
        "deck" => "b",
        "track_id" => manual.id,
        "planned_track_id" => b.id,
        "source_track_id" => a.id,
        "set_id" => set.id
      }
    }

    {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{set.id}")
    render_hook(view, "console_resync", payload)
    manual_id = manual.id

    assert_push_event(view, "dj_hint", %{
      track: %{id: ^manual_id},
      transition: %{"breather" => true, "to_ms" => nil}
    })

    refute_push_event(view, "dj_hint", %{})
    assert Playback.now_playing() == %{track_id: a.id, set_id: set.id}
    assert Playback.quiet_mode_active?()
    refute_push_event(view, "dj_load", %{autoplay: true})

    :ok = Sets.move(set, c, :up)
    {:ok, remounted, _} = live(conn, ~p"/discotecagem?set=#{set.id}")
    render_hook(remounted, "console_resync", payload)
    cid = c.id
    assert_push_event(remounted, "dj_hint", %{track: %{id: ^cid}})
    refute_push_event(remounted, "dj_hint", %{})
  end

  test "a reconnect keeps the DJ's record when the one it stood in for left the queue meanwhile",
       %{conn: conn} do
    {set, [a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Três", 106.0}])
    manual = insert(:track, status: :present, tag_title: "Escolha do DJ", duration_ms: 90_000)
    {manual_id, c_id} = {manual.id, c.id}
    :ok = Sets.remove(set, b)
    view = open_console(conn, set)

    render_hook(view, "console_resync", %{
      "decks" => %{"a" => a.id, "b" => manual.id},
      "deck" => "a",
      "playing_track_id" => a.id,
      "set_id" => set.id,
      "auto" => true,
      "has_hint" => true,
      "manual_hint" => %{
        "deck" => "b",
        "track_id" => manual.id,
        "planned_track_id" => b.id,
        "source_track_id" => a.id,
        "set_id" => set.id
      }
    })

    assert_push_event(view, "dj_hint", %{track: %{id: ^manual_id}, planned_track_id: ^c_id})
  end

  test "removing the only successor never arms the playing track as its own next track", %{
    conn: conn
  } do
    {set, [_a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Tres", 108.0}])
    view = open_console(conn, set)
    render_hook(view, "set_loop", %{"on" => false})
    render_hook(view, "deck_started", %{"deck" => "b", "track_id" => b.id})
    assert_push_event(view, "dj_hint", %{track: %{title: "Tres"}})
    :ok = Sets.remove(set, c)
    assert_push_event(view, "dj_hint_clear", %{})
  end

  test "removing the playing opener keeps the live successor through another set edit", %{
    conn: conn
  } do
    {set, [a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Tres", 108.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{track: %{title: "Dois"}})
    :ok = Sets.remove(set, a)
    assert render(view) =~ "Dois"
    refute_push_event(view, "dj_hint_clear", %{})
    :ok = Sets.remove(set, b)
    assert_push_event(view, "dj_hint", %{track: %{id: id}, transition: %{"from_ms" => 200_000}})
    assert id == c.id
  end

  test "manual library playback follows the queue across later edits", %{conn: conn} do
    {set, [_a, _b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Tres", 108.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{track: %{title: "Dois"}})
    lib = insert(:track, status: :present, tag_title: "Avulsa")
    render_hook(view, "deck_started", %{"deck" => "b", "track_id" => lib.id})
    source = lib.id
    assert_push_event(view, "dj_hint", %{track: %{title: "Dois"}, source_track_id: ^source})
    Sets.move(set, c, :up)
    assert_push_event(view, "dj_hint", %{track: %{title: "Tres"}, source_track_id: ^source})
  end

  test "a paused set follows the saved order and rejects acknowledgements for a superseded version",
       %{conn: conn} do
    {set, [a, b, c]} = set_with_tracks([{"Baião", 100.0}, {"Baião", 101.0}, {"Baião", 102.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    bid = b.id
    cid = c.id
    assert_push_event(view, "dj_hint", %{track: %{id: ^bid}})
    render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => b.id})
    render_hook(view, "console_idle", %{})
    :ok = Sets.move(set, c, :up)
    render(view)
    assert_push_event(view, "dj_hint", %{track: %{id: ^cid}, position: 2})
    render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => c.id})
    render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => b.id})
    assert has_element?(view, "section:has(#dj-play-b) a[href^='/track/#{c.id}']")
    refute Playback.quiet_mode_active?()

    {:ok, other} = Sets.create_filled("Bis", [a, b])
    render_change(view, "select_set", %{"set_id" => other.id})
    assert_patch(view, ~p"/discotecagem?set=#{other.id}")
    assert_push_event(view, "dj_hint", %{track: %{id: ^bid}})
    render_change(view, "select_set", %{"set_id" => ""})
    assert_patch(view, ~p"/discotecagem")
    assert_push_event(view, "dj_hint_clear", %{})
  end

  test "changing the selected set updates only the console's own now-playing association", %{
    conn: conn
  } do
    {set, [a, b]} = set_with_tracks([{"A", 100.0}, {"B", 101.0}])
    {:ok, other} = Sets.create_filled("Bis", [b, a])
    {:ok, empty} = Sets.create("Vazio")
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    render_change(view, "select_set", %{"set_id" => other.id})
    assert Playback.now_playing() == %{track_id: a.id, set_id: other.id}
    render_change(view, "select_set", %{"set_id" => empty.id})
    assert Playback.now_playing() == %{track_id: a.id, set_id: nil}

    Playback.set_now_playing(%{track_id: a.id, set_id: set.id})
    render_hook(view, "console_idle", %{})
    render_change(view, "select_set", %{"set_id" => other.id})
    assert Playback.now_playing() == %{track_id: a.id, set_id: set.id}
  end

  test "reconnect while paused restores the next version without announcing playback", %{
    conn: conn
  } do
    {set, [a, b, c]} = set_with_tracks([{"A", 100.0}, {"B", 101.0}, {"B", 101.0}])
    :ok = Sets.move(set, c, :up)
    {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{set.id}")

    render_hook(view, "console_resync", %{
      "decks" => %{"a" => a.id, "b" => b.id},
      "paused_deck" => "a",
      "set_id" => set.id,
      "auto" => true
    })

    cid = c.id
    assert_push_event(view, "dj_hint", %{track: %{id: ^cid}})
    refute Playback.quiet_mode_active?()
    refute_push_event(view, "dj_load", %{autoplay: true})
    render_hook(view, "deck_loaded", %{"deck" => "a", "track_id" => b.id})
    assert_push_event(view, "dj_hint_clear", %{})
    :ok = Sets.move(set, b, :top)
    render(view)
    refute_push_event(view, "dj_hint", %{})
  end

  test "editing the set live refreshes the queue rendering", %{conn: conn} do
    {set, [_a, _b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})

    extra =
      insert(:track,
        status: :present,
        tag_title: "Convidada",
        bpm_detected: 102.0,
        duration_ms: 180_000
      )

    {:ok, _} = Sets.append(set, extra)

    assert render(view) =~ "Convidada"
  end

  test "removing a phrase on either record revokes only that armed pair's vocal times", %{
    conn: conn
  } do
    cue = fn ms ->
      %{"ms" => ms, "type" => "vocal", "source" => "manual", "label" => "Lua cheia"}
    end

    a = insert(:track, duration_ms: 100_000, cue_points: [cue.(95_000)])
    b = insert(:track, duration_ms: 100_000, cue_points: [cue.(7_250)])
    c = insert(:track, duration_ms: 100_000)
    {:ok, set} = Sets.create_filled("Frase", [a, b, c])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{transition: %{"from_ms" => 95_000, "to_ms" => 7_250}})

    for {track, position} <- [{c, 1_000}, {b, 82_000}] do
      {:ok, _} = Tracks.add_marker(track, position, "Solo")
      Playback.broadcast_markers_changed(track.id)
      assert_push_event(view, "dj_markers", %{})
      refute_push_event(view, "dj_hint", %{})
    end

    {:ok, _} = Tracks.remove_marker(b, 7_250)
    Playback.broadcast_markers_changed(b.id)
    assert_push_event(view, "dj_hint", %{transition: %{"from_ms" => 100_000, "to_ms" => 0}})
    assert has_element?(view, "#dj-next-card", "O corte vocal salvo perdeu o encaixe")
    {:ok, _} = Tracks.update(b, %{cue_points: [cue.(8_200)]})
    Playback.broadcast_markers_changed(b.id)
    assert_push_event(view, "dj_hint", %{transition: %{"from_ms" => 95_000, "to_ms" => 8_200}})
    {:ok, _} = Tracks.remove_marker(a, 95_000)
    Playback.broadcast_markers_changed(a.id)
    assert_push_event(view, "dj_hint", %{transition: %{"from_ms" => 100_000, "to_ms" => 0}})
  end

  test "the next record is armed again after a passage into the same record doubled by hand", %{
    conn: conn
  } do
    {set, [a, b]} = set_with_tracks([{"Dobrada", 100.0}, {"Próxima", 104.0}])
    next_id = b.id
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{planned_track_id: ^next_id})

    # The DJ loads the record on air on the other deck too, over the armed one.
    render_hook(view, "deck_loaded", %{
      "deck" => "b",
      "track_id" => a.id,
      "replaced_hint_id" => b.id
    })

    refute_push_event(view, "dj_hint", %{})

    render_hook(view, "transition_started", %{
      "from_track_id" => a.id,
      "to_track_id" => a.id,
      "deck" => "b",
      "origin" => "window"
    })

    assert_push_event(view, "dj_hint", %{track: %{id: ^next_id}, planned_track_id: ^next_id})
  end

  test "the next record is armed again after PLAY on the record on air doubled by hand", %{
    conn: conn
  } do
    {set, [a, b]} = set_with_tracks([{"Dobrada", 100.0}, {"Próxima", 104.0}])
    next_id = b.id
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{planned_track_id: ^next_id})
    render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => b.id})

    render_hook(view, "deck_loaded", %{
      "deck" => "b",
      "track_id" => a.id,
      "replaced_hint_id" => b.id
    })

    # PLAY takes the armed deck: the browser holds nothing after it.
    render_hook(view, "deck_started", %{"deck" => "b", "track_id" => a.id})
    assert_push_event(view, "dj_hint", %{track: %{id: ^next_id}, planned_track_id: ^next_id})

    # PLAY after a pause leaves the other deck, and what is armed on it, alone.
    render_hook(view, "hint_armed", %{"deck" => "a", "track_id" => b.id})
    render_hook(view, "console_idle", %{})
    render_hook(view, "deck_started", %{"deck" => "b", "track_id" => a.id})
    refute_push_event(view, "dj_hint", %{})
  end

  test "editing the planned record cannot reclaim a deck loaded by hand", %{conn: conn} do
    {set, [a, b]} = set_with_tracks([{"Sai", 100.0}, {"Entra", 104.0}])
    manual = insert(:track, tag_title: "Escolhida", duration_ms: 100_000)
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{})

    render_hook(view, "deck_loaded", %{
      "deck" => "b",
      "track_id" => manual.id,
      "replaced_hint_id" => b.id
    })

    for track <- [a, b, manual] do
      {:ok, updated} = Tracks.add_marker(track, 4_000, "Solo")
      {:ok, _} = Tracks.set_marker_type(updated, 4_000, "intro")
      Playback.broadcast_markers_changed(track.id)
      assert_push_event(view, "dj_markers", %{})
      refute_push_event(view, "dj_hint", %{})
    end
  end

  test "the record the DJ loaded stays when the one it replaced leaves the queue", %{conn: conn} do
    {set, [_a, b, c]} = set_with_tracks([{"Sai", 100.0}, {"Ruim", 104.0}, {"Depois", 104.0}])
    manual = insert(:track, tag_title: "Escolhida", duration_ms: 100_000)
    {manual_id, c_id} = {manual.id, c.id}
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{})

    render_hook(view, "deck_loaded", %{
      "deck" => "b",
      "track_id" => manual.id,
      "replaced_hint_id" => b.id
    })

    Beatgrid.Repo.update!(Ecto.Changeset.change(b, status: :quarantined))
    Sets.broadcast_set_changed(set.id)
    assert_push_event(view, "dj_hint", %{track: %{id: ^manual_id}, planned_track_id: ^c_id})
  end

  test "saved marker edits reach a loaded deck without loading its audio again", %{conn: conn} do
    {set, [track]} = set_with_tracks([{"Um", 120.0}])
    view = open_console(conn, set)
    id = track.id
    render_hook(view, "deck_loaded", %{"deck" => "b", "track_id" => id})

    {:ok, updated} = Tracks.add_marker(track, 3500, "Entrada")
    Playback.broadcast_markers_changed(id)
    expected = updated.cue_points
    assert_push_event(view, "dj_markers", %{track_id: ^id, markers: ^expected})

    {:ok, updated} = Tracks.remove_marker(updated, 3500)
    Playback.broadcast_markers_changed(id)
    expected = updated.cue_points
    assert_push_event(view, "dj_markers", %{track_id: ^id, markers: ^expected})
    refute_push_event(view, "dj_load", %{})
  end

  test "console_resync adopts the client's playing state", %{conn: conn} do
    {set, [a, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)

    html =
      render_hook(view, "console_resync", %{
        "deck" => "a",
        "playing_track_id" => a.id,
        "auto" => false,
        "set_id" => set.id
      })

    # pointer on Um, hint re-armed for Dois — and the CLIENT's auto state wins
    # (a remount must not force AUTO back on)
    assert html =~ "Um"
    assert html =~ "Dois"
    assert html =~ "Próxima"
    assert has_element?(view, "#dj-details-trans .dj-tool-body[data-auto=false]")
    assert Sets.entry_after(set.id, a.id).track.id == b.id
  end

  test "console_resync restores the labels of two manually loaded, paused decks", %{conn: conn} do
    {set, [a, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)

    render_hook(view, "console_resync", %{"decks" => %{"a" => a.id, "b" => b.id}, "auto" => false})

    for track <- [a, b] do
      assert_push_event(view, "dj_markers", %{track_id: id, markers: markers})
      assert {id, markers} == {track.id, track.cue_points}
    end

    for {deck, track} <- [{"a", a}, {"b", b}] do
      assert has_element?(
               view,
               "section:has(button[phx-click=eject_deck][phx-value-deck=#{deck}]) a[href='/track/#{track.id}?set_id=#{set.id}']"
             )
    end
  end

  test "a reconnect follows the selected set while preserving the record on air", %{conn: conn} do
    {old, [playing, old_next]} = set_with_tracks([{"Abertura", 100.0}, {"Bis", 102.0}])
    new_next = insert(:track, status: :present, tag_title: "Bis", duration_ms: 200_000)
    {:ok, selected} = Sets.create_filled("Segundo baile", [playing, new_next])
    view = open_console(conn, old)
    render_click(view, "play_set")
    playing_id = playing.id
    assert_push_event(view, "dj_load", %{track: %{id: ^playing_id}, autoplay: true})
    render_change(view, "select_set", %{"set_id" => selected.id})
    assert_patch(view, ~p"/discotecagem?set=#{selected.id}")

    selected_id = selected.id
    new_next_id = new_next.id
    assert_push_event(view, "dj_set", %{id: ^selected_id})
    assert_push_event(view, "dj_hint", %{track: %{id: ^new_next_id}, set_id: ^selected_id})

    render_hook(view, "console_resync", %{
      "set_id" => old.id,
      "deck" => "a",
      "playing_track_id" => playing.id,
      "decks" => %{"a" => playing.id, "b" => old_next.id},
      "has_hint" => true,
      "auto" => true
    })

    assert_push_event(view, "dj_set", %{id: ^selected_id})
    assert has_element?(view, "#dj-set-picker option[selected][value='#{selected.id}']")
    assert has_element?(view, "#dj-queue-track-#{new_next.id}")
    refute has_element?(view, "#dj-queue-track-#{old_next.id}")
    assert Playback.now_playing() == %{track_id: playing.id, set_id: selected.id}
    assert_push_event(view, "dj_hint", %{track: %{id: ^new_next_id}, set_id: ^selected_id})
    refute_push_event(view, "dj_load", %{autoplay: true})
  end

  test "a stale reconnect cannot reopen a set the DJ cleared", %{conn: conn} do
    {set, [playing, _]} = set_with_tracks([{"Abertura", 100.0}, {"Bis", 102.0}])
    view = open_console(conn, set)
    render_change(view, "select_set", %{"set_id" => ""})
    assert_patch(view, ~p"/discotecagem")

    render_hook(view, "console_resync", %{
      "set_id" => set.id,
      "deck" => "a",
      "playing_track_id" => playing.id,
      "has_hint" => true
    })

    refute has_element?(view, "#dj-queue-track-#{playing.id}")
    assert Playback.now_playing() == %{track_id: playing.id, set_id: nil}
    refute_push_event(view, "dj_hint", %{})
  end

  test "console_resync recovers the set itself after a remount wiped it", %{conn: conn} do
    {set, [a, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    # fresh mount: NO set selected — the client still knows it
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    html =
      render_hook(view, "console_resync", %{
        "deck" => "a",
        "playing_track_id" => a.id,
        "auto" => true,
        "set_id" => set.id
      })

    assert_patch(view, ~p"/discotecagem?set=#{set.id}")

    # the set came back from the client and the hint chain resumed
    assert html =~ "Festa"
    assert html =~ "Dois"
    assert_push_event(view, "dj_hint", %{track: %{id: _}})
    _ = b
  end

  test "switching sets mid-play arms the first of a set without the record on air", %{conn: conn} do
    {set, _tracks} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{track: %{title: "Dois"}})

    # a second set that does NOT contain the playing track
    {:ok, other} = Sets.create("Outro")
    extra = insert(:track, status: :present, tag_title: "Fora", duration_ms: 100_000)
    {:ok, _} = Sets.append(other, extra)

    render_change(view, "select_set", %{"set_id" => other.id})
    {next, set_id} = {extra.id, other.id}
    assert_push_event(view, "dj_hint", %{planned_track_id: ^next, set_id: ^set_id})
  end

  test "a transition into a non-set track never stamps the set on now-playing", %{conn: conn} do
    {set, [a, _b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    avulsa = insert(:track, status: :present, tag_title: "Avulsa", duration_ms: 90_000)
    view = open_console(conn, set)
    render_click(view, "play_set", %{})

    render_hook(view, "transition_started", %{
      "from_track_id" => a.id,
      "to_track_id" => avulsa.id,
      "type" => "cut",
      "deck" => "b"
    })

    assert Playback.now_playing() == %{track_id: avulsa.id, set_id: nil}
  end

  test "deck_error on the last playing track releases the idle state", %{conn: conn} do
    {set, [a, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)
    render_hook(view, "set_loop", %{"on" => false})
    render_click(view, "play_set", %{})

    # advance to the last track, then it errors: no next → clean idle
    render_hook(view, "transition_started", %{
      "from_track_id" => a.id,
      "to_track_id" => b.id,
      "type" => "cut",
      "deck" => "b"
    })

    html = render_hook(view, "deck_error", %{"deck" => "b", "track_id" => b.id})
    assert html =~ "Sem próxima armada"
  end

  test "skipping a broken preload uses the outro of the track that is actually playing", %{
    conn: conn
  } do
    {set, [a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Tres", 108.0}])

    {:ok, marked} = Tracks.add_marker(a, 150_500, "Saída")
    {:ok, _} = Tracks.set_marker_type(marked, 150_500, "outro")

    b
    |> Ecto.Changeset.change(
      cue_points: [%{"ms" => 185_000, "type" => "outro", "source" => "auto"}]
    )
    |> Beatgrid.Repo.update!()

    view = open_console(conn, set)
    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})
    assert_push_event(view, "dj_hint", %{track: %{title: "Dois"}})
    render_hook(view, "deck_error", %{"deck" => "b", "track_id" => b.id})
    assert_push_event(view, "dj_hint", %{track: %{id: id}, transition: %{"from_ms" => 150_500}})
    assert id == c.id
  end

  test "a broken manual replacement recovers the armed record with its current musical entry", %{
    conn: conn
  } do
    {set, [playing, broken, receiver]} =
      set_with_tracks([{"Origem", 100.0}, {"Pular", 102.0}, {"Entrada", 104.0}])

    manual = insert(:track, tag_title: "Avulsa", duration_ms: 100_000)
    receiver_id = receiver.id
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{})

    render_hook(view, "deck_error", %{"deck" => "b", "track_id" => broken.id})
    assert_push_event(view, "dj_hint", %{track: %{id: ^receiver_id}})

    render_hook(view, "deck_loaded", %{
      "deck" => "b",
      "track_id" => manual.id,
      "replaced_hint_id" => receiver_id
    })

    {:ok, updated} = Tracks.add_marker(receiver, 6_700, "Entrada")
    {:ok, _} = Tracks.set_marker_type(updated, 6_700, "intro")
    Playback.broadcast_markers_changed(receiver_id)
    assert_push_event(view, "dj_markers", %{})
    refute_push_event(view, "dj_hint", %{})

    render_hook(view, "deck_error", %{"deck" => "b", "track_id" => manual.id})

    assert_push_event(view, "dj_hint", %{
      track: %{id: ^receiver_id},
      transition: %{"from_ms" => 200_000, "to_ms" => 6_700}
    })

    # A late error for the replacement cannot skip the recovered record.
    render_hook(view, "deck_error", %{"deck" => "b", "track_id" => manual.id})
    refute_push_event(view, "dj_hint_clear", %{})
    refute_push_event(view, "dj_hint", %{})
    assert Playback.now_playing() == %{track_id: playing.id, set_id: set.id}
  end

  test "loading the planned record again restores its prepared entrance", %{conn: conn} do
    {set, [_, receiver]} = set_with_tracks([{"Origem", 100.0}, {"Entrada", 104.0}])
    {:ok, updated} = Tracks.add_marker(receiver, 4_500, "Entrada")
    {:ok, _} = Tracks.set_marker_type(updated, 4_500, "intro")
    manual = insert(:track)
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{transition: %{"to_ms" => 4_500}})

    for {previous, next} <- [{receiver, manual}, {manual, receiver}] do
      render_hook(view, "deck_loaded", %{
        "deck" => "b",
        "track_id" => next.id,
        "replaced_hint_id" => previous.id
      })
    end

    id = receiver.id
    assert_push_event(view, "dj_hint", %{track: %{id: ^id}, transition: %{"to_ms" => 4_500}})
  end

  test "a deck error on the idle deck skips the failed entry in the hint", %{conn: conn} do
    {set, [a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Tres", 108.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})

    # deck B (idle, preloading Dois) reports a media error → hint jumps to Tres
    html =
      render_hook(view, "deck_error", %{"deck" => "b", "track_id" => b.id})

    assert html =~ "Tres"
    assert Sets.entry_after(set.id, a.id).track.id == b.id
    _ = c
  end

  test "LOAD asks the console before replacing a record on the logical set deck", %{conn: conn} do
    {set, [first, second, third]} =
      set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Três", 110.0}])

    {:ok, _} = Sets.set_breather(set, second, true)
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_load", %{deck: "a", autoplay: true})
    assert_push_event(view, "dj_hint", %{transition: %{"breather" => true}})

    id = third.id

    view
    |> element(
      "#dj-queue-list button[phx-click=load_deck][phx-value-deck=a][phx-value-track_id='#{id}']"
    )
    |> render_click()

    assert_push_event(view, "dj_load", %{deck: "a", track: %{id: ^id}, autoplay: false})

    assert has_element?(
             view,
             "section:has(button[phx-click=eject_deck][phx-value-deck=a]) a[href='/track/#{first.id}?set_id=#{set.id}']"
           )

    render_hook(view, "deck_loaded", %{"deck" => "a", "track_id" => id})

    assert has_element?(
             view,
             "section:has(button[phx-click=eject_deck][phx-value-deck=a]) a[href='/track/#{id}?set_id=#{set.id}']"
           )

    render_hook(view, "deck_error", %{"deck" => "a", "track_id" => id})
    refute_push_event(view, "dj_load", %{autoplay: true})
    refute_push_event(view, "dj_hint_clear", %{})
    assert Playback.now_playing() == %{track_id: first.id, set_id: set.id}
  end

  test "resync during a breather keeps the prepared deck and the original set pointer", %{
    conn: conn
  } do
    {set, [first, second, third]} =
      set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Três", 110.0}])

    {:ok, view, _} = live(conn, ~p"/discotecagem")

    render_hook(view, "console_resync", %{
      "deck" => "a",
      "playing_track_id" => first.id,
      "set_id" => set.id,
      "auto" => true,
      "decks" => %{"a" => third.id, "b" => second.id}
    })

    assert has_element?(
             view,
             "section:has(button[phx-click=eject_deck][phx-value-deck=a]) a[href='/track/#{third.id}?set_id=#{set.id}']"
           )

    assert Playback.now_playing() == %{track_id: first.id, set_id: set.id}
    :ok = Sets.remove(set, second)
    id = third.id
    assert_push_event(view, "dj_hint", %{track: %{id: ^id}})
  end

  test "a requested LOAD changes the deck header only when the console accepts it", %{conn: conn} do
    {set, [_, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)
    render_click(view, "load_deck", %{"deck" => "b", "track_id" => b.id})
    assert_push_event(view, "dj_load", %{deck: "b", autoplay: false})
    eject = "button[phx-click=eject_deck][phx-value-deck=b]"
    refute has_element?(view, eject)
    render_hook(view, "deck_loaded", %{"deck" => "b", "track_id" => b.id})
    assert has_element?(view, eject)
    render_click(view, "eject_deck", %{"deck" => "b"})
    assert has_element?(view, eject)
    render_hook(view, "deck_ejected", %{"deck" => "b"})
    refute has_element?(view, eject)
  end

  test "resuming a paused deck preserves a manual preload for the same planned successor", %{
    conn: conn
  } do
    {set, [a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Três", 106.0}])
    manual = insert(:track, status: :present, tag_title: "Escolha do DJ", duration_ms: 90_000)
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    bid = b.id
    manual_id = manual.id
    assert_push_event(view, "dj_hint", %{track: %{id: ^bid}})
    render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => b.id})
    render_hook(view, "console_idle", %{})

    render_hook(view, "deck_loaded", %{
      "deck" => "b",
      "track_id" => manual.id,
      "replaced_hint_id" => b.id
    })

    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})
    refute_push_event(view, "dj_hint", %{})
    assert has_element?(view, "#dj-next-card > summary", "Escolha do DJ")
    render_hook(view, "console_idle", %{})

    # Updating transition intent for the same boundary must not undo the DJ's load.
    {:ok, _} = Sets.set_breather(set, b, true)

    assert_push_event(view, "dj_hint", %{
      track: %{id: ^manual_id},
      transition: %{"breather" => true, "to_ms" => nil}
    })

    render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => manual.id})
    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})
    refute_push_event(view, "dj_hint", %{})
    assert has_element?(view, "#dj-next-card > summary", "Escolha do DJ")

    # A changed successor wins over the manual override, even if the source is paused.
    render_hook(view, "console_idle", %{})
    :ok = Sets.move(set, c, :up)
    cid = c.id
    assert_push_event(view, "dj_hint", %{track: %{id: ^cid}})
    render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => c.id})
    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})
    refute_push_event(view, "dj_hint", %{})
    assert has_element?(view, "#dj-next-card > summary", "Três")
  end

  test "paused reconnect preserves an acknowledged manual override only for the unchanged boundary",
       %{conn: conn} do
    {set, [a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Três", 106.0}])
    manual = insert(:track, status: :present, tag_title: "Escolha do DJ", duration_ms: 90_000)
    {:ok, _} = Sets.set_breather(set, b, true)

    payload = %{
      "decks" => %{"a" => a.id, "b" => manual.id},
      "paused_deck" => "a",
      "set_id" => set.id,
      "auto" => true,
      "has_hint" => true,
      "manual_hint" => %{
        "deck" => "b",
        "track_id" => manual.id,
        "planned_track_id" => b.id,
        "source_track_id" => a.id,
        "set_id" => set.id
      }
    }

    {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{set.id}")
    render_hook(view, "console_resync", payload)
    manual_id = manual.id

    assert_push_event(view, "dj_hint", %{
      track: %{id: ^manual_id},
      transition: %{"breather" => true, "to_ms" => nil}
    })

    refute Playback.quiet_mode_active?()
    refute_push_event(view, "dj_load", %{autoplay: true})

    # If the order changed while disconnected, that same remembered override loses.
    :ok = Sets.move(set, c, :up)
    {:ok, remounted, _} = live(conn, ~p"/discotecagem?set=#{set.id}")
    render_hook(remounted, "console_resync", payload)
    cid = c.id
    assert_push_event(remounted, "dj_hint", %{track: %{id: ^cid}})
    refute_push_event(remounted, "dj_load", %{autoplay: true})
  end

  test "removing the only successor while the source is paused clears a manual override", %{
    conn: conn
  } do
    {set, [a, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    manual = insert(:track, status: :present, tag_title: "Escolha do DJ")
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_hint", %{})
    render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => b.id})
    render_hook(view, "console_idle", %{})

    render_hook(view, "deck_loaded", %{
      "deck" => "b",
      "track_id" => manual.id,
      "replaced_hint_id" => b.id
    })

    :ok = Sets.remove(set, b)
    assert_push_event(view, "dj_hint_clear", %{})
    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})
    refute_push_event(view, "dj_hint", %{})
    assert render(view) =~ "Última faixa do set"
  end

  test "a media error on the paused source never starts the next deck", %{conn: conn} do
    {set, [a, _b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_load", %{autoplay: true})
    assert_push_event(view, "dj_hint", %{})
    render_hook(view, "console_idle", %{})
    render_hook(view, "deck_error", %{"deck" => "a", "track_id" => a.id, "was_playing" => false})
    refute_push_event(view, "dj_load", %{autoplay: true})
    assert_push_event(view, "dj_hint_clear", %{})
    refute Playback.quiet_mode_active?()
  end

  test "a live media error still advances if the idle notification arrived first", %{conn: conn} do
    {set, [a, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    assert_push_event(view, "dj_load", %{autoplay: true})
    render_hook(view, "console_idle", %{})
    render_hook(view, "deck_error", %{"deck" => "a", "track_id" => a.id, "was_playing" => true})
    bid = b.id
    assert_push_event(view, "dj_load", %{autoplay: true, deck: "b", track: %{id: ^bid}})
  end

  test "the next card follows a manual replacement on the armed deck", %{conn: conn} do
    {set, [_a, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])

    track =
      insert(:track,
        status: :present,
        tag_title: "Avulsa",
        duration_ms: 90_000,
        bpm_detected: 125.0,
        cue_points: [%{"ms" => 100, "type" => "intro", "source" => "auto"}]
      )

    view = open_console(conn, set)
    render_click(view, "play_set", %{})
    render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => b.id})

    render_hook(view, "deck_loaded", %{
      "deck" => "b",
      "track_id" => track.id,
      "replaced_hint_id" => b.id
    })

    assert has_element?(view, "#dj-queue-cue", "Avulsa")
    assert has_element?(view, "#dj-queue-cue", "Fora da fila")
    assert has_element?(view, "#dj-queue-cue", "Deck B")
    refute has_element?(view, "#dj-queue-cue button")
    assert has_element?(view, "#dj-next-card > summary", "Avulsa")
    assert has_element?(view, "#dj-next-card [data-version-path]", track.rel_path)
    assert has_element?(view, "#dj-next-card", "O DJ substituiu")
    assert has_element?(view, "#dj-technique-options [data-suggested]", "FREIO")
  end

  test "the biblioteca tab searches the whole library and loads onto a deck", %{conn: conn} do
    insert(:track,
      status: :present,
      tag_title: "Asa Branca",
      tag_artist: "Luiz Gonzaga",
      norm_title: "asa branca",
      norm_artist: "luiz gonzaga"
    )

    insert(:track,
      status: :present,
      tag_title: "Qui Nem Jiló",
      tag_artist: "Luiz Gonzaga",
      norm_title: "qui nem jilo",
      norm_artist: "luiz gonzaga"
    )

    {:ok, view, html} = live(conn, ~p"/discotecagem")

    # tabs render; fila is the default
    assert html =~ "Fila do set"
    assert html =~ "Biblioteca"

    assert has_element?(view, "#dj-console[data-rail-tab=biblioteca]")
    assert html =~ "Asa Branca"
    assert html =~ "Qui Nem Jiló"

    # searching narrows the list
    html = render_change(view, "search_library", %{"q" => "asa"})
    assert html =~ "Asa Branca"
    refute html =~ "Qui Nem Jiló"

    # loading a library track works without any set selected
    track = Beatgrid.Repo.get_by!(Beatgrid.Library.Track, tag_title: "Asa Branca")
    render_click(view, "load_deck", %{"deck" => "b", "track_id" => track.id})
    assert_push_event(view, "dj_load", %{deck: "b", track: %{title: "Asa Branca"}})
  end

  test "automatic browsing follows the available queue until the DJ chooses a MIDI target", %{
    conn: conn
  } do
    {populated, _} = set_with_tracks([{"Abertura", 98.0}])
    {empty, _} = set_with_tracks([])
    {:ok, view, _} = live(conn, ~p"/discotecagem")
    assert has_element?(view, "#dj-console[data-rail-tab=biblioteca]")

    render_change(view, "select_set", %{"set_id" => populated.id})
    assert has_element?(view, "#dj-console[data-rail-tab=fila]")
    render_change(view, "select_set", %{"set_id" => empty.id})
    assert has_element?(view, "#dj-console[data-rail-tab=biblioteca]")
    assert has_element?(view, "#dj-queue-panel", "Set vazio")

    render_click(view, "rail_tab", %{"tab" => "fila"})
    assert has_element?(view, "#dj-console[data-rail-tab=fila]")
    render_click(view, "rail_tab", %{"tab" => "biblioteca"})
    render_change(view, "select_set", %{"set_id" => populated.id})
    assert has_element?(view, "#dj-console[data-rail-tab=biblioteca]")
  end

  test "both rendered lists retain LiveView browse and paused LOAD commands", %{conn: conn} do
    {set, [first, second]} = set_with_tracks([{"Abertura", 100.0}, {"Segunda", 104.0}])
    view = open_console(conn, set)

    queue = "button[phx-value-tab=fila]"
    library = "button[phx-value-tab=biblioteca]"
    assert has_element?(view, "#{queue}[aria-pressed=true]")
    assert has_element?(view, "#{library}[aria-pressed=false]")

    view |> element(library) |> render_click()
    assert has_element?(view, "#dj-console[data-rail-tab=biblioteca]")
    assert has_element?(view, "#{library}[aria-pressed=true]", "Alvo MIDI")
    assert has_element?(view, "#{queue}[aria-pressed=false]")

    for {rail, deck, track} <- [{"queue", "a", first}, {"library", "b", second}] do
      id = track.id
      row = "#dj-#{rail}-track-#{id}"
      assert has_element?(view, "#{row}[data-dj-entry][data-track-id='#{id}']")

      view
      |> element("#{row} button[phx-click=load_deck][phx-value-deck=#{deck}]")
      |> render_click()

      assert_push_event(view, "dj_load", %{deck: ^deck, track: %{id: ^id}, autoplay: false})
      refute has_element?(view, "#{row} [data-loaded-deck=#{deck}]")

      render_hook(view, "deck_loaded", %{"deck" => deck, "track_id" => id})

      for list <- ["queue", "library"] do
        assert has_element?(view, "#dj-#{list}-track-#{id} [data-loaded-deck=#{deck}]")
      end
    end

    view |> element(queue) |> render_click()
    assert has_element?(view, "#dj-console[data-rail-tab=fila]")
    assert has_element?(view, "#{queue}[aria-pressed=true]", "Alvo MIDI")
    assert has_element?(view, "#{library}[aria-pressed=false]")
    assert has_element?(view, "#dj-queue-track-#{first.id} [data-loaded-deck=a]")
    assert has_element?(view, "#dj-library-track-#{second.id} [data-loaded-deck=b]")
  end

  test "library search distinguishes no matches and clears back to the available tracks", %{
    conn: conn
  } do
    track = insert(:track, status: :present, tag_title: "Asa Branca", norm_title: "asa branca")
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    assert has_element?(view, "#dj-library-track-#{track.id}")

    render_change(form(view, "#dj-lib-search", %{"q" => "sem-correspondencia"}))

    assert has_element?(
             view,
             "#dj-lib-search-status[role=status]",
             "Nenhuma faixa corresponde à busca."
           )

    refute has_element?(view, "#dj-library-track-#{track.id}")
    assert has_element?(view, "#dj-lib-query[aria-label='Buscar na biblioteca']")
    assert has_element?(view, "#dj-lib-clear[aria-label='Limpar busca da biblioteca']", "Limpar")

    render_click(element(view, "#dj-lib-clear"))

    assert has_element?(view, ~s(#dj-lib-query[value=""]))
    assert has_element?(view, "#dj-library-track-#{track.id}")
    refute has_element?(view, "#dj-lib-clear")
    refute_push_event(view, "dj_load", %{})
  end

  test "an unfiltered empty library explains its state without a clear action", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/discotecagem")

    assert has_element?(
             view,
             "#dj-lib-search-status[role=status]",
             "Nenhuma faixa disponível na biblioteca."
           )

    refute has_element?(view, "#dj-lib-clear")
  end

  test "an ending can request only a hint still in flight for this record", %{conn: conn} do
    {set, [a, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)
    render_click(view, "play_set")
    assert_push_event(view, "dj_load", %{deck: "a"})
    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})
    assert_push_event(view, "dj_hint", %{track: %{id: next_id}})
    assert next_id == b.id

    render_hook(view, "track_ended", %{"track_id" => b.id, "awaiting_next" => true})
    refute_push_event(view, "dj_load", _)

    render_hook(view, "track_ended", %{"track_id" => a.id, "awaiting_next" => true})
    id = a.id

    assert_push_event(view, "dj_load", %{
      deck: "b",
      autoplay: true,
      after_end: ^id,
      track: %{id: ^next_id}
    })

    render_hook(view, "track_ended", %{"track_id" => a.id, "awaiting_next" => true})
    refute_push_event(view, "dj_load", _)
  end

  test "an acknowledged hint cannot be restarted by a late request", %{conn: conn} do
    {set, [a, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)
    render_click(view, "play_set")
    assert_push_event(view, "dj_load", %{deck: "a"})
    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})
    render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => b.id})
    render_hook(view, "track_ended", %{"track_id" => a.id, "awaiting_next" => true})
    refute_push_event(view, "dj_load", _)
    refute Playback.quiet_mode_active?()
  end

  test "track_ended clears the playing state (end of set keeps auto on)", %{conn: conn} do
    {set, [a, _b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})

    html = render_hook(view, "track_ended", %{"track_id" => a.id})

    assert html =~ "Sem próxima armada"
    # AUTO continues enabled for the next play
    assert html =~ "Auto"
  end

  test "a next record that reaches the booth after the last song ended is only loaded", %{
    conn: conn
  } do
    {set, [a, b, c]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}, {"Três", 106.0}])
    view = open_console(conn, set)
    render_click(view, "play_set")
    render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})
    render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => b.id})
    render_hook(view, "set_auto", %{"on" => false})

    # The file on B breaks and A ends before the browser hears what comes instead.
    render_hook(view, "deck_error", %{"deck" => "b", "track_id" => b.id, "was_playing" => false})
    cid = c.id
    assert_push_event(view, "dj_hint", %{track: %{id: ^cid}})
    render_hook(view, "track_ended", %{"track_id" => a.id, "awaiting_next" => false})
    assert_push_event(view, "dj_hint_clear", %{})

    # The browser had already put it on B. PLAY there plays what the deck shows.
    render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => c.id})
    assert has_element?(view, "section:has(#dj-play-b) a[href^='/track/#{c.id}']")
    assert render(view) =~ "Sem próxima armada"
  end

  test "a late track_ended for the record that left the air keeps the session playing",
       %{conn: conn} do
    {set, [a, b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)
    render_click(view, "play_set", %{})

    render_hook(view, "transition_started", %{
      "from_track_id" => a.id,
      "to_track_id" => b.id,
      "deck" => "b",
      "type" => "crossfade"
    })

    render_hook(view, "track_ended", %{"track_id" => a.id})
    assert Playback.quiet_mode_active?()
    assert Playback.now_playing().track_id == b.id

    render_hook(view, "track_ended", %{"track_id" => b.id})
    refute Playback.quiet_mode_active?()
  end

  for terminal <- ~w(track_ended deck_error) do
    test "an old tab reporting #{terminal} cannot take the same track from the current tab",
         %{conn: conn} do
      {set, [track]} = set_with_tracks([{"Um", 100.0}])
      first = open_console(conn, set)
      second = open_console(conn, set)
      start = %{"deck" => "a", "track_id" => track.id}

      for view <- [first, second] do
        render_click(view, "play_set")
        render_hook(view, "deck_started", start)
      end

      pointer = %{track_id: track.id, set_id: set.id}
      assert Playback.now_playing() == pointer

      render_hook(first, unquote(terminal), Map.put(start, "was_playing", true))
      assert Playback.now_playing() == pointer
      assert Playback.quiet_mode_active?()

      render_hook(second, "track_ended", start)
      assert Playback.now_playing() == %{track_id: track.id, set_id: nil}
      refute Playback.quiet_mode_active?()
    end
  end

  test "a deck report naming no real deck is ignored", %{conn: conn} do
    {set, [a, _b]} = set_with_tracks([{"Um", 100.0}, {"Dois", 104.0}])
    view = open_console(conn, set)

    for event <- ["deck_started", "transition_cancelled", "deck_error"] do
      render_hook(view, event, %{"deck" => "c", "track_id" => a.id})
    end

    render_hook(view, "transition_started", %{"deck" => "c", "to_track_id" => a.id})
    assert render(view) =~ "Discotecagem"
  end

  describe "a booth coming back from an outage" do
    test "goes on with a set that ran dry with Auto on", %{conn: conn} do
      {set, [a, b]} = set_with_tracks([{"Um", 120.0}, {"Dois", 121.0}])
      view = open_console(conn, set)

      render_hook(view, "console_resync", %{
        "set_id" => set.id,
        "auto" => true,
        "decks" => %{"a" => a.id, "b" => nil},
        "ended" => %{"deck" => "a", "track_id" => a.id}
      })

      id = b.id
      assert_push_event(view, "dj_load", %{deck: "b", autoplay: true, track: %{id: ^id}})
    end

    test "keeps the next record of a paused one that lost its seat", %{conn: conn} do
      {set, [a, b, c]} = set_with_tracks([{"Um", 120.0}, {"Dois", 121.0}, {"Três", 122.0}])
      :ok = Sets.remove(set, b)
      view = open_console(conn, set)

      render_hook(view, "console_resync", %{
        "set_id" => set.id,
        "auto" => true,
        "decks" => %{"a" => b.id, "b" => c.id},
        "paused_deck" => "a",
        "has_hint" => true,
        "armed" => %{"source_track_id" => b.id, "planned_track_id" => c.id}
      })

      id = c.id
      assert_push_event(view, "dj_hint", %{track: %{id: ^id}})
      refute is_nil(a)
    end

    test "hears what was written about its records meanwhile", %{conn: conn} do
      {set, [a, _b]} = set_with_tracks([{"Um", 120.0}, {"Dois", 121.0}])
      lines = [%{"ms" => 12_000, "end_ms" => 15_000, "label" => "Olha pro céu"}]
      Repo.insert!(%TrackLyrics{track_id: a.id, sha256: "a", file: %{}, lines: lines})
      {:ok, _} = Tracks.update(a, %{beat_times_ms: [500, 1_000]})
      view = open_console(conn, set)

      render_hook(view, "console_resync", %{
        "set_id" => set.id,
        "deck" => "a",
        "playing_track_id" => a.id,
        "decks" => %{"a" => a.id, "b" => nil}
      })

      id = a.id
      assert_push_event(view, "dj_lyrics", %{track_id: ^id, lyrics: ^lines, transcribed: true})
      assert_push_event(view, "dj_grid", %{recording_id: ^id, beats: [500, 1_000]})
    end
  end

  describe "the reserve a booth without a server plays from" do
    defp reserved(view) do
      assert_push_event(view, "dj_reserve", %{hints: [_ | _] = hints}, 2_000)
      for hint <- hints, do: {hint.source_track_id, hint.track.id, hint.planned_track_id}
    end

    test "plans the passages after the record on air, and again when the queue changes",
         %{conn: conn} do
      {set, [a, b, c]} = set_with_tracks([{"Um", 120.0}, {"Dois", 121.0}, {"Três", 122.0}])
      view = open_console(conn, set)
      render_hook(view, "set_loop", %{"on" => false})
      render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})
      assert reserved(view) == [{a.id, b.id, b.id}, {b.id, c.id, c.id}]

      :ok = Sets.remove(set, c)
      assert reserved(view) == [{a.id, b.id, b.id}]
    end

    test "gives the planned record its turn after one the DJ loaded in its place",
         %{conn: conn} do
      {set, [a, b, c]} = set_with_tracks([{"Um", 120.0}, {"Dois", 121.0}, {"Três", 122.0}])
      guest = insert(:track, tag_title: "Pedido", bpm_manual: 120.0, duration_ms: 200_000)
      view = open_console(conn, set)
      render_hook(view, "set_loop", %{"on" => false})
      render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})
      assert [_, _] = reserved(view)
      render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => b.id})

      render_hook(view, "deck_loaded", %{
        "deck" => "b",
        "track_id" => guest.id,
        "replaced_hint_id" => b.id
      })

      assert [{_, guest_id, planned} | rest] = reserved(view)
      assert {guest_id, planned} == {guest.id, b.id}
      assert rest == [{guest.id, b.id, b.id}, {b.id, c.id, c.id}]
    end

    test "empties when nothing plays next", %{conn: conn} do
      {set, [a, b]} = set_with_tracks([{"Um", 120.0}, {"Dois", 121.0}])
      view = open_console(conn, set)
      render_hook(view, "set_loop", %{"on" => false})
      render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})
      assert [_] = reserved(view)
      render_hook(view, "deck_started", %{"deck" => "b", "track_id" => b.id})
      assert_push_event(view, "dj_reserve", %{hints: []}, 2_000)
    end
  end

  describe "played + set-membership tracking" do
    test "the fila marks a track as tocada once it goes on air", %{conn: conn} do
      {set, [a, _b]} = set_with_tracks([{"Track A", 120.0}, {"Track B", 122.0}])
      view = open_console(conn, set)

      refute render(view) =~ "tocada"

      html = render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})
      assert html =~ "tocada"
    end

    test "a reconnect keeps the tocada marks the browser reports", %{conn: conn} do
      {set, [a, _b]} = set_with_tracks([{"Track A", 120.0}, {"Track B", 122.0}])
      view = open_console(conn, set)

      html =
        render_hook(view, "console_resync", %{"set_id" => set.id, "played" => [a.id, nil, %{}]})

      assert html =~ "tocada"
    end

    test "the library shows the queue position of members and marks played tracks", %{conn: conn} do
      {set, [member, _]} = set_with_tracks([{"Membro do set", 120.0}, {"Outro membro", 122.0}])

      lib =
        insert(:track,
          status: :present,
          tag_title: "Só na biblioteca",
          tag_artist: "Fulano",
          norm_title: "so na biblioteca",
          norm_artist: "fulano"
        )

      view = open_console(conn, set)
      render_click(view, "rail_tab", %{"tab" => "biblioteca"})
      html = render_change(view, "search_library", %{"q" => ""})

      assert has_element?(
               view,
               "#dj-library-track-#{member.id} button[aria-controls]",
               "Fila nº 1"
             )

      refute has_element?(view, "#dj-library-track-#{lib.id} button[aria-controls]")
      refute html =~ "tocada"

      # playing the library-only track tags it "tocada" in the library
      html = render_hook(view, "deck_started", %{"deck" => "a", "track_id" => lib.id})
      assert html =~ "tocada"
    end

    test "queue shortcuts follow the exact recording when homonyms move or leave", %{conn: conn} do
      {:ok, set} = Sets.create("Dois registros")

      [studio, live] =
        for folder <- ["Estúdio", "Palco"] do
          track =
            insert(:track,
              status: :present,
              tag_title: "Asa Branca",
              tag_artist: "Trio",
              rel_path: "#{folder}/Asa Branca.mp3"
            )

          {:ok, _} = Sets.append(set, track)
          track
        end

      view = open_console(conn, set)

      locate = fn track ->
        "#dj-library-track-#{track.id} button[aria-controls='dj-queue-track-#{track.id}']"
      end

      assert has_element?(view, locate.(studio), "Fila nº 1")
      assert has_element?(view, locate.(live), "Fila nº 2")

      assert has_element?(
               view,
               "#{locate.(live)}[aria-label^='Fila nº 2'][aria-label*='#{live.tag_title}'][aria-label$='#{live.rel_path}']"
             )

      :ok = Sets.move(set, live, :top)
      assert has_element?(view, locate.(live), "Fila nº 1")
      assert has_element?(view, locate.(studio), "Fila nº 2")

      :ok = Sets.remove(set, live)
      refute has_element?(view, locate.(live))
      assert has_element?(view, locate.(studio), "Fila nº 1")

      :ok = Sets.remove(set, studio)
      refute has_element?(view, "#dj-lib-list button[aria-controls]")
    end

    test "switching sets clears the tocada tracking", %{conn: conn} do
      {set1, [a, _]} = set_with_tracks([{"S1 A", 120.0}, {"S1 B", 122.0}])
      {set2, _} = set_with_tracks([{"S2 A", 121.0}, {"S2 B", 123.0}])

      view = open_console(conn, set1)
      assert render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id}) =~ "tocada"

      # a new set resets the played history — the rules start over for its tracks
      html = render_change(view, "select_set", %{"set_id" => set2.id})
      refute html =~ "tocada"
    end
  end

  describe "Fila edits the selected set" do
    defp queue_titles(set), do: Enum.map(Sets.entries(set), & &1.track.tag_title)

    test "a request reports its committed queue seat without starting a deck", %{conn: conn} do
      {set, [song, later]} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}])
      request = insert(:track, status: :present, tag_title: "Pedido")
      view = open_console(conn, set)
      render_click(view, "play_set", %{})
      assert_push_event(view, "dj_load", %{deck: "a"})

      params = %{
        "set_id" => set.id,
        "at" => "next",
        "quiet" => true,
        "order" => [song.id, later.id]
      }

      render_hook(view, "queue_add", Map.put(params, "track_id", song.id))
      assert_reply view, %{error: "Essa é a faixa no ar."}
      render_hook(view, "queue_add", Map.put(params, "track_id", request.id))
      id = request.id
      assert_reply view, %{id: ^id, position: 2}
      assert queue_titles(set) == ["Um", "Pedido", "Dois"]
      refute_push_event(view, "dj_load", %{})
    end

    test "only Próxima with a visible order can ask for an arrival receipt", %{conn: conn} do
      {set, [a, b]} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}])
      request = insert(:track, status: :present, tag_title: "Pedido")
      view = open_console(conn, set)
      params = %{"set_id" => set.id, "track_id" => request.id, "quiet" => true}

      render_hook(view, "queue_add", Map.put(params, "at", "next"))
      assert_reply view, %{error: _}
      render_hook(view, "queue_add", Map.merge(params, %{"at" => "end", "order" => [a.id, b.id]}))
      assert_reply view, %{error: _}
      assert queue_titles(set) == ["Um", "Dois"]
    end

    test "a competing add before the request commits does not grant Undo", %{conn: conn} do
      {set, [a, b]} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}])
      request = insert(:track, status: :present, tag_title: "Pedido")
      view = open_console(conn, set)
      render_click(view, "play_set", %{})

      params = %{
        "set_id" => set.id,
        "track_id" => request.id,
        "at" => "next",
        "quiet" => true,
        "order" => [a.id, b.id]
      }

      # The other editor has committed, but the browser has not seen the broadcast.
      {:ok, _} = Sets.append_quiet(set, request)
      render_hook(view, "queue_add", params)
      assert queue_titles(set) == ["Um", "Dois", "Pedido"]
      assert_reply view, %{error: "A fila mudou. Confira a ordem."}
      assert has_element?(view, "#dj-queue-track-#{request.id}[data-position='3']")
    end

    test "Undo cannot remove another editor's replacement in the very same position", %{
      conn: conn
    } do
      {set, [a, b]} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}])
      request = insert(:track, status: :present, tag_title: "Pedido")
      view = open_console(conn, set)
      render_click(view, "play_set", %{})

      render_hook(view, "queue_add", %{
        "set_id" => set.id,
        "track_id" => request.id,
        "at" => "next",
        "quiet" => true,
        "order" => [a.id, b.id]
      })

      [_, original, _] = RecSetQuery.rows(set.id)
      :ok = Sets.remove(set, request)
      {:ok, 2} = Sets.play_next(set, request, a.id)
      [_, replacement, _] = RecSetQuery.rows(set.id)
      refute original.id == replacement.id

      render_hook(view, "queue_remove", %{
        "set_id" => set.id,
        "track_id" => request.id,
        "order" => [a.id, request.id, b.id],
        "seat" => original.id
      })

      assert queue_titles(set) == ["Um", "Pedido", "Dois"]
      seat = original.id
      assert_reply view, %{seat: ^seat}
    end

    test "Undo of an added request leaves another tab's newer queue untouched", %{conn: conn} do
      {set, [a, b]} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}])
      request = insert(:track, status: :present, tag_title: "Pedido")
      view = open_console(conn, set)
      render_click(view, "play_set", %{})

      params = %{
        "set_id" => set.id,
        "track_id" => request.id,
        "at" => "next",
        "quiet" => true,
        "order" => [a.id, b.id]
      }

      render_hook(view, "queue_add", params)
      assert queue_titles(set) == ["Um", "Pedido", "Dois"]

      # The click has left the browser but a different editor commits first.
      undo = %{"set_id" => set.id, "track_id" => request.id, "order" => [a.id, request.id, b.id]}
      {:ok, 3} = Sets.move_to_position(set, request.id, 3)
      render_hook(view, "queue_remove", undo)
      assert queue_titles(set) == ["Um", "Dois", "Pedido"]
      assert has_element?(view, "#dj-queue-track-#{request.id}[data-position='3']")
    end

    test "Undo of a moved request cannot reorder a newer edit to that same song", %{conn: conn} do
      {set, [a, b, song]} =
        set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}, {"Pedido", 120.0}])

      view = open_console(conn, set)
      render_click(view, "play_set", %{})

      params = %{
        "set_id" => set.id,
        "track_id" => song.id,
        "at" => "next",
        "quiet" => true,
        "order" => [a.id, b.id, song.id]
      }

      render_hook(view, "queue_add", params)
      assert queue_titles(set) == ["Um", "Pedido", "Dois"]

      undo = %{
        "set_id" => set.id,
        "track_id" => song.id,
        "order" => [a.id, song.id, b.id],
        "to" => "3"
      }

      {:ok, 1} = Sets.move_to_position(set, song.id, 1)
      render_hook(view, "queue_move", undo)
      assert queue_titles(set) == ["Pedido", "Um", "Dois"]
      assert has_element?(view, "#dj-queue-track-#{song.id}[data-position='1']")
    end

    test "the library adds a record to the end or as the Próxima without arming a deck",
         %{conn: conn} do
      {set, [_a, _b, _c]} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}, {"Três", 120.0}])
      fim = insert(:track, status: :present, tag_title: "Fim")
      proxima = insert(:track, status: :present, tag_title: "Logo")
      view = open_console(conn, set)
      render_click(view, "play_set", %{})
      assert_push_event(view, "dj_load", %{deck: "a"})

      assert has_element?(view, "#dj-library-track-#{fim.id} [data-queue-add]")
      refute has_element?(view, "#dj-library-track-#{fim.id}[draggable='false']")

      render_hook(view, "queue_add", %{"set_id" => set.id, "track_id" => fim.id, "at" => "end"})
      assert queue_titles(set) == ["Um", "Dois", "Três", "Fim"]
      assert has_element?(view, "#dj-queue-announce", "Fim na fila, nº 4")
      refute has_element?(view, "#dj-library-track-#{fim.id} [data-queue-add]")

      render_hook(view, "queue_add", %{
        "set_id" => set.id,
        "track_id" => proxima.id,
        "at" => "next"
      })

      assert queue_titles(set) == ["Um", "Logo", "Dois", "Três", "Fim"]
      assert has_element?(view, "#dj-queue-announce", "Logo é a Próxima, nº 2")
      assert has_element?(view, "#dj-queue-track-#{proxima.id}")
      refute_push_event(view, "dj_load", %{})
    end

    test "Próxima follows the live queue after another tab removes the playing track", %{
      conn: conn
    } do
      {set, [_a, b, _c]} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}, {"Três", 120.0}])
      request = insert(:track, status: :present, tag_title: "Pedido")
      view = open_console(conn, set)
      render_hook(view, "deck_started", %{"deck" => "b", "track_id" => b.id})
      assert_push_event(view, "dj_hint", %{track: %{title: "Três"}})

      :ok = Sets.remove(set, b)
      refute has_element?(view, "#dj-queue-track-#{b.id}")

      render_hook(view, "queue_add", %{
        "set_id" => set.id,
        "track_id" => request.id,
        "at" => "next"
      })

      assert queue_titles(set) == ["Um", "Pedido", "Três"]
      assert has_element?(view, "#dj-queue-announce", "Pedido é a Próxima, nº 2")
      assert_push_event(view, "dj_hint", %{track: %{title: "Pedido"}, position: 2})
    end

    test "a removed predecessor requested as Próxima is not skipped when it rejoins the queue", %{
      conn: conn
    } do
      {set, [_a, b, c, _d]} =
        set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}, {"Três", 120.0}, {"Quatro", 120.0}])

      view = open_console(conn, set)
      render_hook(view, "deck_started", %{"deck" => "a", "track_id" => c.id})
      assert_push_event(view, "dj_hint", %{track: %{title: "Quatro"}})
      :ok = Sets.remove_block(set, [b.id, c.id])
      assert has_element?(view, "#dj-library-track-#{b.id} [data-queue-add]")

      render_hook(view, "queue_add", %{"set_id" => set.id, "track_id" => b.id, "at" => "next"})
      assert queue_titles(set) == ["Um", "Dois", "Quatro"]
      assert has_element?(view, "#dj-queue-announce", "Dois é a Próxima, nº 2")
      assert_push_event(view, "dj_hint", %{track: %{title: "Dois"}, position: 2})
      assert has_element?(view, "#dj-queue-track-#{b.id} [data-queue-state=next]")
    end

    test "an invalid drop leaves no new seat at the end of the queue", %{conn: conn} do
      {set, _tracks} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}])
      track = insert(:track, status: :present, tag_title: "Pedido")
      view = open_console(conn, set)
      Sets.subscribe_set(set.id)

      for position <- ["4", "2x", 0, %{}, ["2"]] do
        render_hook(view, "queue_add", %{
          "set_id" => set.id,
          "track_id" => track.id,
          "to" => position
        })

        if position == "4", do: assert(render(view) =~ "A fila mudou. Escolha a posição de novo.")
        assert queue_titles(set) == ["Um", "Dois"]
        refute has_element?(view, "#dj-queue-track-#{track.id}")
      end

      refute_received {:set_changed, _}
    end

    test "a malformed move cannot reorder the queue or disconnect the booth", %{conn: conn} do
      {set, [_a, b]} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}])
      view = open_console(conn, set)
      Sets.subscribe_set(set.id)

      for position <- [["1"], %{}, 1.0, "1x", 0] do
        render_hook(view, "queue_move", %{
          "set_id" => set.id,
          "track_id" => b.id,
          "to" => position
        })

        assert queue_titles(set) == ["Um", "Dois"]
        assert has_element?(view, "#dj-queue-track-#{b.id}[data-position='2']")
      end

      refute_received {:set_changed, _}
    end

    test "a record dropped at a place in the Fila takes that place", %{conn: conn} do
      {set, _tracks} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}])
      novo = insert(:track, status: :present, tag_title: "Novo")
      view = open_console(conn, set)

      Sets.subscribe_set(set.id)
      params = %{"set_id" => set.id, "track_id" => novo.id, "to" => "2"}
      render_hook(view, "queue_add", params)
      assert queue_titles(set) == ["Um", "Novo", "Dois"]
      assert has_element?(view, "#dj-queue-announce", "Novo na fila, nº 2")
      assert_received {:set_changed, _}
      render_hook(view, "queue_add", params)
      refute_received {:set_changed, _}

      render_hook(view, "queue_add", %{params | "to" => 3})
      assert queue_titles(set) == ["Um", "Dois", "Novo"]
      assert_received {:set_changed, _}
      refute_received {:set_changed, _}
    end

    test "moving and removing reorder the set; the record on air stays", %{conn: conn} do
      {set, [a, b, c]} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}, {"Três", 120.0}])
      view = open_console(conn, set)
      render_click(view, "play_set", %{})

      render_hook(view, "queue_move", %{"set_id" => set.id, "track_id" => c.id, "to" => "2"})
      assert queue_titles(set) == ["Um", "Três", "Dois"]
      assert has_element?(view, "#dj-queue-announce", "Três na fila, nº 2")
      assert has_element?(view, "#dj-queue-track-#{c.id}[data-position='2']")

      view |> element("#dj-queue-track-#{b.id} button[phx-click=queue_remove]") |> render_click()
      assert queue_titles(set) == ["Um", "Três"]
      assert Repo.get(Beatgrid.Library.Track, b.id)
      assert has_element?(view, "#dj-queue-announce", "Dois saiu da fila")

      assert has_element?(
               view,
               "#dj-queue-track-#{a.id} button[phx-click=queue_remove][disabled]"
             )

      render_hook(view, "queue_remove", %{"set_id" => set.id, "track_id" => a.id})
      assert queue_titles(set) == ["Um", "Três"]
    end

    test "undo returns the removed seat and its transition while the library stays filtered", %{
      conn: conn
    } do
      {set, [a, b, _]} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}, {"Três", 120.0}])
      view = open_console(conn, set)
      render_click(view, "play_set", %{})
      assert_push_event(view, "dj_load", %{deck: "a"})
      render_change(view, "search_library", %{"q" => "Dois"})
      seat = Enum.at(Sets.entries(set), 1)
      view |> element("#dj-queue-track-#{b.id} button[phx-click=queue_remove]") |> render_click()
      assert has_element?(view, "#dj-queue-undo", "Desfazer")
      assert queue_titles(set) == ["Um", "Três"]
      view |> element("#dj-queue-undo") |> render_click()
      refute has_element?(view, "#dj-queue-undo")
      assert queue_titles(set) == ["Um", "Dois", "Três"]
      assert Enum.at(Sets.entries(set), 1).transition == seat.transition
      assert has_element?(view, "#dj-queue-track-#{a.id}[aria-current=step]")
      assert has_element?(view, "#dj-lib-list[data-query=Dois]")
      refute_push_event(view, "dj_load", %{})
    end

    test "undo preserves the actual seat removed when a batch overtakes the booth", %{conn: conn} do
      {set, [a, b, c]} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}, {"Três", 120.0}])
      view = open_console(conn, set)

      Sets.clear_quiet(set)
      {:ok, _} = Sets.append_quiet(set, a)
      {:ok, _} = Sets.append_quiet(set, c)
      decision = %{"enabled" => true, "type" => "echo", "learned_from_ms" => 100_000}
      {:ok, _} = Sets.append_quiet(set, b, "pico", decision)
      expected = Sets.entries(set)

      render_hook(view, "queue_remove", %{"set_id" => set.id, "track_id" => b.id})
      assert queue_titles(set) == ["Um", "Três"]
      view |> element("#dj-queue-undo") |> render_click()

      assert queue_titles(set) == ["Um", "Três", "Dois"]
      assert Sets.entries(set) == expected
    end

    test "undo refuses a changed order even before its broadcast arrives", %{conn: conn} do
      {set, [_a, b, _c]} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}, {"Três", 120.0}])
      view = open_console(conn, set)
      render_hook(view, "queue_remove", %{"set_id" => set.id, "track_id" => b.id})

      # A batch has committed its edit but has yet to notify the booth.
      {:ok, _} = Sets.append_quiet(set, insert(:track, tag_title: "Pedido"))
      Sets.subscribe_set(set.id)
      view |> element("#dj-queue-undo") |> render_click()

      assert queue_titles(set) == ["Um", "Três", "Pedido"]
      assert has_element?(view, "#dj-queue-list", "Pedido")
      refute has_element?(view, "#dj-queue-undo")
      refute_received {:set_changed, _}
    end

    test "a stale undo cannot restore into a different order or set", %{conn: conn} do
      {set, [a, b, c]} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}, {"Três", 120.0}])
      {:ok, other} = Sets.create("Outro")
      view = open_console(conn, set)
      params = %{"set_id" => set.id, "track_id" => b.id}
      render_hook(view, "queue_remove", params)

      token =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#dj-queue-undo")
        |> LazyHTML.attribute("phx-value-token")
        |> hd()

      stale = Map.put(params, "token", token)
      render_hook(view, "queue_move", %{"set_id" => set.id, "track_id" => c.id, "to" => "1"})
      refute has_element?(view, "#dj-queue-undo")
      render_hook(view, "queue_undo", stale)
      assert queue_titles(set) == ["Três", "Um"]
      render_hook(view, "queue_remove", %{params | "track_id" => a.id})
      render_change(view, "select_set", %{"set_id" => other.id})
      refute has_element?(view, "#dj-queue-undo")
      render_hook(view, "queue_undo", stale)
      assert queue_titles(set) == ["Três"]
      assert queue_titles(other) == []
    end

    test "an edit from a page showing another set changes nothing", %{conn: conn} do
      {set, [a, b]} = set_with_tracks([{"Um", 120.0}, {"Dois", 120.0}])
      {:ok, other} = Sets.create("Outro")
      view = open_console(conn, set)

      render_hook(view, "queue_move", %{"set_id" => other.id, "track_id" => b.id, "to" => "1"})
      render_hook(view, "queue_remove", %{"set_id" => other.id, "track_id" => a.id})
      render_hook(view, "queue_move", %{"set_id" => set.id, "track_id" => b.id, "to" => "x"})
      render_hook(view, "queue_add", %{"set_id" => set.id, "track_id" => a.id, "to" => "0"})
      assert queue_titles(set) == ["Um", "Dois"]
    end
  end

  describe "track health in the Fila and the Biblioteca" do
    defp titled(title, attrs \\ []) do
      insert(
        :track,
        Keyword.merge(
          [
            status: :present,
            tag_title: title,
            tag_artist: "Trio",
            norm_title: String.downcase(title),
            norm_artist: "trio",
            bpm_manual: 120.0
          ],
          attrs
        )
      )
    end

    defp health_set(tracks) do
      {:ok, set} = Sets.create_filled("Baile", tracks)
      set
    end

    test "blocked recordings stay searchable and replaceable without offering deck loads", %{
      conn: conn
    } do
      missing = titled("Ausente", integrity_status: :missing_file)
      corrupt = titled("Danificada", quality_issues: [:corrupt])
      lines = [%{"ms" => 12_000, "label" => "Olha pro céu"}]
      Repo.insert!(%TrackLyrics{track_id: missing.id, sha256: "a", file: %{}, lines: lines})
      view = open_console(conn, health_set([missing, corrupt]))

      for track <- [missing, corrupt], deck <- ["a", "b"], list <- ["queue", "library"] do
        assert has_element?(
                 view,
                 "#dj-#{list}-track-#{track.id} button[phx-value-deck=#{deck}][disabled]"
               )
      end

      assert has_element?(view, "#dj-queue-track-#{missing.id} [data-swap]")
      render_change(form(view, "#dj-lib-search", %{"q" => "olha pro ceu"}))
      row = "#dj-library-track-#{missing.id}"
      assert has_element?(view, "#{row} .dj-source-lyric mark", "Olha pro céu")
      refute has_element?(view, "#{row} .dj-source-lyric button[phx-value-deck]")
    end

    test "manual loads recheck availability even if the controller still sees a playable row", %{
      conn: conn
    } do
      track = titled("Unha", tags: ["com defeito"])
      view = open_console(conn, health_set([track]))
      params = %{"deck" => "b", "track_id" => track.id}
      view |> element("#dj-queue-track-#{track.id} button[phx-value-deck=b]") |> render_click()
      assert_push_event(view, "dj_load", %{deck: "b"})

      Repo.update!(Ecto.Changeset.change(track, status: :quarantined))
      html = render_hook(view, "load_deck", params)
      refute_push_event(view, "dj_load", %{})
      assert html =~ "Fora da biblioteca"
      assert html =~ "O deck B não foi alterado."
      assert has_element?(view, "#dj-queue-track-#{track.id} button[phx-value-deck=b][disabled]")
    end

    test "Auto passes over records the DJ took out of the library, before and during the set", %{
      conn: conn
    } do
      [gone, a, bad, c] = Enum.map(~w(Saiu Um Dois Três), &titled/1)
      set = health_set([gone, a, bad, c])
      Repo.update!(Ecto.Changeset.change(gone, status: :quarantined))
      view = open_console(conn, set)
      {a_id, bad_id, c_id} = {a.id, bad.id, c.id}

      render_click(view, "play_set", %{})
      assert_push_event(view, "dj_load", %{track: %{id: ^a_id}, autoplay: true})
      assert_push_event(view, "dj_hint", %{planned_track_id: ^bad_id})

      Repo.update!(Ecto.Changeset.change(bad, status: :quarantined))
      Sets.broadcast_set_changed(set.id)
      assert_push_event(view, "dj_hint", %{planned_track_id: ^c_id})
      assert has_element?(view, "#dj-queue-track-#{bad.id}")
    end

    test "a problem shows as a chip on the row and counts in the Fila header", %{conn: conn} do
      [a, bad, late] = [titled("Um"), titled("Dois", tags: ["com defeito"]), titled("Três")]
      Repo.update!(Ecto.Changeset.change(late, status: :quarantined))
      view = open_console(conn, health_set([a, bad, late]))

      assert has_element?(
               view,
               "#dj-queue-track-#{bad.id} [data-problem=defective]",
               "Com defeito"
             )

      assert has_element?(view, "#dj-library-track-#{bad.id} [data-problem=defective]")
      assert has_element?(view, "#dj-queue-track-#{late.id} [data-severity=blocking]")
      refute has_element?(view, "#dj-queue-track-#{a.id} [data-problem=defective]")
      refute has_element?(view, "#dj-queue-panel [data-severity=curation]")

      # The count is what lies ahead and has not played; the button finds the nearest.
      ahead = "#dj-queue-next-alert[aria-controls='dj-queue-track-#{a.id}']"
      assert has_element?(view, ahead, "3")
      render_click(view, "play_set", %{})
      render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})

      assert has_element?(
               view,
               "#dj-queue-next-alert[aria-controls='dj-queue-track-#{bad.id}']",
               "2"
             )
    end

    test "Trocar hands the seat to another recording found in the library", %{conn: conn} do
      [a, old, c] = [titled("Um"), titled("Roendo Unha"), titled("Três")]

      other =
        titled("Roendo Unha", tag_artist: "Luiz Gonzaga", rel_path: "_Inbox/Roendo Unha.mp3")

      set = health_set([a, old, c])
      view = open_console(conn, set)

      refute has_element?(view, "#dj-swap")
      view |> element("#dj-queue-track-#{old.id} [data-swap]") |> render_click()

      assert has_element?(view, "#dj-swap", "Trocando nº 2")
      assert has_element?(view, "#dj-swap", "Roendo Unha")
      assert has_element?(view, "#dj-lib-query[value='Roendo Unha']")
      assert has_element?(view, "#dj-library-panel button[aria-pressed=true]", "Biblioteca")

      assert has_element?(
               view,
               "#dj-library-track-#{other.id} [data-version-path]",
               other.rel_path
             )

      refute has_element?(view, "#dj-library-track-#{other.id} [data-queue-add]")
      refute has_element?(view, "#dj-library-track-#{old.id} button[phx-click=queue_replace]")

      view
      |> element("#dj-library-track-#{other.id} button[phx-click=queue_replace]")
      |> render_click()

      assert Enum.map(Sets.entries(set), & &1.track.id) == [a.id, other.id, c.id]
      assert Repo.get(Beatgrid.Library.Track, old.id)
      assert has_element?(view, "#dj-queue-announce", "Roendo Unha (Luiz Gonzaga) entrou no nº 2")
      assert has_element?(view, "#dj-queue-track-#{other.id}[data-position='2']")
      refute has_element?(view, "#dj-swap")
      assert has_element?(view, "#dj-library-track-#{other.id} [data-queue-add]") == false
    end

    defp replacement_click(view, replacement) do
      [attrs] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#dj-library-track-#{replacement.id} button[phx-click=queue_replace]")
        |> LazyHTML.attributes()

      for {"phx-value-" <> name, value} <- attrs, into: %{}, do: {name, value}
    end

    test "a delayed replacement cannot take a different swap's seat", %{conn: conn} do
      [a, b, other] = for _ <- 1..3, do: titled("Sina")
      set = health_set([a, b])
      view = open_console(conn, set)
      view |> element("#dj-queue-track-#{a.id} [data-swap]") |> render_click()
      delayed = replacement_click(view, other)
      view |> element("#dj-queue-track-#{b.id} [data-swap]") |> render_click()

      Sets.subscribe_set(set.id)
      render_hook(view, "queue_replace", delayed)
      assert Enum.map(Sets.tracks(set), & &1.id) == [a.id, b.id]
      assert has_element?(view, "#dj-swap", "Trocando nº 2")
      refute_received {:set_changed, _}

      current = replacement_click(view, other)
      render_hook(view, "queue_replace", current)
      render_hook(view, "queue_replace", current)
      assert Enum.map(Sets.tracks(set), & &1.id) == [a.id, other.id]
      assert_received {:set_changed, _}
      refute_received {:set_changed, _}
    end

    test "a replacement cannot follow a seat moved before the booth gets its update", %{
      conn: conn
    } do
      [a, old, c] = [titled("Um"), titled("Sina"), titled("Três")]
      other = titled("Sina", tag_artist: "Outra banda")
      set = health_set([a, old, c])
      view = open_console(conn, set)
      view |> element("#dj-queue-track-#{old.id} [data-swap]") |> render_click()
      click = replacement_click(view, other)

      # A batch has committed a new order and has not yet notified the booth.
      Sets.clear_quiet(set)
      {:ok, _} = Sets.append_quiet(set, a)
      {:ok, _} = Sets.append_quiet(set, c)
      learned = %{"enabled" => true, "type" => "echo", "learned_from_ms" => 100_000}
      {:ok, _} = Sets.append_quiet(set, old, "pico", learned)
      expected = Sets.entries(set)
      Sets.subscribe_set(set.id)

      render_hook(view, "queue_replace", click)
      assert Enum.map(Sets.tracks(set), & &1.id) == [a.id, c.id, old.id]
      assert Sets.entries(set) == expected
      assert has_element?(view, "#dj-queue-track-#{old.id}[data-position='3']")
      refute has_element?(view, "#dj-swap")
      refute_received {:set_changed, _}
    end

    test "a swap closed by reordering stays closed when the recording moves back", %{conn: conn} do
      [a, b, other] = for _ <- 1..3, do: titled("Sina")
      set = health_set([a, b])
      view = open_console(conn, set)
      view |> element("#dj-queue-track-#{b.id} [data-swap]") |> render_click()
      delayed = replacement_click(view, other)

      :ok = Sets.move(set, b, :top)
      refute has_element?(view, "#dj-swap")
      :ok = Sets.move(set, b, :bottom)
      refute has_element?(view, "#dj-swap")
      render_hook(view, "queue_replace", delayed)
      assert Enum.map(Sets.tracks(set), & &1.id) == [a.id, b.id]
    end

    test "a search with no other recording offers to take the record out", %{conn: conn} do
      [a, lonely] = [titled("Um"), titled("Sem Par")]
      set = health_set([a, lonely])
      view = open_console(conn, set)

      view |> element("#dj-queue-track-#{lonely.id} [data-swap]") |> render_click()
      assert has_element?(view, "#dj-swap-empty", "Nenhuma outra gravação nesta busca.")

      view |> element("#dj-swap button", "Tirar da fila") |> render_click()
      assert Enum.map(Sets.entries(set), & &1.track.id) == [a.id]
      refute has_element?(view, "#dj-swap")
    end

    test "the record on air and one put on a deck by hand keep their seats", %{conn: conn} do
      [a, b, c, d] = Enum.map(["Um", "Dois", "Três", "Quatro"], &titled/1)
      other = titled("Quatro", tag_artist: "Outro Trio")
      set = health_set([a, b, c, d])
      view = open_console(conn, set)
      render_click(view, "play_set", %{})
      render_hook(view, "deck_loaded", %{"deck" => "b", "track_id" => c.id})

      for held <- [a, c] do
        refute has_element?(view, "#dj-queue-track-#{held.id} [data-swap]")
        render_hook(view, "swap_start", %{"set_id" => set.id, "track_id" => held.id})
        refute has_element?(view, "#dj-swap")
      end

      # A swap opened before the record went to a deck is refused at the write too.
      view |> element("#dj-queue-track-#{d.id} [data-swap]") |> render_click()
      click = replacement_click(view, other)
      render_hook(view, "deck_loaded", %{"deck" => "b", "track_id" => d.id})
      render_hook(view, "queue_replace", click)
      assert Enum.map(Sets.entries(set), & &1.track.id) == [a.id, b.id, c.id, d.id]
      refute has_element?(view, "#dj-swap")
    end

    test "swapping the armed Próxima arms the new recording", %{conn: conn} do
      [a, b, c] = [titled("Um"), titled("Dois"), titled("Três")]
      other = titled("Dois", tag_artist: "Outro Trio")
      set = health_set([a, b, c])
      view = open_console(conn, set)
      render_click(view, "play_set", %{})
      assert_push_event(view, "dj_load", %{deck: "a"})
      b_id = b.id
      assert_push_event(view, "dj_hint", %{track: %{id: ^b_id}})
      render_hook(view, "hint_armed", %{"deck" => "b", "track_id" => b.id})

      view |> element("#dj-queue-track-#{b.id} [data-swap]") |> render_click()

      view
      |> element("#dj-library-track-#{other.id} button[phx-click=queue_replace]")
      |> render_click()

      other_id = other.id
      assert_push_event(view, "dj_hint", %{track: %{id: ^other_id}})
      assert has_element?(view, "#dj-queue-track-#{other.id} [data-queue-state=next]")
      refute_push_event(view, "dj_load", %{})
    end

    test "a record heard this session takes and loses the defect mark in one click",
         %{conn: conn} do
      [a, b] = [titled("Um"), titled("Dois")]
      view = open_console(conn, health_set([a, b]))

      refute has_element?(view, "[data-defect]")
      render_hook(view, "deck_started", %{"deck" => "a", "track_id" => a.id})
      refute has_element?(view, "#dj-queue-track-#{b.id} [data-defect]")

      toggle = "#dj-queue-track-#{a.id} [data-defect]"
      assert has_element?(view, "#{toggle}[aria-pressed=false]", "Marcar defeito")
      view |> element(toggle) |> render_click()

      assert Repo.get(Beatgrid.Library.Track, a.id).tags == [Health.defect_tag()]
      assert has_element?(view, "#dj-queue-track-#{a.id} [data-problem=defective]")
      assert has_element?(view, "#dj-library-track-#{a.id} [data-defect][aria-pressed=true]")
      assert has_element?(view, "#{toggle}[aria-pressed=true]", "Desmarcar defeito")

      view |> element(toggle) |> render_click()
      assert Repo.get(Beatgrid.Library.Track, a.id).tags == []
      refute has_element?(view, "#dj-queue-track-#{a.id} [data-problem=defective]")
    end
  end
end
