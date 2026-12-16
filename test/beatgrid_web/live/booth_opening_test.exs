defmodule BeatgridWeb.BoothOpeningTest do
  use BeatgridWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Beatgrid.Factory
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Markers
  alias Beatgrid.Playback
  alias Beatgrid.Sets

  test "first track and free loads share the file cue, explicit verse zero wins and late analysis never reloads",
       %{conn: conn} do
    track =
      insert(:track, source_playlist: "youtube", duration_ms: 80_000, content_sha256: "take")

    cues = Markers.auto_markers(%{opening: %{"ms" => 3500, "reason" => "silence"}}, track)
    {:ok, track} = Tracks.replace_auto_markers(track, cues)
    {:ok, set} = Sets.create_filled("Abertura", [track, insert(:track, duration_ms: 90_000)])
    {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{set.id}")
    render_click(view, "load_deck", %{"deck" => "b", "track_id" => track.id})

    assert_push_event(view, "dj_load", %{
      deck: "b",
      at_ms: 3500,
      track: %{opening: %{start_ms: 3500}}
    })

    render_click(view, "load_deck", %{"deck" => "b", "track_id" => track.id, "at_ms" => "0"})
    assert_push_event(view, "dj_load", %{deck: "b", at_ms: 0})
    render_click(view, "play_set")
    assert_push_event(view, "dj_load", %{deck: "a", at_ms: 3500})
    {:ok, _} = Tracks.add_marker(track, 1800, nil, "intro")
    Playback.broadcast_markers_changed(track.id)

    assert_push_event(view, "dj_markers", %{
      track_id: _,
      opening: %{confidence: :manual, start_ms: 1800}
    })

    refute_push_event(view, "dj_load", %{})
  end
end
