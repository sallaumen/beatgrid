defmodule BeatgridWeb.PlayerLiveTest do
  # async: false — the handlers update the global NowPlaying pointer.
  use BeatgridWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  alias Beatgrid.{Playback, Sets}

  defmodule QuietModeController do
    def pause(scope) do
      send(test_pid(), {:quiet_pause, scope})
      :ok
    end

    def resume(scope) do
      send(test_pid(), {:quiet_resume, scope})
      :ok
    end

    defp test_pid do
      Application.fetch_env!(:beatgrid, :quiet_mode_test_pid)
    end
  end

  setup do
    prev = Application.get_env(:beatgrid, Beatgrid.Playback.QuietMode)
    Application.put_env(:beatgrid, :quiet_mode_test_pid, self())

    Application.put_env(:beatgrid, Beatgrid.Playback.QuietMode,
      controller: QuietModeController,
      scope: :all
    )

    Playback.deactivate_quiet_mode()
    Playback.clear_now_playing()

    on_exit(fn ->
      Playback.deactivate_quiet_mode()
      Playback.clear_now_playing()

      if prev do
        Application.put_env(:beatgrid, Beatgrid.Playback.QuietMode, prev)
      else
        Application.delete_env(:beatgrid, Beatgrid.Playback.QuietMode)
      end
    end)

    :ok
  end

  test "the player exposes its controls and the state of the marker list", %{conn: conn} do
    track = insert(:track, tag_title: "Baião")
    {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
    render_hook(view, "now_playing", %{"id" => track.id})

    assert has_element?(view, "#player-bar.booth-player[aria-label='Reprodutor']")

    assert has_element?(
             view,
             "#player-toggle[aria-pressed=false] #player-toggle-icon.hero-play-solid"
           )

    assert has_element?(view, "#player-identity-#{track.id}.booth-context")
    assert has_element?(view, "button[aria-controls='player-markers'][aria-expanded=false]")
    view |> element("button[aria-controls='player-markers']") |> render_click()
    assert has_element?(view, "#player-markers.booth-disclosure")
    assert has_element?(view, "#player-identity-#{track.id}.booth-context")
    assert has_element?(view, "button[aria-controls='player-markers'][aria-expanded=true]")

    assert has_element?(
             view,
             "#player-marker-region[phx-click-away][phx-window-keydown][phx-key=Escape]"
           )

    render_keydown(view, "close_markers", %{"key" => "Escape"})
    refute has_element?(view, "#player-markers")
    assert has_element?(view, "#player-marker-toggle[aria-expanded=false]")
    render_click(view, "close_markers")
    refute has_element?(view, "#player-markers")
  end

  test "renders the audio element and starts hidden", %{conn: conn} do
    {:ok, _view, html} = live_isolated(conn, BeatgridWeb.PlayerLive)
    assert html =~ ~s(id="player-audio")
    assert html =~ "hidden"
  end

  test "now_playing renders the track's metadata and a link to its page", %{conn: conn} do
    track = insert(:track, tag_title: "Sina", tag_artist: "Djavan")
    {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)

    html = render_hook(view, "now_playing", %{"id" => track.id})

    assert html =~ "Sina"
    assert html =~ "Djavan"
    assert html =~ "/track/#{track.id}"
  end

  test "now_playing with an id that is not a UUID clears instead of crashing", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
    render_hook(view, "now_playing", %{"id" => "nao-e-uuid"})
    assert Process.alive?(view.pid)
  end

  test "close clears the current track", %{conn: conn} do
    track = insert(:track, tag_title: "Sina", tag_artist: "Djavan")
    {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
    render_hook(view, "now_playing", %{"id" => track.id})

    html = render_click(view, "close")

    refute html =~ "Sina"
  end

  test "closing the older player preserves the same track in the newer tab", %{conn: conn} do
    track = insert(:track)
    {:ok, first, _} = live_isolated(conn, BeatgridWeb.PlayerLive)
    {:ok, second, _} = live_isolated(conn, BeatgridWeb.PlayerLive)
    for view <- [first, second], do: render_hook(view, "now_playing", %{"id" => track.id})

    render_click(first, "close")
    assert Playback.now_playing().track_id == track.id
    render_click(second, "close")
    assert Playback.now_playing().track_id == nil
  end

  test "now_playing with a set stores the pointer and shows a chip linking to the set", %{
    conn: conn
  } do
    track = insert(:track, tag_title: "Asa Branca", tag_artist: "Luiz")
    {:ok, set} = Sets.create("Raízes")
    {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)

    html = render_hook(view, "now_playing", %{"id" => track.id, "set_id" => set.id})

    assert html =~ "Asa Branca"
    assert html =~ "Raízes"
    assert html =~ "/set/#{set.id}"
    assert Playback.now_playing() == %{track_id: track.id, set_id: set.id}
  end

  test "now_playing with a set activates quiet mode until the player closes", %{conn: conn} do
    track = insert(:track, tag_title: "Asa Branca", tag_artist: "Luiz")
    {:ok, set} = Sets.create("Roots")
    {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)

    render_hook(view, "now_playing", %{"id" => track.id, "set_id" => set.id})

    assert_receive {:quiet_pause, :all}
    assert Playback.quiet_mode_active?()

    render_click(view, "close")

    assert_receive {:quiet_resume, :all}
    refute Playback.quiet_mode_active?()
  end

  test "track_ended advances to the next track in the set (the pointer)", %{conn: conn} do
    {:ok, set} = Sets.create("Chain")
    a = insert(:track, tag_title: "First", status: :present)
    b = insert(:track, tag_title: "Second", status: :present)
    {:ok, _} = Sets.append(set, a)
    {:ok, _} = Sets.append(set, b)

    {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
    render_hook(view, "now_playing", %{"id" => a.id, "set_id" => set.id})

    render_hook(view, "track_ended", %{})

    assert_push_event(view, "play_track", %{id: next_id})
    assert next_id == b.id
    assert render(view) =~ "Second"
    assert Playback.now_playing() == %{track_id: b.id, set_id: set.id}
  end

  test "an older tab can advance and finish its own set without taking the newer player's pointer",
       %{conn: conn} do
    [first, last, preview] =
      for title <- ["First", "Last", "Preview"], do: insert(:track, tag_title: title)

    {:ok, set} = Sets.create_filled("Chain", [first, last])
    {:ok, older, _} = live_isolated(conn, BeatgridWeb.PlayerLive)
    {:ok, newer, _} = live_isolated(conn, BeatgridWeb.PlayerLive)

    for player <- [older, newer] do
      render_hook(player, "now_playing", %{"id" => first.id, "set_id" => set.id})
    end

    render_hook(older, "track_ended", %{
      "track_id" => first.id,
      "set_id" => set.id,
      "play_token" => 1
    })

    assert_push_event(older, "play_track", %{id: next_id, after_token: 1})
    assert next_id == last.id
    assert Playback.now_playing() == %{track_id: first.id, set_id: set.id}

    render_hook(newer, "now_playing", %{"id" => preview.id})

    render_hook(older, "track_ended", %{
      "track_id" => last.id,
      "set_id" => set.id,
      "play_token" => 2
    })

    assert_push_event(older, "player_set_finished", %{after_token: 2})
    assert Playback.now_playing() == %{track_id: preview.id, set_id: nil}
  end

  test "track_ended skips set members whose file is missing or quarantined", %{conn: conn} do
    {:ok, set} = Sets.create("Chain")
    a = insert(:track, tag_title: "First", status: :present)

    unavailable =
      for status <- [:missing, :quarantined, :missing, :quarantined],
          do: insert(:track, status: status)

    c = insert(:track, tag_title: "Third", status: :present)
    for track <- [a] ++ unavailable ++ [c], do: {:ok, _} = Sets.append(set, track)

    {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
    render_hook(view, "now_playing", %{"id" => a.id, "set_id" => set.id})
    reads = :counters.new(1, [])
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:beatgrid, :repo, :query],
        &__MODULE__.count_set_read/4,
        {view.pid, reads}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    render_hook(view, "track_ended", %{})

    assert :counters.get(reads, 1) == 1

    assert_push_event(view, "play_track", %{id: next_id})
    assert next_id == c.id
  end

  @doc false
  def count_set_read(_event, _measurements, %{query: query}, {player, reads}) do
    if self() == player and query =~ ~s("rec_set_tracks"), do: :counters.add(reads, 1, 1)
  end

  test "a late end or pause from the previous selection cannot skip the new track", %{conn: conn} do
    tracks = for title <- ["A", "B", "C"], do: insert(:track, tag_title: title)
    [a, b, c] = tracks
    {:ok, set} = Sets.create_filled("Pista", tracks)
    {:ok, view, _} = live_isolated(conn, BeatgridWeb.PlayerLive)
    render_hook(view, "now_playing", %{"id" => b.id, "set_id" => set.id})
    render_hook(view, "playback_paused", %{"track_id" => a.id})
    assert Playback.quiet_mode_active?()

    render_hook(view, "track_ended", %{"track_id" => a.id, "set_id" => set.id, "play_token" => 1})

    render_hook(view, "track_ended", %{
      "track_id" => b.id,
      "set_id" => Ecto.UUID.generate(),
      "play_token" => 2
    })

    assert Playback.now_playing().track_id == b.id

    render_hook(view, "track_ended", %{"track_id" => b.id, "set_id" => set.id, "play_token" => 3})
    assert_push_event(view, "play_track", %{id: id, set_id: set_id, after_token: 3})
    assert {id, set_id} == {c.id, set.id}
    assert_push_event(view, "player_markers", %{track_id: ^id, wave: wave})
    assert wave =~ "/audio/#{id}/waveform?v="

    render_hook(view, "track_ended", %{"track_id" => c.id, "set_id" => set.id, "play_token" => 4})
    assert_push_event(view, "player_set_finished", %{after_token: 4})
    render_hook(view, "playback_playing", %{"track_id" => c.id, "set_id" => set.id})
    refute Playback.quiet_mode_active?()
  end

  test "a stale set link plays a standalone track and keeps jobs running", %{conn: conn} do
    track = insert(:track)
    {:ok, view, _} = live_isolated(conn, BeatgridWeb.PlayerLive)
    render_hook(view, "now_playing", %{"id" => track.id, "set_id" => Ecto.UUID.generate()})
    assert Playback.now_playing() == %{track_id: track.id, set_id: nil}
    refute Playback.quiet_mode_active?()
  end

  test "track_ended honors a set reorder made while playback is running", %{conn: conn} do
    {:ok, set} = Sets.create("Live order")
    a = insert(:track, tag_title: "First", status: :present)
    b = insert(:track, tag_title: "Second", status: :present)
    c = insert(:track, tag_title: "Third", status: :present)
    {:ok, _} = Sets.append(set, a)
    {:ok, _} = Sets.append(set, b)
    {:ok, _} = Sets.append(set, c)

    {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
    render_hook(view, "now_playing", %{"id" => a.id, "set_id" => set.id})

    :ok = Sets.move(set, c, :up)
    render_hook(view, "track_ended", %{})

    assert_push_event(view, "play_track", %{id: next_id})
    assert next_id == c.id
    assert render(view) =~ "Third"
    assert Playback.now_playing() == %{track_id: c.id, set_id: set.id}
  end

  test "a track removed or swapped while it plays leads to the one that followed it", %{
    conn: conn
  } do
    [a, b, c, other] = for title <- ~w(A B C D), do: insert(:track, tag_title: title)

    for edit <- [&Sets.remove(&1, b), &Sets.replace(&1, b, other, 2)] do
      {:ok, set} = Sets.create_filled("Chain", [a, b, c])
      {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
      render_hook(view, "now_playing", %{"id" => b.id, "set_id" => set.id})
      edit.(set)
      render_hook(view, "track_ended", %{})
      assert_push_event(view, "play_track", %{id: next_id})
      assert next_id == c.id
    end
  end

  test "track_ended at the end of the set drops the set context", %{conn: conn} do
    {:ok, set} = Sets.create("Solo")
    a = insert(:track, tag_title: "Only", status: :present)
    {:ok, _} = Sets.append(set, a)

    {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
    render_hook(view, "now_playing", %{"id" => a.id, "set_id" => set.id})

    html = render_hook(view, "track_ended", %{})

    refute html =~ "/set/#{set.id}"
    assert Playback.now_playing() == %{track_id: a.id, set_id: nil}
  end

  test "renders live-safe single-deck set playback without client-side crossfade", %{conn: conn} do
    {:ok, _view, html} = live_isolated(conn, BeatgridWeb.PlayerLive)

    refute html =~ ~s(id="player-audio-b")
    refute html =~ "startCrossfade"
    refute html =~ "set_plan"
  end

  test "now_playing with an unknown track id clears the pointer (no ghost highlight)", %{
    conn: conn
  } do
    track = insert(:track, tag_title: "Real")
    {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
    render_hook(view, "now_playing", %{"id" => track.id})
    assert Playback.now_playing().track_id == track.id

    render_hook(view, "now_playing", %{"id" => "00000000-0000-0000-0000-000000000000"})
    assert Playback.now_playing() == %{track_id: nil, set_id: nil}
  end

  describe "markers" do
    alias Beatgrid.Library.Tracks

    test "now_playing pushes the track's cue points to the hook", %{conn: conn} do
      track = insert(:track, tag_title: "M", cue_points: [%{"ms" => 5000, "label" => "intro"}])
      {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)

      render_hook(view, "now_playing", %{"id" => track.id})

      assert_push_event(view, "player_markers", %{markers: [%{"ms" => 5000, "label" => "intro"}]})
    end

    test "a late cue cannot write the previous position onto another track", %{conn: conn} do
      previous = insert(:track)
      current = insert(:track)
      {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
      render_hook(view, "now_playing", %{"id" => previous.id})
      render_hook(view, "now_playing", %{"id" => current.id})

      render_hook(view, "add_marker", %{"track_id" => previous.id, "ms" => 2500})
      render_hook(view, "add_marker", %{"track_id" => current.id, "ms" => 7500})

      assert [%{"ms" => 7500}] = Tracks.get(current.id).cue_points
      assert Tracks.get(previous.id).cue_points == []
    end

    test "add_marker stores a cue at the live position on the now-playing track", %{conn: conn} do
      track = insert(:track, tag_title: "M")
      {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
      render_hook(view, "now_playing", %{"id" => track.id})

      render_hook(view, "add_marker", %{"ms" => 12_345})

      assert [%{"ms" => 12_345}] = Tracks.get(track.id).cue_points
      assert_push_event(view, "player_markers", %{markers: [%{"ms" => 12_345}]})
    end

    test "add_marker from the track page stores the pressed type", %{conn: conn} do
      track = insert(:track, tag_title: "M")
      {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
      render_hook(view, "now_playing", %{"id" => track.id})

      render_hook(view, "add_marker", %{"track_id" => track.id, "ms" => 9_000, "type" => "outro"})

      assert [%{"ms" => 9_000, "type" => "outro"}] = Tracks.get(track.id).cue_points
    end

    test "reviewed vocal edits stay on their recording and preserve its structural marker", %{
      conn: conn
    } do
      cue = %{
        "ms" => 0,
        "type" => "intro",
        "source" => "auto",
        "label" => "Entrada",
        "vocal_source" => "manual",
        "vocal_label" => "No salão"
      }

      target = insert(:track, cue_points: [cue])
      other = insert(:track, cue_points: [cue])
      {:ok, view, _} = live_isolated(conn, BeatgridWeb.PlayerLive)
      render_hook(view, "now_playing", %{"id" => target.id})
      render_click(view, "toggle_markers")
      view |> form("#player-vocal-0", label: "Meu salão") |> render_submit()

      assert [%{"vocal_label" => "Meu salão", "label" => "Entrada"}] =
               Tracks.get(target.id).cue_points

      render_hook(view, "now_playing", %{"id" => other.id})
      render_hook(view, "remove_vocal_marker", %{"track_id" => target.id, "ms" => "0"})
      assert Tracks.get(other.id).cue_points == [cue]
    end

    test "rename_marker and remove_marker manage cues on the now-playing track", %{conn: conn} do
      track = insert(:track, tag_title: "M", cue_points: [%{"ms" => 7000, "label" => nil}])
      {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
      render_hook(view, "now_playing", %{"id" => track.id})

      render_hook(view, "rename_marker", %{"ms" => "7000", "label" => "build"})
      assert [%{"ms" => 7000, "label" => "build"}] = Tracks.get(track.id).cue_points

      render_hook(view, "remove_marker", %{"ms" => "7000"})
      assert Tracks.get(track.id).cue_points == []
    end

    test "toggle_markers opens the popover listing the cues", %{conn: conn} do
      track = insert(:track, tag_title: "M", cue_points: [%{"ms" => 90_000, "label" => "refrão"}])
      {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
      render_hook(view, "now_playing", %{"id" => track.id})

      html = render_click(view, "toggle_markers")

      assert html =~ "refrão"
      assert html =~ "1:30"
    end

    test "add_marker with nothing playing is a no-op", %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)

      render_hook(view, "add_marker", %{"ms" => 1000})

      assert Playback.now_playing().track_id == nil
    end

    test "marker events ignore empty/non-numeric ms instead of crashing", %{conn: conn} do
      track = insert(:track, tag_title: "M", cue_points: [%{"ms" => 1000, "label" => nil}])
      {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
      render_hook(view, "now_playing", %{"id" => track.id})

      # These would crash a naive String.to_integer/trunc — the handler must no-op.
      render_hook(view, "rename_marker", %{"ms" => "", "label" => "x"})
      render_hook(view, "remove_marker", %{"ms" => "abc"})
      render_hook(view, "add_marker", %{"ms" => "not-a-number"})

      assert render(view) =~ "M"
      assert [%{"ms" => 1000}] = Tracks.get(track.id).cue_points
    end

    test "a marker mutation broadcasts markers_changed so other pages refresh", %{conn: conn} do
      track = insert(:track, tag_title: "M")
      Playback.subscribe_markers()
      {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
      render_hook(view, "now_playing", %{"id" => track.id})

      render_hook(view, "add_marker", %{"ms" => 4000})

      assert_receive {:markers_changed, id}
      assert id == track.id
    end
  end

  test "playing a set keeps metadata server-owned without pushing a client queue plan", %{
    conn: conn
  } do
    {:ok, set} = Sets.create("S")
    a = insert(:track, status: :present, tag_title: "A", bpm_detected: 128.0)
    b = insert(:track, status: :present, tag_title: "B", bpm_detected: 129.0)
    {:ok, _} = Sets.append(set, a)
    {:ok, _} = Sets.append(set, b)

    {:ok, view, _html} = live_isolated(conn, BeatgridWeb.PlayerLive)
    html = render_hook(view, "now_playing", %{"id" => a.id, "set_id" => set.id})

    assert html =~ "A"
    assert html =~ "S"
    assert Playback.now_playing() == %{track_id: a.id, set_id: set.id}
  end

  describe "sticky mount" do
    test "the global player is rendered on each page", %{conn: conn} do
      track = insert(:track, status: :present)

      for path <- ["/", "/revisao", "/painel", "/set", "/track/#{track.id}"] do
        {:ok, _view, html} = live(conn, path)
        assert html =~ ~s(id="player-audio")
      end
    end
  end
end
