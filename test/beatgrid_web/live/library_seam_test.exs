defmodule BeatgridWeb.LibrarySeamTest do
  use BeatgridWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  defp track(title, attrs \\ []) do
    insert(
      :track,
      Keyword.merge(
        [tag_title: title, bpm_manual: 120.0, duration_ms: 180_000, camelot_manual: "1A"],
        attrs
      )
    )
  end

  test "the audition probe refuses to play into a live booth", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/")
    Beatgrid.Playback.activate_quiet_mode()
    render_hook(view, "seam_probe", %{})
    assert_reply(view, %{allowed: false})
    assert render(view) =~ "A cabine está tocando"
    Beatgrid.Playback.deactivate_quiet_mode()
  end

  test "only one visible candidate opens, and releasing the reference closes the reading", %{
    conn: conn
  } do
    ref = track("Sai")
    first = track("Entra")
    second = track("Outra", integrity_status: :missing_file)
    outside = track("Distante", bpm_manual: 90.0)

    for {t, line} <- [
          {ref, %{"ms" => 170_000, "voice_end_ms" => 175_000}},
          {first, %{"ms" => 6000}}
        ] do
      {:ok, _} =
        Beatgrid.Lyrics.save_transcript(
          %{track_id: t.id, sha256: "fixture", file: %{}, lines: [Map.put(line, "label", "x")]},
          origin: :transcription
        )
    end

    {:ok, view, _} = live(conn, ~p"/?view=mix")
    refute has_element?(view, ".lib-gap")
    render_hook(view, "refer", %{"id" => ref.id})
    assert_patch(view)
    assert has_element?(view, "#library-track-#{first.id} button.lib-gap", "22")
    refute has_element?(view, "#library-track-#{ref.id} button.lib-gap")
    render_hook(view, "open_seam", %{"id" => first.id})
    seam = "#library-seam-#{first.id}"
    assert has_element?(view, "#{seam} [role=status] strong", "22 batidas sem voz")
    # Each listening button carries its own moment; the two rows already carry the names.
    assert has_element?(view, "#{seam} [data-audition=out][aria-label*=Sai]", "3:00 · no fim")
    assert has_element?(view, "#{seam} [data-audition=in][aria-label*=Entra]", "0:00")
    refute has_element?(view, seam, "Mesmo andamento")
    render_hook(view, "open_seam", %{"id" => outside.id})
    assert has_element?(view, "#library-seam-#{first.id}")
    render_hook(view, "open_seam", %{"id" => second.id})
    refute has_element?(view, "#library-seam-#{first.id}")
    assert has_element?(view, "#library-seam-#{second.id} [data-audition=pair][disabled]")
    assert has_element?(view, "#library-seam-#{second.id} a[href='/resgate']")
    render_click(view, "release_reference", %{})
    assert_patch(view)
    refute has_element?(view, ".lib-seam")
    refute has_element?(view, ".lib-gap")
  end
end
