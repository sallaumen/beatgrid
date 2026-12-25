# Not a test of this tree: booth_diff.sh copies it into two. Its list of everything a DJ can do
# is long on purpose.
# credo:disable-for-this-file
defmodule BeatgridWeb.BoothTraceTest do
  @moduledoc """
  Random sessions on the booth's LiveView of ONE tree, with everything it says written down:
  messages to the browser, flashes, the state that matters, the now-playing pointer, the
  quiet-mode claim, `:show_started` and the page. `booth_diff.sh` plays the same sessions on
  two trees and compares. When a change renames what `dump/1` reads, teach it both names.
  """
  use BeatgridWeb.ConnCase, async: false, oban: true
  import Beatgrid.Factory
  import Phoenix.LiveViewTest
  alias Beatgrid.Library.Tracks
  alias Beatgrid.{Playback, Repo, Sets}

  @moduletag timeout: :infinity
  setup :isolate_library_root

  test "the guide has its own delivery order within a step" do
    hide = {"guide_hide", %{}}
    stop = {"dj_stop", %{}}
    load = {"dj_load", %{track: "T6"}}
    expected = tidy([:show_started, hide, hide, stop, load])

    assert tidy([hide, :show_started, hide, stop, load]) == expected
    refute tidy([:show_started, hide, stop, load]) == expected
    refute tidy([:show_started, hide, hide, hide, stop, load]) == expected
    refute tidy([hide, hide, stop, load]) == expected
    refute tidy([:show_started, hide, hide, load, stop]) == expected
  end

  first = String.to_integer(System.get_env("TRACE_FIRST", "1"))
  count = String.to_integer(System.get_env("TRACE_COUNT", "10"))

  for seed <- first..(first + count - 1) do
    @tag seed: seed
    test "seed #{seed}", %{conn: conn, seed: seed} do
      :rand.seed(:exsss, {seed, 7, 11})
      steps = String.to_integer(System.get_env("TRACE_STEPS", "40"))
      tracks = for i <- 1..7, do: track(i)
      sets = for n <- 1..2, do: set(n, Enum.take(shuffled(tracks), 3 + :rand.uniform(3)))
      {:ok, view, _} = live(conn, ~p"/discotecagem?set=#{hd(sets).id}")
      names = Map.merge(Map.new(tracks, &{&1.id, &1.tag_title}), Map.new(sets, &{&1.id, &1.name}))
      Process.put(:view, view)
      Playback.subscribe_show_start()
      ctx = %{tracks: tracks, sets: sets, conn: conn}
      flush()

      lines =
        for step <- 1..steps do
          action = pick(ctx, assigns(Process.get(:view)))
          run(Map.put(ctx, :view, Process.get(:view)), action)
          view = Process.get(:view)
          # The reserve waits half a second for the queue to settle: ask for it now.
          send(view.pid, :plan_reserve)
          render(view)
          render_async(view, 20_000)
          page = view |> render() |> rename(names) |> clean()

          if System.get_env("TRACE_PAGES") == "1",
            do:
              File.write!(Path.join(System.fetch_env!("TRACE_OUT"), "#{seed}-#{step}.html"), page)

          term =
            {step, action, tidy(flush()), dump(assigns(view)), Playback.now_playing(),
             Playback.quiet_mode_active?(), :erlang.phash2(page, 1_000_000_000)}

          term
          |> inspect(
            limit: :infinity,
            printable_limit: :infinity,
            width: 100_000,
            custom_options: [sort_maps: true]
          )
          |> rename(names)
        end

      File.write!(
        Path.join(System.fetch_env!("TRACE_OUT"), "#{seed}.txt"),
        Enum.join(lines, "\n")
      )

      Playback.deactivate_quiet_mode()
    end
  end

  defp shuffled(list), do: Enum.sort_by(list, fn _ -> :rand.uniform() end)

  # Ids carry the millisecond: born apart, they sort the same way on every run.
  defp track(i) do
    Process.sleep(2)
    dur = 150_000 + 10_000 * i

    cues = [
      %{"ms" => 1_000 * i, "type" => "intro", "source" => "manual", "label" => nil},
      %{"ms" => dur - 20_000, "type" => "outro", "source" => "manual", "label" => nil}
    ]

    insert(:track,
      status: :present,
      inserted_at: DateTime.add(~U[2026-12-01 12:00:00Z], i, :hour),
      updated_at: DateTime.add(~U[2026-12-01 12:00:00Z], i, :hour),
      tag_title: "T#{i}",
      tag_artist: "A#{i}",
      filename: "t#{i}.mp3",
      rel_path: "MPB/t#{i}.mp3",
      duration_ms: dur,
      bpm_detected: 100.0 + i,
      cue_points: if(:rand.uniform(3) == 1, do: [], else: cues)
    )
  end

  defp set(n, tracks) do
    Process.sleep(2)
    {:ok, set} = Sets.create("S#{n}")
    for t <- tracks, do: {:ok, _} = Sets.append(set, t)
    if :rand.uniform(2) == 1, do: Sets.connect_all(set)
    set
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns
  defp r(list), do: Enum.at(list, :rand.uniform(length(list)) - 1)
  defp key(nil), do: nil
  defp key(t), do: Beatgrid.Library.Track.playback_id(t)
  defp hint(a), do: a.place.armed
  defp on_air(a), do: a.place.on_air

  defp pick(ctx, a) do
    id = r(ctx.tracks).id
    deck = r(["a", "b"])
    idle = if a.active_deck == "a", do: "b", else: "a"
    set_id = a.set && a.set.id
    hint = hint(a)
    air = on_air(a)

    armed =
      hint &&
        %{"source_track_id" => hint.source_track_id, "planned_track_id" => hint.planned_track_id}

    row = if a.entries == [], do: id, else: key(r(a.entries).track)
    decks = %{"a" => key(a.deck_a), "b" => key(a.deck_b)}
    preload = (hint && hint.delivery_id) || id
    marks = ctx.tracks |> Enum.take(:rand.uniform(4) - 1) |> Enum.map(& &1.id)
    said_set = r([set_id, set_id, set_id, set_id, nil, r(ctx.sets).id])

    sync = %{
      "set_id" => said_set,
      "auto" => r([true, true, false]),
      "decks" => decks,
      "played" => marks,
      "room_available" => r([true, true, true, false])
    }

    by_hand =
      hint &&
        %{
          "planned_track_id" => hint.planned_track_id,
          "source_track_id" => hint.source_track_id,
          "set_id" => hint.set_id,
          "deck" => idle,
          "track_id" => r([id, decks[idle] || id])
        }

    sync =
      if by_hand && :rand.uniform(2) == 1, do: Map.put(sync, "manual_hint", by_hand), else: sync

    common = [
      {:ev, "deck_started", %{"deck" => deck, "track_id" => id}},
      {:ev, "deck_started", %{"deck" => a.active_deck || deck, "track_id" => air || id}},
      {:ev, "deck_loaded",
       %{"deck" => idle, "track_id" => id, "replaced_hint_id" => hint && hint.delivery_id}},
      {:ev, "deck_ejected", %{"deck" => deck}},
      {:ev, "console_idle", %{}},
      {:ev, "toggle_loop", %{}},
      {:ev, "set_loop", %{"on" => r([true, false])}},
      {:ev, "stop_all", %{}},
      {:ev, "play_set", %{}},
      {:ev, "play_set", %{}},
      {:ev, "track_ended", %{"track_id" => air || id}},
      {:ev, "track_ended", %{"track_id" => id}},
      {:ev, "deck_error",
       %{
         "deck" => a.active_deck || deck,
         "track_id" => air || id,
         "was_playing" => r([true, true, false])
       }},
      {:ev, "deck_error", %{"deck" => idle, "track_id" => preload}},
      {:ev, "deck_error", %{"deck" => idle, "track_id" => preload}},
      {:ev, "transition_cancelled", %{"deck" => idle, "track_id" => id}},
      {:select, r([nil | Enum.map(ctx.sets, & &1.id)])},
      {:marker, id, 5_000 * :rand.uniform(20)},
      {:ev, "queue_add", %{"set_id" => set_id, "track_id" => id, "at" => "next"}},
      {:ev, "queue_add", %{"set_id" => set_id, "track_id" => id, "at" => r(["next", "end"])}},
      {:ev, "queue_move",
       %{"set_id" => set_id, "track_id" => row, "to" => "#{:rand.uniform(5)}"}},
      {:ev, "queue_move",
       %{"set_id" => set_id, "track_id" => row, "to" => "#{:rand.uniform(5)}"}},
      {:ev, "queue_remove", %{"set_id" => set_id, "track_id" => row}},
      {:undo, set_id},
      {:remove, set_id, air},
      {:remove, set_id, air},
      {:remove, set_id, row},
      {:ev, "eject_deck", %{"deck" => deck}},
      {:ev, "preflight", %{}},
      {:ev, "console_resync", Map.put(sync, "loop", r([true, false]))},
      {:ev, "console_resync", Map.put(sync, "paused_deck", deck)},
      {:ev, "console_resync",
       Map.merge(sync, %{"paused_deck" => a.active_deck || deck, "has_hint" => true})},
      {:ev, "console_resync",
       Map.merge(sync, %{"decks" => r([nil, %{"a" => "x", "b" => 3}]), "played" => "x"})},
      {:ev, "room_output", %{"available" => r([true, true, false])}},
      {:ev, "toggle_auto", %{}},
      {:ev, "deck_started", %{"deck" => idle, "track_id" => air || id}},
      {:ev, "deck_started", %{"deck" => idle, "track_id" => preload}},
      {:ev, "deck_loaded",
       %{"deck" => idle, "track_id" => air || id, "replaced_hint_id" => hint && hint.delivery_id}},
      {:ev, "deck_loaded", %{"deck" => a.active_deck || deck, "track_id" => id}},
      {:ev, "deck_ejected", %{"deck" => idle}},
      {:lyrics, id},
      {:reconnect, r([air, id]), a.active_deck || deck, sync, armed},
      {:orphan_next, set_id, air,
       a.entries |> Enum.map(&key(&1.track)) |> Enum.take_while(&(&1 != air))},
      {:orphan_next, set_id, air,
       a.entries |> Enum.map(&key(&1.track)) |> Enum.take_while(&(&1 != air))},
      {:orphan_reload, set_id, air, a.active_deck || deck, sync},
      {:orphan_reload, set_id, air, a.active_deck || deck, sync}
    ]

    from_hint =
      if hint do
        go =
          {:ev, "transition_started",
           %{
             "from_track_id" => air,
             "to_track_id" => hint.delivery_id,
             "deck" => idle,
             "origin" => r(["hint", "window", "ended"]),
             "postponed" => r([true, false]),
             "at_ms" => 100_000 + 1000 * :rand.uniform(30),
             "set_id" => set_id
           }}

        landed = {:ev, "hint_armed", %{"deck" => idle, "track_id" => hint.delivery_id}}
        back = {:cancel, idle, hint.delivery_id, a.active_deck || deck, air || id}
        [go, go, go, go, go, landed, landed, back, back]
      else
        []
      end

    r(common ++ from_hint)
  end

  @server File.read!("lib/beatgrid_web/live/discotecagem_live.ex")
  @legacy_auto String.contains?(@server, ~s|handle_event("toggle_auto"|)
  @legacy_loop String.contains?(@server, ~s|handle_event("toggle_loop"|)

  defp run(%{view: v}, {:ev, "toggle_loop", _}) do
    if @legacy_loop,
      do: render_hook(v, "toggle_loop", %{}),
      else: render_hook(v, "set_loop", %{"on" => not assigns(v).place.loop})
  end

  defp run(%{view: v}, {:ev, "toggle_auto", _}) do
    if @legacy_auto,
      do: render_hook(v, "toggle_auto", %{}),
      else: render_hook(v, "set_auto", %{"on" => not assigns(v).auto?})
  end

  defp run(%{view: v}, {:ev, name, params}), do: render_hook(v, name, params)
  defp run(%{view: v}, {:select, id}), do: render_hook(v, "select_set", %{"set_id" => id || ""})

  defp run(%{view: v}, {:undo, set_id}) do
    undo = assigns(v).queue_undo
    render_hook(v, "queue_undo", %{"set_id" => set_id, "token" => undo && undo[:token]})
  end

  defp run(%{view: v}, {:marker, id, ms}) do
    t = Tracks.get(id)
    outro = %{"ms" => ms, "type" => "outro", "source" => "manual", "label" => nil}
    cues = [outro | Enum.reject(t.cue_points || [], &(&1["type"] == "outro"))]
    {:ok, _} = t |> Ecto.Changeset.change(cue_points: cues) |> Repo.update()
    Playback.broadcast_markers_changed(id)
    render(v)
  end

  defp run(%{view: v}, {:lyrics, id}) do
    send(v.pid, {:lyrics_changed, id})
    render(v)
  end

  defp run(_ctx, {:remove, set, id}) when is_nil(set) or is_nil(id), do: :ok

  defp run(%{view: v}, {:remove, set, id}) do
    Sets.remove(Sets.get(set), Tracks.get(id))
    render(v)
  end

  # The record on air loses its seat, then one that played before it is asked for next.
  defp run(ctx, {:orphan_next, set, air, before}) do
    run(ctx, {:remove, set, air})

    if set && before != [] do
      add = %{"set_id" => set, "track_id" => List.last(before), "at" => "next"}
      run(ctx, {:ev, "queue_add", add})
    end
  end

  # It loses its seat and the page reloads: a new process hears it from the browser.
  defp run(ctx, {:orphan_reload, set, air, deck, sync}) do
    run(ctx, {:remove, set, air})
    hint = hint(assigns(ctx.view))
    GenServer.stop(ctx.view.pid)
    path = if set, do: ~p"/discotecagem?set=#{set}", else: ~p"/discotecagem"
    {:ok, view, _} = live(ctx.conn, path)
    Process.put(:view, view)

    armed =
      hint &&
        %{"source_track_id" => hint.source_track_id, "planned_track_id" => hint.planned_track_id}

    if air, do: run(%{ctx | view: view}, {:reconnect, air, deck, sync, armed})
  end

  defp run(%{view: v}, {:cancel, deck, to, back_deck, back}) do
    render_hook(v, "transition_started", %{
      "to_track_id" => to,
      "from_track_id" => back,
      "deck" => deck,
      "origin" => "window"
    })

    render_hook(v, "transition_cancelled", %{"deck" => back_deck, "track_id" => back})
  end

  defp run(%{view: v}, {:reconnect, id, deck, sync, armed}) do
    params =
      Map.merge(sync, %{
        "playing_track_id" => id,
        "deck" => deck,
        "decks" => Map.put(sync["decks"], deck, id),
        "armed" => armed,
        "has_hint" => armed != nil
      })

    render_hook(v, "console_resync", params)
  end

  defp dump(a) do
    h = hint(a)

    hint =
      h &&
        {key(h.track), h.delivery_id, h.planned_track_id, h.source_track_id, h.position,
         h.transition, h.set_id, h[:voice_clash], h[:transition_options]}

    [
      air: on_air(a),
      deck: a.active_deck,
      playing: a.playing?,
      loop: a.place.loop,
      hint: hint,
      hint_deck: h && h.deck,
      a: key(a.deck_a),
      b: key(a.deck_b),
      set: a.set && a.set.id,
      entries: Enum.map(a.entries, &{key(&1.track), &1.position}),
      played: Enum.sort(a.played),
      auto: a.auto?,
      room: a.room_available?,
      lyrics: {length(a.lyrics_a), length(a.lyrics_b)},
      failed: Enum.sort(a.place.failed),
      seat: {a.place.order, a.place.predecessors, a.place.unseated},
      announce: a.queue_announce,
      undo: a.queue_undo != nil,
      flash: a.flash,
      preflight: a.preflight && length(a.preflight.issues)
    ]
  end

  defp flush(acc \\ []) do
    receive do
      {_ref, {:push_event, event, _}} when event in ["dj_loop", "dj_auto"] -> flush(acc)
      {_ref, {:push_event, name, payload}} -> flush([{name, slim(payload)} | acc])
      :show_started -> flush([:show_started | acc])
      _ -> flush(acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The reserve is planned in a task of its own: when it lands is luck, what it says is not.
  defp tidy(pushes) do
    {reserve, rest} = Enum.split_with(pushes, &match?({"dj_reserve", _}, &1))
    if reserve != [], do: Process.put(:reserve, List.last(reserve))

    # FindLive receives the same broadcast as the test via a different process.
    # Compare both streams in order on each step, including duplicate pushes.
    {guide, booth} = Enum.split_with(rest, &match?({"guide_hide", _}, &1))
    {booth, guide, Process.get(:reserve)}
  end

  defp slim(%{hints: hints} = p), do: %{p | hints: Enum.map(hints, &slim/1)}
  defp slim(%{track: %{id: id}} = p), do: %{p | track: id}
  defp slim(p), do: p

  # Ids LiveView and Phoenix draw at random.
  # Two sets or library rows saved in the same second are listed in either order: lines are
  # compared as a bag. The queue's order is in the dump.
  defp clean(html) do
    html
    # No downloads in this rig. Only the empty sticky child mount and its
    # empty hook may differ. Keep any actual receipt in the comparison.
    |> String.replace(
      ~r{<div (?=[^>]*id="arrival-view")[^>]*>\s*(?:<div (?=[^>]*id="arrival")[^>]*>\s*</div>\s*)?</div>},
      ""
    )
    |> String.replace(~s( phx-click="toggle_loop"), "")
    |> String.replace(~s(phx-click="toggle_auto"), ~s(data-dj-auto="true"))
    |> String.replace(~r{<option value="S[12]".*?</option>}s, "")
    |> String.replace(
      ~r{(id="phx-[^"]*"|data-phx-(session|static)="[^"]*"|csrf-token" content="[^"]*"|name="_csrf_token"[^>]*)},
      ""
    )
    |> String.replace("><", ">\n<")
    |> String.split("\n")
    |> Enum.sort()
    |> Enum.join("\n")
  end

  defp rename(text, names) do
    Regex.replace(~r/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/, text, &Map.get(names, &1, "?"))
  end
end
