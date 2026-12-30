defmodule BeatgridWeb.UITest do
  use Beatgrid.DataCase, async: true

  import Phoenix.LiveViewTest

  alias Beatgrid.Dashboard.Preview
  alias Beatgrid.Library.GenreFolders
  alias BeatgridWeb.UI.Format

  describe "shared formatters" do
    test "a count agrees with its noun" do
      assert Format.track_count(0) == "0 faixas"
      assert Format.track_count(1) == "1 faixa"
      assert Format.track_count(2) == "2 faixas"
      assert Format.counted(1, "consulta", "consultas") == "1 consulta"
    end

    test "a stored instant is written on the machine's wall clock, never as UTC" do
      at = ~U[2026-12-07 14:57:00Z]

      {{_, month, day}, {hour, minute, _}} =
        :calendar.universal_time_to_local_time({{2026, 12, 7}, {14, 57, 0}})

      pad = &String.pad_leading(Integer.to_string(&1), 2, "0")

      assert Format.local_time(at) == "#{pad.(day)}/#{pad.(month)} #{pad.(hour)}:#{pad.(minute)}"
      assert Format.local_time(DateTime.to_naive(at), "%d/%m/%Y") =~ ~r/\A\d\d\/12\/2026\z/
    end

    test "no screen stamps a date on its own: after 21h, UTC is already tomorrow" do
      # The session list falls back to UTC, and says so, until its hook writes the browser's time.
      allowed = ~w(lib/beatgrid_web/ui/format.ex lib/beatgrid_web/live/set_group_live.ex)

      offenders =
        for path <- Path.wildcard("lib/beatgrid_web/**/*.{ex,heex}") -- allowed,
            File.read!(path) =~ "Calendar.strftime",
            do: path

      assert offenders == []
    end

    test "a measure is written with the comma the DJ types in Ajustes" do
      assert Format.format_decimal(-14.25) == "-14,3"
      assert Format.format_decimal(3) == "3,0"
      assert Format.format_decimal(0.9, 2) == "0,90"
      assert Format.format_decimal(nil) == "—"
      assert Format.format_lufs(-14.2) == "-14,2 LUFS"
      assert Format.format_gain(2.1) == "+2,1 dB"
      assert Format.format_gain(-3.0) == "-3,0 dB"
      assert Format.format_gain(-0.04) == "0,0 dB"
    end

    test "no screen writes a decimal on its own: half of them forgot the comma" do
      # The opening's readout keeps up to three places and drops the zeros.
      allowed = ~w(lib/beatgrid_web/ui/format.ex lib/beatgrid_web/components/record_opening.ex)

      offenders =
        for path <- Path.wildcard("lib/beatgrid_web/**/*.{ex,heex}") -- allowed,
            File.read!(path) =~ ~r/float_to_binary|Float\.round\(.*\)\} *[[:alpha:]]/,
            do: path

      assert offenders == []
    end

    test "the domain's reason for an unplayable file uses the health chip's wording" do
      assert Preview.unplayable_reason(:corrupt) ==
               String.downcase(BeatgridWeb.UI.health_label(:corrupt))

      assert Preview.unplayable_reason(:missing_file) ==
               String.downcase(BeatgridWeb.UI.health_label(:missing_file))
    end
  end

  describe "play_button/1" do
    test "both score layouts express one choice, including zero and no rating" do
      for compact <- [false, true], {score, selected} <- [{nil, "clear"}, {0, "0"}, {7, "7"}] do
        control =
          render_component(&BeatgridWeb.UI.rating_control/1,
            value: score,
            compact: compact,
            event: "rate_track",
            track_id: "test-track"
          )
          |> LazyHTML.from_fragment()

        buttons =
          LazyHTML.query(
            control,
            "[aria-label='Nota da faixa'] button[phx-click=rate_track][phx-value-track_id=test-track]"
          )

        assert length(LazyHTML.attribute(buttons, "phx-value-n")) == 12

        assert [selected] ==
                 control
                 |> LazyHTML.query("[role=toolbar] button[tabindex='0']")
                 |> LazyHTML.attribute("phx-value-n")

        assert [selected] ==
                 control
                 |> LazyHTML.query("button[aria-pressed=true]")
                 |> LazyHTML.attribute("phx-value-n")
      end
    end

    test "dispatches beatgrid:play to the global player with src + id" do
      html =
        render_component(&BeatgridWeb.UI.play_button/1,
          src: "/audio/abc-123",
          track_id: "abc-123",
          preview: true
        )

      assert html =~ "beatgrid:play"
      assert html =~ "#player-audio"
      assert html =~ "abc-123"
      assert html =~ "hero-play-solid"
    end
  end

  describe "health_chips/1" do
    alias Beatgrid.Library.Health

    test "shows the two gravest problems and counts the rest" do
      html =
        render_component(&BeatgridWeb.UI.health_chips/1,
          problems: [:rename_pending, :no_lyrics, :missing_file, :gain_pending]
        )

      assert html =~ ~r/Arquivo ausente.*Ganho pendente/s
      assert html =~ ~s(data-severity="blocking")
      assert html =~ "--c:var(--color-coral)"
      assert html =~ "--c:var(--color-amber)"
      refute html =~ ~s(data-problem="no_lyrics")
      assert html =~ "+2"
      assert html =~ "Sem letra, Renomear"
    end

    test "a healthy track renders nothing" do
      assert render_component(&BeatgridWeb.UI.health_chips/1, problems: []) =~ ~r/\A\s*\z/
    end

    test "a dense row can keep only the serious severities" do
      html =
        render_component(&BeatgridWeb.UI.health_chips/1,
          problems: [:move_pending, :corrupt],
          severities: [:blocking, :preparation]
        )

      assert html =~ "Corrompido"
      refute html =~ "Sugestão de pasta"
      refute html =~ "+1"
    end

    test "every problem has a name, a hint and a severity colour" do
      for problem <- Health.problems() do
        assert BeatgridWeb.UI.health_label(problem) != ""
        assert BeatgridWeb.UI.health_hint(problem) =~ ~r/\.$/
        assert BeatgridWeb.UI.health_color(Health.severity(problem)) =~ "--color-"
      end
    end
  end

  test "unknown confidence keeps a distinct neutral chip state" do
    for level <- [nil, :none] do
      html = render_component(&BeatgridWeb.UI.confidence_chip/1, level: level)
      assert html =~ ~s(data-confidence="none")
      assert html =~ "SEM MATCH"
    end
  end

  test "highlighted covers and set rows address their own audio, even across tabs" do
    for {component, attrs} <- [
          {&BeatgridWeb.UI.cover_play/1, [play_src: "/audio/local", preview: true]},
          {&BeatgridWeb.UI.play_button/1, [src: "/audio/local", preview: false, set_id: "baile"]}
        ] do
      html = render_component(component, [track_id: "local", playing?: true] ++ attrs)

      [command] =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("button")
        |> LazyHTML.attribute("phx-click")

      assert [
               [
                 "dispatch",
                 %{"event" => "beatgrid:play", "to" => "#player-audio", "detail" => detail}
               ]
             ] =
               Jason.decode!(command)

      assert %{"id" => "local", "src" => "/audio/local", "toggle_if_current" => true} = detail
      assert detail["preview"] == attrs[:preview]
      assert detail["set_id"] == attrs[:set_id]
    end
  end

  test "marker type controls expose one selected state per cue" do
    html =
      render_component(&BeatgridWeb.UI.marker_list/1,
        markers: [%{"ms" => 0, "label" => "Entrada", "type" => "intro"}],
        track_id: "local",
        play_src: "/audio/local"
      )

    assert ["intro"] =
             html
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("button[aria-pressed=true]")
             |> LazyHTML.attribute("phx-value-type")
  end

  describe "cover_src/1 art trust" do
    test "shows art only when trusted and confidence isn't low" do
      song = %{image_url: "https://img/x.jpg"}

      assert BeatgridWeb.UI.cover_src(%{
               soundcharts_song: song,
               sc_art_trusted: true,
               sc_match_confidence: :high
             }) ==
               "https://img/x.jpg"

      assert BeatgridWeb.UI.cover_src(%{
               soundcharts_song: song,
               sc_art_trusted: false,
               sc_match_confidence: :high
             }) == nil

      assert BeatgridWeb.UI.cover_src(%{
               soundcharts_song: song,
               sc_art_trusted: true,
               sc_match_confidence: :low
             }) == nil

      assert BeatgridWeb.UI.cover_src(%{
               soundcharts_song: nil,
               sc_art_trusted: true,
               sc_match_confidence: :high
             }) == nil
    end
  end

  describe "cover_play/1" do
    test "the playable tile reserves its face for playback while a standalone cover keeps the artist initials" do
      artist = "Elis Regina"
      cover = render_component(&BeatgridWeb.UI.cover/1, artist: artist)
      assert LazyHTML.text(LazyHTML.from_fragment(cover)) =~ "ER"

      for src <- [nil, "/images/record.jpg"] do
        preview =
          render_component(&BeatgridWeb.UI.cover_play/1,
            artist: artist,
            src: src,
            play_src: "/audio/xyz",
            track_id: "xyz"
          )
          |> LazyHTML.from_fragment()

        refute LazyHTML.text(preview) =~ "ER"
        assert LazyHTML.attribute(LazyHTML.query(preview, "button"), "aria-label") == ["Tocar"]
        assert LazyHTML.attribute(LazyHTML.query(preview, "img"), "src") == List.wrap(src)
      end
    end

    test "the cover keeps its preview button visible and focusable before hover" do
      html =
        render_component(&BeatgridWeb.UI.cover_play/1,
          play_src: "/audio/xyz",
          track_id: "xyz",
          artist: "Elis",
          size: 38
        )

      assert html =~ "beatgrid:play"
      assert html =~ "#player-audio"
      assert html =~ "xyz"
      doc = LazyHTML.from_fragment(html)
      button = LazyHTML.query(doc, "button")
      [classes] = LazyHTML.attribute(button, "class")
      assert LazyHTML.attribute(button, "type") == ["button"]
      refute "hidden" in String.split(classes)
      assert LazyHTML.attribute(button, "tabindex") != ["-1"]
      assert html =~ "hero-play-solid"
    end

    test "the current track keeps its labeled control with reduced motion" do
      html =
        render_component(&BeatgridWeb.UI.cover_play/1,
          play_src: "/audio/xyz",
          track_id: "xyz",
          playing?: true
        )

      assert html =~ ~s(aria-label="Tocar ou pausar")
      assert html =~ "#player-audio"
      assert html =~ "motion-safe:animate-spin"
    end
  end

  describe "format_views/1" do
    test "formata views em pt-BR" do
      assert BeatgridWeb.UI.format_views(nil) == "—"
      assert BeatgridWeb.UI.format_views(950) == "950"
      assert BeatgridWeb.UI.format_views(12_000) == "12 mil"
      assert BeatgridWeb.UI.format_views(2_300_000) == "2,3 mi"
    end
  end

  describe "format_age/1" do
    test "formata idade da publicação" do
      assert BeatgridWeb.UI.format_age(nil) == "—"
      today = Date.utc_today()
      assert BeatgridWeb.UI.format_age(today) == "este ano"
      assert BeatgridWeb.UI.format_age(Date.add(today, -800)) =~ "há 2 anos"
    end
  end

  describe "folder_color/1 and folder_label/1 DB fallback" do
    # The dynamic-key path reads GenreFolders.by_key/0 — a global cache the
    # sandbox can't roll back. Factory inserts bypass the invalidating context
    # writes, so each test starts (and leaves) the cache cold.
    setup do
      GenreFolders.invalidate()
      on_exit(fn -> GenreFolders.invalidate() end)
    end

    test "uses the hardcoded fast path for seeded keys" do
      assert BeatgridWeb.UI.folder_color("mpb") == "#8b7bf0"
      assert BeatgridWeb.UI.folder_label("mpb") == "MPB"
    end

    test "falls back to a DB-present folder's color + display_name" do
      insert(:genre_folder,
        key: "samba",
        display_name: "Samba",
        dir_name: "Samba",
        color: "#abc123"
      )

      assert BeatgridWeb.UI.folder_color("samba") == "#abc123"
      assert BeatgridWeb.UI.folder_label("samba") == "Samba"
    end

    test "a totally-unknown key returns gray / the key, and nil stays a dash" do
      assert BeatgridWeb.UI.folder_color("ghost") == "#9498a6"
      assert BeatgridWeb.UI.folder_label("ghost") == "ghost"
      assert BeatgridWeb.UI.folder_label(nil) == "—"
    end

    test "a folder write through the context refreshes the cached lookup" do
      # Warm the cache while the key is unknown…
      assert BeatgridWeb.UI.folder_label("samba2") == "samba2"

      # …then a context write must invalidate it, or the badge stays stale.
      {:ok, _} =
        GenreFolders.create(%{
          key: "samba2",
          display_name: "Samba Dois",
          dir_name: "Samba Dois"
        })

      assert BeatgridWeb.UI.folder_label("samba2") == "Samba Dois"
    end
  end
end
