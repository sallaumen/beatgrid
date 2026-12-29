defmodule BeatgridWeb.WholeBoothTest do
  @moduledoc """
  A night on the whole booth: the real LiveView, the real browser console and the real audio
  engine, joined by this test instead of a socket. A DJ does anything at any moment: plays,
  passes, cancels, scrubs, loads by hand, edits the queue here and in another tab, loses files
  and the connection. After each gesture both halves must agree. Then the hands go off the desk
  and the set must go on alone, sometimes without a server.

  `BoothSessionsTest` and `dj_engine_sessions.test.mjs` are faster and say more about one half.
  This one finds what falls between them. It needs Node and jsdom, so CI runs it separately from the default suite. To replay a night:

      npm install --prefix /tmp/jsdom jsdom@26.1.0
      JSDOM_MODULE=/tmp/jsdom/node_modules/jsdom BOOTH_SEED=203 \\
        mix test --only whole_booth test/beatgrid_web/live/whole_booth_test.exs
  """
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.{GroupSessions, Playback, SetGroups, Sets}
  alias Beatgrid.GroupSessions.Session
  alias Beatgrid.Library.{Track, Tracks}

  @moduletag :whole_booth
  @moduletag timeout: :infinity
  @gestures 40
  # A breather is seconds long. Past this the set has stopped.
  @longest_silence_ms 12_000

  setup :isolate_library_root

  test "Auto continues when both records end before the next hint arrives", %{conn: conn} do
    :rand.seed(:exsss, {1, 0, 0})
    on_exit(&Playback.deactivate_quiet_mode/0)

    booth = conn |> open_booth(1) |> server("play_set", %{}) |> play(1_000)
    assert booth.heard["auto"]
    next = booth.heard["next"]
    assert next

    # PLAY B while A is still playing. B ends first and gives the floor
    # back to A, which runs out before the server can answer deck_started.
    booth =
      booth
      |> hand("cueAt", 59_500)
      |> hand("play", "idle")
      |> hand("cueAt", 59_800)
      |> play(1_000)
      |> play(1_000)

    assert booth.heard["on_air"] == next
    agree(booth, "both records ended")
  end

  first = String.to_integer(System.get_env("BOOTH_SEED", "1"))

  for seed <- first..(first + String.to_integer(System.get_env("BOOTH_SESSIONS", "1")) - 1) do
    test "browser and server agree through night #{seed}, and the set goes on", %{conn: conn} do
      :rand.seed(:exsss, {unquote(seed), 0, 0})
      on_exit(&Playback.deactivate_quiet_mode/0)

      conn
      |> open_booth(unquote(seed))
      |> server("play_set", %{})
      |> play(3_000)
      |> hands_on()
      |> hands_off()
    end
  end

  test "a browser refusing to play releases quiet mode until the DJ retries", %{conn: conn} do
    :rand.seed(:exsss, {1, 0, 0})
    on_exit(&Playback.deactivate_quiet_mode/0)

    booth =
      conn
      |> open_booth(1)
      |> hand("denyStart", true)
      |> server("play_set", %{})
      |> play(3_000)

    refute booth.heard["playing"]
    refute Playback.quiet_mode_active?()
    refute assigns(booth).playing?

    retried = booth |> hand("denyStart", false) |> hand("play", "active") |> play(1_000)
    assert retried.heard["playing"]
    assert Playback.quiet_mode_active?()
    assert assigns(retried).playing?
  end

  test "a record that fails over one hidden by the fader leaves no silence", %{conn: conn} do
    :rand.seed(:exsss, {1, 0, 0})
    on_exit(&Playback.deactivate_quiet_mode/0)

    booth =
      conn
      |> open_booth(1)
      |> hand("noCopies", nil)
      |> server("play_set", %{})
      |> play(3_000)
      |> hand("play", "idle")
      |> hand("fader", 100)
      |> play(500)

    assert booth.heard["active"] == "b"
    booth = booth |> hand("handsOff", nil) |> hand("breakOnAir", nil) |> play(5_000)

    assert booth.heard["longest_silence_ms"] < 1_000
    agree(booth, "the record on air failed")
  end

  test "a record that ends over one hidden by the fader is followed at once", %{conn: conn} do
    :rand.seed(:exsss, {1, 0, 0})
    on_exit(&Playback.deactivate_quiet_mode/0)

    booth =
      conn
      |> open_booth(1)
      |> server("play_set", %{})
      |> play(3_000)
      |> hand("play", "idle")
      |> hand("fader", 100)
      |> play(500)
      |> hand("cueAt", 59_500)
      |> hand("handsOff", nil)
      |> play(5_000)

    assert booth.heard["active"] == "a"
    # Three seconds are the breath marked between these two records.
    assert booth.heard["longest_silence_ms"] < 3_100
    agree(booth, "the record on air ended")
  end

  test "PLAY on the armed record, then no server: the set still knows what follows", %{conn: conn} do
    :rand.seed(:exsss, {1, 0, 0})
    on_exit(&Playback.deactivate_quiet_mode/0)

    booth =
      conn
      |> open_booth(1)
      |> server("play_set", %{})
      |> play(3_000)
      |> hand("play", "idle")
      |> cut()
      |> play(1_000)

    assert booth.heard["next"]
    assert booth.heard["follows"] == booth.heard["on_air"]
  end

  for auto <- [true, false], {gesture, value} <- [{"cueAt", 59_000}, {"breakOnAir", nil}] do
    test "after a record from outside the set, #{gesture}: the queue goes on only with Auto (#{auto})",
         %{conn: conn} do
      :rand.seed(:exsss, {1, 0, 0})
      on_exit(&Playback.deactivate_quiet_mode/0)

      booth = conn |> open_booth(1) |> hand("noCopies", nil) |> server("play_set", %{})
      booth = play(booth, 1_000)
      booth = if unquote(auto), do: booth, else: hand(booth, "click", "auto")
      assert booth.heard["auto"] == unquote(auto)
      next = booth.heard["next"]
      outside = hd(booth.tracks -- Enum.map(assigns(booth).entries, & &1.track.id))

      booth =
        booth
        |> server("load_deck", %{"deck" => idle(booth), "track_id" => outside})
        |> play(1_000)
        |> hand("key", "t")
        |> play(20_000)

      assert booth.heard["on_air"] == outside
      assert booth.heard["next"] == next

      booth = booth |> hand(unquote(gesture), unquote(value)) |> play(5_000)
      assert booth.heard["on_air"] == if(unquote(auto), do: next)
      agree(booth, "the record from outside is over")
    end
  end

  for {gesture, value} <- [{"cueAt", 59_000}, {"breakOnAir", nil}] do
    test "a record from outside after the last of the set, #{gesture}: Auto stops and says so",
         %{conn: conn} do
      :rand.seed(:exsss, {1, 0, 0})
      on_exit(&Playback.deactivate_quiet_mode/0)

      booth = conn |> open_booth(1) |> hand("noCopies", nil) |> server("play_set", %{})
      booth = booth |> play(1_000) |> hand("click", "loop")
      entries = assigns(booth).entries
      last = Track.playback_id(List.last(entries).track)
      outside = hd(booth.tracks -- Enum.map(entries, & &1.track.id))

      booth =
        booth
        |> server("load_deck", %{"deck" => idle(booth), "track_id" => last})
        |> play(1_000)
        |> hand("key", "t")
        |> play(20_000)

      assert {booth.heard["on_air"], booth.heard["next"]} == {last, nil}

      booth =
        booth
        |> server("load_deck", %{"deck" => idle(booth), "track_id" => outside})
        |> play(1_000)
        |> hand("cueAt", 59_000)
        |> hand("play", "idle")
        |> play(20_000)

      assert {booth.heard["on_air"], booth.heard["next"]} == {outside, nil}
      assert booth.heard["auto"]
      assert has_element?(booth.view, "#dj-next-empty", "já acabou")

      booth = booth |> hand(unquote(gesture), unquote(value)) |> play(15_000)
      refute booth.heard["playing"]
      assert booth.heard["auto"]
      assert has_element?(booth.view, "#dj-next-empty", "Sem próxima armada")
      agree(booth, "nothing follows the record from outside")
    end
  end

  defp open_booth(conn, seed) do
    tracks = for n <- 1..7, do: track(n)
    sets = for name <- ["S1", "S2"], do: set(name, tracks)
    queues = Enum.map([group_queue(sets) | sets], & &1.id)
    first = pick(queues)
    path = ~p"/discotecagem?set=#{first}"
    page = Path.join(System.tmp_dir!(), "whole-booth-#{System.unique_integer([:positive])}.html")
    File.write!(page, conn |> get(path) |> html_response(200))
    on_exit(fn -> File.rm(page) end)
    {:ok, view, _html} = live(conn, path)

    browser =
      Port.open({:spawn_executable, System.find_executable("node")}, [
        :binary,
        :exit_status,
        {:line, 8_000_000},
        args: [Path.expand("test/js/support/whole_booth.mjs"), page]
      ])

    %{
      conn: conn,
      view: view,
      browser: browser,
      heard: nil,
      set_id: first,
      sets: queues,
      tracks: Enum.map(tracks, & &1.id),
      lost: [],
      cut?: false,
      names: Map.new(tracks, &{&1.id, &1.tag_title}),
      seed: seed,
      log: []
    }
    |> hear()
    |> settle()
  end

  # A night of three blocks: the first set comes back at the end, so its records have two places.
  defp group_queue([first, second]) do
    {:ok, group} = SetGroups.create("Noite", :planner)
    for set <- [first, second, first], do: SetGroups.link(group.id, set.id, 30, :planner)
    {:ok, session} = GroupSessions.start(group.id, :booth)
    session
  end

  defp track(n) do
    cues = [
      %{"ms" => 1_000 * n, "type" => "intro", "source" => "manual", "label" => nil},
      %{"ms" => 40_000 + 2_000 * n, "type" => "outro", "source" => "manual", "label" => nil}
    ]

    insert(:track,
      status: :present,
      tag_title: "T#{n}",
      duration_ms: 60_000,
      bpm_detected: 100.0 + n,
      cue_points: if(:rand.uniform(3) == 1, do: [], else: cues)
    )
  end

  defp set(name, tracks) do
    {:ok, set} = Sets.create(name)

    chosen =
      tracks |> Enum.sort_by(fn _ -> :rand.uniform() end) |> Enum.take(3 + :rand.uniform(3))

    for track <- chosen, do: {:ok, _} = Sets.append(set, track)
    if :rand.uniform(2) == 1, do: Sets.connect_all(set)

    for track <- tl(chosen),
        :rand.uniform(4) == 1,
        do: {:ok, _} = Sets.set_breather(set, track, true)

    set
  end

  # ── the DJ ───────────────────────────────────────────────────────────────────

  defp hands_on(booth) do
    Enum.reduce(1..@gestures, booth, fn _, booth ->
      {name, act} = booth |> gestures() |> pick()
      booth |> act.() |> play(pick([200, 1_000, 3_000, 8_000, 20_000])) |> agree(name)
    end)
  end

  defp gestures(booth) do
    hand =
      for {name, value} <- hands() do
        {"#{name} #{value}", &hand(&1, name, value)}
      end

    wait = {"wait", & &1}

    hand ++
      [wait, wait, wait] ++ if(booth.view, do: at_the_server(booth), else: without_server(booth))
  end

  defp hands do
    [
      {"key", "t"},
      {"key", "t"},
      {"key", "x"},
      {"key", "w"},
      {"play", "active"},
      {"play", "idle"},
      {"seek", pick([10, 45])},
      {"seek", 56},
      {"seek", 58},
      {"fader", pick([0, 30, 50, 100])},
      {"fire", :rand.uniform(12)},
      {"jog", nil},
      {"breakOnAir", nil},
      {"breakIdle", nil}
    ]
  end

  defp without_server(booth) do
    back = {"back", &back/1}
    clicks = for event <- ["auto", "stop_all"], do: {event, &hand(&1, "click", event)}
    row = pick(booth.tracks)

    edit =
      {"another tab removes #{name(booth, row)}",
       &elsewhere(&1, fn -> remove(booth.set_id, row) end)}

    [back, back, back, back, edit | clicks]
  end

  defp at_the_server(booth) do
    assigns = assigns(booth)
    set_id = assigns.set && assigns.set.id
    id = pick(booth.tracks)
    row = if assigns.entries == [], do: id, else: Track.playback_id(pick(assigns.entries).track)
    idle = idle(booth)
    load = {"load_deck", %{"deck" => idle, "track_id" => id}}
    seat = %{"set_id" => set_id, "track_id" => row}

    events = [
      load,
      load,
      {"queue_add", %{"set_id" => set_id, "track_id" => id, "at" => "next"}},
      {"queue_move", Map.put(seat, "to", "#{:rand.uniform(4)}")},
      {"queue_remove", seat},
      {"eject_deck", %{"deck" => idle}},
      {"auto", %{}},
      {"auto", %{}},
      {"loop", %{}},
      {"play_set", %{}},
      {"stop_all", %{}},
      {"select_set", %{"set_id" => pick(booth.sets)}}
    ]

    for(
      {event, params} <- events,
      do: {"#{event} #{name(booth, params["track_id"])}", &gesture(&1, event, params)}
    ) ++
      [
        {"another tab removes #{name(booth, row)}",
         &elsewhere(&1, fn -> remove(set_id, row) end)},
        {"the exit of #{name(booth, id)} moves", &elsewhere(&1, fn -> move_exit(id) end)},
        {"the file of #{name(booth, id)} is lost", &lose(&1, id)},
        {"cut", &cut/1},
        {"cut", &cut/1},
        {"cut, remove the rest and return", &remove_rest/1},
        {"cut and back", &(&1 |> cut() |> play(500) |> back())}
      ]
  end

  defp gesture(booth, button, _params) when button in ["auto", "loop"],
    do: hand(booth, "click", button)

  defp gesture(booth, event, params), do: server(booth, event, params)

  defp idle(booth), do: if(booth.heard["active"] == "a", do: "b", else: "a")

  defp elsewhere(booth, act) do
    act.()
    booth
  end

  defp remove_rest(booth) do
    booth = cut(booth)

    if set = Sets.get(booth.set_id) do
      for %{track: track} <- Sets.entries(set),
          track.id != Session.recording_id(booth.heard["on_air"]) do
        :ok = Sets.remove(set, track)
      end
    end

    back(booth)
  end

  defp remove(nil, _id), do: :ok

  defp remove(set_id, id) do
    if set = Sets.get(set_id), do: Sets.remove(set, Tracks.get(Session.recording_id(id)))
  end

  defp move_exit(id),
    do: id |> Tracks.get() |> Tracks.add_marker(30_000 + 1000 * :rand.uniform(25), nil, "outro")

  # One at most: a set needs two records that open to go on.
  defp lose(%{lost: []} = booth, id), do: hand(%{booth | lost: [id]}, "lose", id)
  defp lose(booth, _id), do: booth

  # ── what must hold ───────────────────────────────────────────────────────────

  defp agree(booth, gesture) do
    booth = %{booth | log: [line(booth, gesture) | booth.log]}

    for {what, server, browser} <- facts(booth), server != browser do
      report(
        booth,
        "#{what}: the server has #{name(booth, server)}, the browser #{name(booth, browser)}"
      )
    end

    booth
  end

  # During a passage the news is still on its way.
  defp facts(%{heard: %{"passing" => true}}), do: []

  defp facts(%{view: nil, heard: %{"playing" => true} = heard}) do
    if heard["next"],
      do: [{"what the next one follows", heard["on_air"], heard["follows"]}],
      else: [{"unarmed reserve", nil, heard["reserve"]}]
  end

  defp facts(%{view: nil}), do: []

  defp facts(%{heard: %{"playing" => false}} = booth) do
    %{place: %{armed: armed}, playing?: playing?} = assigns(booth)
    # A dead process keeps its quiet claim for a minute, but never an extra hint.
    quiet = if booth.cut?, do: [], else: [{"quiet mode", Playback.quiet_mode_active?(), false}]

    [
      {"playing", playing?, false},
      {"next", armed && armed.delivery_id, booth.heard["next"]} | quiet
    ] ++ decks(booth)
  end

  defp facts(%{heard: heard} = booth) do
    %{place: place, auto?: auto?, playing?: playing?} = assigns(booth)

    [
      {"playing", playing?, true},
      {"on air", place.on_air, heard["on_air"]},
      {"next", place.armed && place.armed.delivery_id, heard["next"]},
      {"auto", auto?, heard["auto"]},
      {"loop", place.loop, heard["loop"]},
      {"quiet mode", Playback.quiet_mode_active?(), true}
    ] ++ decks(booth)
  end

  # The page names the record on each deck, and PLAY starts the one the browser holds.
  defp decks(%{heard: heard} = booth) do
    %{deck_a: a, deck_b: b} = assigns(booth)

    [
      {"deck A", a && Track.playback_id(a), heard["a"]},
      {"deck B", b && Track.playback_id(b), heard["b"]}
    ]
  end

  # Hands off, Auto and the loop on, something playing: the set must go on alone.
  defp hands_off(booth) do
    booth = if booth.view, do: booth, else: back(booth)
    set = assigns(booth).set
    booth = replenish(booth, set && Sets.get(set.id))
    booth = if assigns(booth).auto?, do: booth, else: hand(booth, "click", "auto")
    booth = if assigns(booth).place.loop, do: booth, else: hand(booth, "click", "loop")
    booth = play(booth, 30_000)
    booth = if booth.heard["playing"], do: booth, else: server(booth, "play_set", %{})
    booth = play(booth, 1_000)

    if can_go_on?(booth) do
      # The reserve only covers six passages, and none out of a record left running under the
      # one on air, which may take the floor back.
      if rem(booth.seed, 3) == 0 and booth.heard["sounding"] == 1,
        do: goes_on(cut(booth), 36, 3),
        else: goes_on(booth, 52, 4)
    end
  end

  defp replenish(booth, nil), do: booth

  defp replenish(booth, set) do
    open = Enum.map(assigns(booth).entries, & &1.track.id) -- booth.lost
    missing = max(2 - length(open), 0)
    additions = (booth.tracks -- booth.lost) -- open

    if missing > 0 do
      {:ok, _} = Sets.append_many(set, Enum.map(Enum.take(additions, missing), &Tracks.get/1))
      settle(booth)
    else
      booth
    end
  end

  # A set with one file left ends there.
  defp can_go_on?(booth) do
    %{place: place, entries: entries} = assigns(booth)

    open =
      for %{track: track} <- entries, track.id not in booth.lost, do: Track.playback_id(track)

    length(open) > 1 && place.armed && place.armed.delivery_id in open
  end

  defp goes_on(booth, ticks, minimum) do
    {on_air, booth} =
      Enum.map_reduce(1..ticks, hand(booth, "handsOff", nil), fn _, booth ->
        booth = booth |> play(5_000) |> agree("hands off")
        {booth.heard["on_air"], booth}
      end)

    on_air = on_air |> Enum.reject(&is_nil/1) |> Enum.dedup()
    silence = booth.heard["longest_silence_ms"]

    if length(on_air) < minimum,
      do: report(booth, "the set stopped: #{Enum.map_join(on_air, " ", &name(booth, &1))}")

    if silence > @longest_silence_ms, do: report(booth, "the room was silent for #{silence} ms")
  end

  defp report(booth, what) do
    flunk("""
    Seed #{booth.seed}: #{what}
    Last gestures:
      #{booth.log |> Enum.dedup() |> Enum.take(16) |> Enum.reverse() |> Enum.join("\n  ")}
    """)
  end

  defp line(%{heard: heard} = booth, gesture) do
    deck = &"#{&1}:#{name(booth, heard[&1])}"

    lost = if booth.lost != [], do: ", lost #{name(booth, hd(booth.lost))}"

    "#{gesture} → on air #{name(booth, heard["on_air"])}, #{deck.("a")} #{deck.("b")}, next #{name(booth, heard["next"])}#{lost}"
  end

  defp name(booth, key) do
    id = Session.recording_id(key)
    title = Map.get(booth.names, id, inspect(id))
    if id == key, do: title, else: title <> "--" <> String.slice(key, -4, 4)
  end

  # ── the socket ───────────────────────────────────────────────────────────────

  defp server(booth, event, params) do
    render_hook(booth.view, event, params)
    settle(booth)
  end

  defp hand(booth, gesture, value), do: booth |> tell(["do", gesture, value]) |> settle()

  defp play(booth, ms) when ms > 1_000, do: booth |> play(1_000) |> play(ms - 1_000)
  defp play(booth, ms), do: booth |> tell(["play", ms]) |> settle()

  defp cut(booth) do
    set = assigns(booth).set
    booth = tell(booth, ["do", "cut"])
    GenServer.stop(booth.view.pid)
    pushed()

    %{
      booth
      | view: nil,
        cut?: true,
        set_id: if(set, do: set.id, else: booth.set_id)
    }
  end

  defp back(booth) do
    {:ok, view, _html} = live(booth.conn, ~p"/discotecagem?set=#{booth.set_id}")
    %{booth | view: view} |> deliver(pushed()) |> tell(["do", "back"]) |> settle()
  end

  # Until neither side has anything to say.
  defp settle(%{view: nil} = booth), do: booth

  defp settle(booth) do
    # The reserve waits half a second of real time for the queue to rest: ask for it now.
    send(booth.view.pid, :plan_reserve)
    render_async(booth.view, 20_000)

    case pushed() do
      [] -> booth
      pushes -> booth |> deliver(pushes) |> settle()
    end
  end

  defp deliver(booth, pushes),
    do:
      Enum.reduce(pushes, booth, fn {name, payload}, booth ->
        tell(booth, ["server", name, payload])
      end)

  defp pushed(pushes \\ []) do
    receive do
      {ref, {:push_event, name, payload}} when is_reference(ref) ->
        pushed([{name, payload} | pushes])
    after
      0 -> Enum.reverse(pushes)
    end
  end

  defp tell(booth, command) do
    Port.command(booth.browser, [Jason.encode!(command), "\n"])
    hear(booth)
  end

  defp hear(%{browser: browser} = booth) do
    receive do
      {^browser, {:data, {:eol, line}}} ->
        %{"pushes" => pushes, "heard" => heard, "errors" => errors} = Jason.decode!(line)
        booth = %{booth | heard: heard}
        if errors != [], do: report(booth, "the browser raised #{Enum.join(errors, "\n")}")

        if booth.view,
          do: for([name, payload] <- pushes, do: render_hook(booth.view, name, payload))

        booth

      {^browser, {:exit_status, status}} ->
        flunk("the browser left with status #{status}")
    after
      60_000 -> flunk("the browser is silent")
    end
  end

  defp assigns(booth), do: :sys.get_state(booth.view.pid).socket.assigns
  defp pick(list), do: Enum.at(list, :rand.uniform(length(list)) - 1)
end
