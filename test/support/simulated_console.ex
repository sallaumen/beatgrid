defmodule Beatgrid.SimulatedConsole do
  @moduledoc """
  The browser's half of the booth, without audio: it holds two decks, reports what
  they do and obeys what the server pushes, as `assets/js/dj/console.js` and the
  engine do. It never does what the real one refuses, such as loading over the deck
  on air. `Beatgrid.BoothSessionsTest` plays random sessions with it.
  """
  import Phoenix.LiveViewTest, only: [render: 1, render_hook: 3]

  alias Beatgrid.GroupSessions.Session
  alias Beatgrid.Library.Track

  @type t :: %__MODULE__{}

  # `active` is the deck that owns the set, `last` the record it last put on air, `hint`
  # what is armed on the other one, `broken` the files that do not open, and `ejected`
  # the record on air when the DJ emptied the other deck, choosing to arm nothing.
  defstruct view: nil,
            set: nil,
            decks: %{"a" => nil, "b" => nil},
            active: nil,
            playing?: false,
            last: nil,
            hint: nil,
            auto?: true,
            loop?: true,
            broken: MapSet.new(),
            ejected: nil

  def other("a"), do: "b"
  def other("b"), do: "a"

  def on_air(console), do: console.active && console.decks[console.active]
  def idle(console), do: other(console.active || "b")

  @doc "A broken file stays broken in every place of the queue that names it."
  def opens?(console, record), do: Session.recording_id(record) not in console.broken

  @doc "Reports `event`, then obeys everything the server answered."
  def report(console, event, params) do
    console |> tell(event, params) |> settle()
  end

  @doc "Obeys what the server has pushed since."
  def settle(console) do
    render(console.view)

    receive do
      {_ref, {:push_event, event, payload}} -> console |> obey(event, payload) |> settle()
    after
      0 -> console
    end
  end

  @doc "AUTO or the DJ passes into the armed record."
  def fire(console, origin), do: console |> start_passage(origin) |> settle()

  @doc "The DJ takes the passage back while the outgoing deck still sounds."
  def fire_and_cancel(%{hint: nil} = console), do: console

  def fire_and_cancel(%{active: deck} = console) do
    record = on_air(console)

    %{start_passage(console, "window") | active: deck, last: record}
    |> report("transition_cancelled", %{"track_id" => record, "deck" => deck})
  end

  # What the server answers waits for `settle/1`: the outgoing deck is still busy.
  defp start_passage(%{hint: nil} = console, _origin), do: console

  defp start_passage(%{hint: hint} = console, origin) do
    tell(%{console | active: hint.deck, last: hint.track, hint: nil}, "transition_started", %{
      "from_track_id" => on_air(console),
      "to_track_id" => hint.track,
      "deck" => hint.deck,
      "origin" => origin,
      "postponed" => false,
      "at_ms" => 120_000,
      "set_id" => hint.set
    })
  end

  def toggle_auto(console) do
    on = not console.auto?
    report(%{console | auto?: on}, "set_auto", %{"on" => on})
  end

  def toggle_loop(console) do
    on = not console.loop?
    report(%{console | loop?: on}, "set_loop", %{"on" => on})
  end

  def pause(console), do: report(%{console | playing?: false}, "console_idle", %{})

  @doc "The record on air reaches its end: a cut into the armed one, or silence."
  def run_out(%{hint: hint, auto?: auto?} = console) when is_nil(hint) or not auto? do
    ended = on_air(console)

    report(%{console | playing?: false, last: nil, hint: nil}, "track_ended", %{
      "track_id" => ended
    })
  end

  def run_out(console), do: fire(console, "ended")

  @doc "PLAY on a deck that holds a record, while nothing plays."
  def play(console) do
    deck = Enum.find([console.active, "a", "b"], &(&1 && console.decks[&1]))

    if deck && opens?(console, console.decks[deck]),
      do: start(console, deck, console.decks[deck]),
      else: console
  end

  @doc "PLAY on the other deck while one sounds: it takes the floor."
  def take_over(console) do
    deck = idle(console)
    record = console.decks[deck]
    if record && opens?(console, record), do: start(console, deck, record), else: console
  end

  @doc "The file on this deck stops opening."
  def break(console, deck) do
    record = console.decks[deck]
    was_playing? = console.playing? and deck == console.active
    console = %{console | broken: MapSet.put(console.broken, Session.recording_id(record))}
    console = if was_playing?, do: %{console | playing?: false}, else: console

    report(console, "deck_error", %{
      "deck" => deck,
      "track_id" => record,
      "was_playing" => was_playing?
    })
  end

  @doc "The socket came back on a new process, and the audio never stopped."
  def reconnect(console, view) do
    playing = if console.playing?, do: console.active
    paused = if is_nil(playing) and resumable?(console), do: console.active

    report(%{console | view: view}, "console_resync", %{
      "room_available" => true,
      "deck" => playing,
      "decks" => console.decks,
      "paused_deck" => paused,
      "playing_track_id" => playing && on_air(console),
      "manual_hint" => (playing || paused) && by_hand(console.hint),
      "has_hint" => console.hint != nil,
      "armed" => armed(console.hint),
      "auto" => console.auto?,
      "loop" => console.loop?,
      "set_id" => console.set,
      "played" => []
    })
  end

  defp resumable?(console), do: console.last != nil and on_air(console) == console.last

  defp armed(nil), do: nil
  defp armed(hint), do: %{"source_track_id" => hint.source, "planned_track_id" => hint.planned}

  # Only a record the DJ loaded over the planned one.
  defp by_hand(nil), do: nil
  defp by_hand(%{track: record, planned: record}), do: nil

  defp by_hand(hint) do
    Map.merge(armed(hint), %{"deck" => hint.deck, "track_id" => hint.track, "set_id" => hint.set})
  end

  defp tell(console, event, params) do
    render_hook(console.view, event, params)
    console
  end

  # A record armed on the deck that starts is used up.
  defp start(console, deck, record) do
    hint = if console.hint && console.hint.deck != deck, do: console.hint

    %{console | active: deck, playing?: true, last: record, hint: hint}
    |> hold(deck, record)
    |> report("deck_started", %{"deck" => deck, "track_id" => record})
  end

  defp hold(console, deck, record), do: put_in(console.decks[deck], record)

  # ── what the server asks for ─────────────────────────────────────────────────

  defp obey(console, "dj_set", %{id: id}), do: %{console | set: id}
  defp obey(console, "dj_hint_clear", _payload), do: %{console | hint: nil}

  defp obey(console, "dj_stop", _payload),
    do: %{console | playing?: false, active: nil, last: nil, hint: nil}

  defp obey(console, "dj_hint", %{source_track_id: source} = payload) do
    # A hint for a record that is no longer on air came too late.
    if source && console.active && on_air(console) != source,
      do: console,
      else: arm(console, idle(console), payload)
  end

  defp obey(%{set: set} = console, "dj_load", %{autoplay: true, set_id: other_set})
       when other_set != set,
       do: console

  # The engine announces the start before it knows whether the file opens.
  defp obey(console, "dj_load", %{autoplay: true, deck: deck, track: %{id: record}}) do
    console = start(console, deck, record)
    if opens?(console, record), do: console, else: break(console, deck)
  end

  defp obey(%{playing?: true, active: deck} = console, event, %{deck: deck})
       when event in ["dj_load", "dj_eject"],
       do: console

  defp obey(console, "dj_load", %{deck: deck, track: %{id: record}}) do
    armed? = console.hint != nil and console.hint.deck == deck
    hint = if armed?, do: %{console.hint | track: record}, else: console.hint
    last = if console.active == deck and record != console.last, do: nil, else: console.last

    hold(%{console | hint: hint, last: last}, deck, record)
    |> report("deck_loaded", %{
      "deck" => deck,
      "track_id" => record,
      "replaced_hint_id" => if(armed?, do: console.hint.track)
    })
  end

  defp obey(console, "dj_eject", %{deck: deck}) do
    last = if console.active == deck, do: nil, else: console.last
    console = hold(%{console | last: last, ejected: on_air(console)}, deck, nil)
    report(console, "deck_ejected", %{"deck" => deck})
  end

  defp obey(console, _event, _payload), do: console

  defp arm(console, deck, %{track: %{id: record}} = payload) do
    hint = %{
      deck: deck,
      track: record,
      planned: payload.planned_track_id,
      source: payload.source_track_id,
      set: payload.set_id
    }

    console =
      hold(%{console | hint: hint, ejected: nil}, deck, record)
      |> report("hint_armed", %{"deck" => deck, "track_id" => record})

    # A file that does not open says so as soon as it is prepared.
    if console.hint == hint and not opens?(console, record),
      do: break(console, deck),
      else: console
  end

  @doc "What the server believes, in this module's words."
  def server(view) do
    assigns = :sys.get_state(view.pid).socket.assigns
    hint = assigns.place.armed

    %{
      decks: %{"a" => key(assigns.deck_a), "b" => key(assigns.deck_b)},
      active: assigns.active_deck,
      playing?: assigns.playing?,
      on_air: assigns.place.on_air,
      queue: Enum.map(assigns.entries, &key(&1.track)),
      auto?: assigns.auto?,
      loop?: assigns.place.loop,
      undo: assigns.queue_undo && assigns.queue_undo.token,
      hint:
        hint &&
          %{track: key(hint.track), planned: hint.planned_track_id, source: hint.source_track_id}
    }
  end

  defp key(nil), do: nil
  defp key(track), do: Track.playback_id(track)
end
