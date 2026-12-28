defmodule BeatgridWeb.BoothSessionsTest do
  @moduledoc """
  Random booth sessions: a DJ plays, passes, cancels, loads by hand, edits the queue
  and loses files or the connection. After every action the browser and the server
  must agree on what is on air and what is armed, and a set that can go on must have
  its next record armed.

  The suite plays a few sessions, enough for coarse breakage. After changing how the
  booth picks or arms the next record, play a hundred (about two minutes). A failure
  prints the seed and the last actions:

      BOOTH_SEED=5042 mix test test/beatgrid_web/live/booth_sessions_test.exs
      BOOTH_SESSIONS=200 mix test test/beatgrid_web/live/booth_sessions_test.exs

  `.github/workflows/nights.yml` plays sessions nobody has played yet, every night.
  """
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Beatgrid.Factory
  import Phoenix.LiveViewTest, except: [render: 1]

  alias Beatgrid.{BoothQueue, GroupSessions, Playback, SetGroups, Sets, SimulatedConsole}
  alias Beatgrid.GroupSessions.Session
  alias Beatgrid.Library.{Track, Tracks}

  @actions 45

  setup :isolate_library_root

  seed = System.get_env("BOOTH_SEED")
  first = String.to_integer(seed || "1")
  count = String.to_integer(System.get_env("BOOTH_SESSIONS") || if(seed, do: "1", else: "5"))

  for seed <- first..(first + count - 1) do
    test "the browser and the server agree through session #{seed}", %{conn: conn} do
      :rand.seed(:exsss, {unquote(seed), 0, 0})
      on_exit(&Playback.deactivate_quiet_mode/0)
      play_session(conn, unquote(seed))
    end
  end

  defp play_session(conn, seed) do
    tracks = for n <- 1..7, do: insert(:track, tag_title: "T#{n}", duration_ms: 200_000)
    sets = for name <- ["S1", "S2"], do: set(name, tracks)
    queues = Enum.map([group_queue(sets) | sets], & &1.id)
    first = pick(queues)
    view = open(conn, first)
    console = SimulatedConsole.settle(%SimulatedConsole{view: view, set: first})

    names = Map.new(tracks, &{&1.id, &1.tag_title})
    session = %{conn: conn, tracks: Enum.map(tracks, & &1.id), queues: queues}

    Enum.reduce(1..@actions, {console, []}, fn _step, {console, log} ->
      {name, act} = session |> actions(console) |> pick()
      console = console |> act.() |> SimulatedConsole.settle()
      log = ["#{name} → #{describe(console)}" | log]

      case disagreements(console) do
        [] -> {console, log}
        found -> flunk(report(seed, found, log, names))
      end
    end)
  end

  defp set(name, tracks) do
    {:ok, set} = Sets.create(name)

    chosen =
      tracks |> Enum.sort_by(fn _ -> :rand.uniform() end) |> Enum.take(1 + :rand.uniform(5))

    for track <- chosen, do: {:ok, _} = Sets.append(set, track)
    set
  end

  # A night of three blocks: the first set comes back at the end, so its records have two places.
  defp group_queue([first, second]) do
    {:ok, group} = SetGroups.create("Noite", :planner)
    for set <- [first, second, first], do: SetGroups.link(group.id, set.id, 30, :planner)
    {:ok, session} = GroupSessions.start(group.id, :booth)
    session
  end

  defp open(conn, set) do
    {:ok, view, _html} = live(conn, ~p"/discotecagem?set=#{set}")
    view
  end

  # ── what a DJ can do from here ───────────────────────────────────────────────

  defp actions(session, console) do
    any = pick(session.tracks)
    rows = SimulatedConsole.server(console.view).queue
    row = pick([any | rows])
    idle = SimulatedConsole.idle(console)

    queue = [
      {"ask #{any} next", &queue(&1, "queue_add", %{"track_id" => any, "at" => "next"})},
      {"ask #{any} next", &queue(&1, "queue_add", %{"track_id" => any, "at" => "next"})},
      {"add #{any}", &queue(&1, "queue_add", %{"track_id" => any, "at" => "end"})},
      {"move #{row}", &queue(&1, "queue_move", %{"track_id" => row, "to" => :rand.uniform(5)})},
      {"move #{row}", &queue(&1, "queue_move", %{"track_id" => row, "to" => :rand.uniform(5)})},
      {"remove #{row}", &queue(&1, "queue_remove", %{"track_id" => row})},
      {"undo", &undo/1},
      {"the editor removes #{row}", &editor_remove(&1, row)},
      {"the editor removes the record on air", &editor_remove(&1, SimulatedConsole.on_air(&1))},
      {"mark the exit of #{any}", &mark_exit(&1, any)},
      {"repeat the set", &SimulatedConsole.toggle_loop/1},
      {"choose a set", &choose(&1, pick(session.queues))},
      {"load #{any} on #{idle}",
       &SimulatedConsole.report(&1, "load_deck", %{"deck" => idle, "track_id" => any})},
      {"reconnect", &reconnect(&1, session.conn)}
    ]

    toggle = {"toggle AUTO", &SimulatedConsole.toggle_auto/1}
    toggles = List.duplicate(toggle, if(console.auto?, do: 1, else: 4))

    queue ++
      toggles ++
      offline_edits(console, rows, session.conn) ++
      if(console.playing?, do: on_air_actions(console, idle), else: silent_actions())
  end

  # A single record cannot loop into itself. Any hint held across the cut must go.
  defp offline_edits(%{playing?: true} = console, [_, _, _ | _] = rows, conn) do
    if set = Sets.get(console.set) do
      [{"remove the rest while offline and reconnect", &remove_rest(&1, set, rows, conn)}]
    else
      []
    end
  end

  defp offline_edits(_console, _rows, _conn), do: []

  defp remove_rest(console, set, rows, conn) do
    GenServer.stop(console.view.pid)

    for id <- rows, id != SimulatedConsole.on_air(console) do
      :ok = Sets.remove(set, Tracks.get(id))
    end

    SimulatedConsole.reconnect(console, open(conn, console.set))
  end

  defp on_air_actions(console, idle) do
    armed =
      if console.hint,
        do: [
          {"the armed record breaks", &SimulatedConsole.break(&1, &1.hint.deck)},
          {"pass and cancel", &SimulatedConsole.fire_and_cancel/1},
          {"pass and cancel", &SimulatedConsole.fire_and_cancel/1},
          {"pass by hand", &SimulatedConsole.fire(&1, "hint")}
        ],
        else: []

    List.duplicate(
      {"AUTO passes", &SimulatedConsole.fire(&1, "window")},
      if(console.auto?, do: 4, else: 0)
    ) ++
      armed ++
      [
        {"pause", &SimulatedConsole.pause/1},
        {"play the other deck", &SimulatedConsole.take_over/1},
        {"the record ends", &SimulatedConsole.run_out/1},
        {"the record on air breaks", &SimulatedConsole.break(&1, &1.active)},
        {"stop", &SimulatedConsole.report(&1, "stop_all", %{})},
        {"eject", &SimulatedConsole.report(&1, "eject_deck", %{"deck" => idle})}
      ]
  end

  defp silent_actions do
    List.duplicate({"play the set", &SimulatedConsole.report(&1, "play_set", %{})}, 3) ++
      List.duplicate({"play the deck", &SimulatedConsole.play/1}, 2)
  end

  defp queue(console, event, params),
    do: SimulatedConsole.report(console, event, Map.put(params, "set_id", console.set))

  defp undo(console) do
    case SimulatedConsole.server(console.view).undo do
      nil -> console
      token -> queue(console, "queue_undo", %{"token" => token})
    end
  end

  defp choose(console, set),
    do: SimulatedConsole.report(console, "select_set", %{"set_id" => set})

  defp editor_remove(console, nil), do: console

  # Another tab edits the set. Only the booth edits a night's queue.
  defp editor_remove(console, id) do
    if set = Sets.get(console.set), do: Sets.remove(set, Tracks.get(Session.recording_id(id)))
    console
  end

  defp mark_exit(console, id) do
    {:ok, track} = id |> Tracks.get() |> Tracks.update(%{cue_points: []})
    ms = 60_000 + 1000 * :rand.uniform(80)
    {:ok, track} = Tracks.add_marker(track, ms)
    {:ok, _track} = Tracks.set_marker_type(track, ms, "outro")
    Playback.broadcast_markers_changed(id)
    console
  end

  defp reconnect(console, conn) do
    GenServer.stop(console.view.pid)
    SimulatedConsole.reconnect(console, open(conn, console.set))
  end

  # ── what must hold after every action ────────────────────────────────────────

  defp disagreements(console) do
    server = SimulatedConsole.server(console.view)
    on_air = SimulatedConsole.on_air(console)
    armed = console.hint && Map.take(console.hint, [:track, :planned, :source])
    saved = console.set |> BoothQueue.get() |> BoothQueue.entries()
    saved = Enum.map(saved, &Track.playback_id(&1.track))
    follower = console.playing? && follower(console, server, on_air)

    [
      {"AUTO", console.auto?, server.auto?},
      {"repeat", console.loop?, server.loop?},
      {"armed", armed, server.hint},
      {"decks", console.decks, server.decks},
      {"playing", console.playing?, server.playing?},
      {"quiet mode", console.playing?, Playback.quiet_mode_active?()},
      {"queue", saved, server.queue}
      | if(console.playing?,
          do: [
            {"on air", on_air, server.on_air},
            {"deck on air", console.active, server.active},
            {"now playing", Session.recording_id(on_air), Playback.now_playing().track_id}
          ],
          else: []
        )
    ]
    |> Enum.reject(fn {_what, browser, server} -> browser == server end)
    |> Enum.map(fn {what, browser, server} ->
      "#{what}: the browser has #{inspect(browser)}, the server #{inspect(server)}"
    end)
    |> Kernel.++(
      # The DJ may eject what is armed; nothing else may leave a set without a next record.
      if(follower && server.hint == nil && console.ejected != on_air,
        do: ["nothing is armed, but #{follower} follows"],
        else: []
      )
    )
  end

  # The next record that opens. After one without a seat, any of a queue on repeat.
  defp follower(console, server, on_air) do
    case Enum.split_while(server.queue, &(&1 != on_air)) do
      {queue, []} ->
        if server.loop?, do: Enum.find(queue, &SimulatedConsole.opens?(console, &1))

      {before, [_on_air | rest]} ->
        candidates = if server.loop?, do: rest ++ before, else: rest
        Enum.find(candidates, &SimulatedConsole.opens?(console, &1))
    end
  end

  defp describe(console) do
    next = if console.hint, do: console.hint.track, else: "–"
    "a:#{deck(console, "a")} b:#{deck(console, "b")} next:#{next}"
  end

  defp deck(%{active: deck, playing?: true} = console, deck), do: "▶#{console.decks[deck]}"
  defp deck(%{active: deck} = console, deck), do: "‖#{console.decks[deck]}"
  defp deck(console, deck), do: console.decks[deck] || "–"

  defp report(seed, found, log, names) do
    text = """
    Seed #{seed}, after #{length(log)} actions:
      #{Enum.join(found, "\n  ")}
    Last actions:
      #{log |> Enum.take(8) |> Enum.reverse() |> Enum.join("\n  ")}
    """

    Enum.reduce(names, text, fn {id, name}, text -> String.replace(text, id, name) end)
  end

  defp pick(list), do: Enum.at(list, :rand.uniform(length(list)) - 1)
end
