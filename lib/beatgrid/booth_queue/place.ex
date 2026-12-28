defmodule Beatgrid.BoothQueue.Place do
  @moduledoc """
  Where the record on air stands in the booth's queue, what plays after it, and
  which record the browser was told to hold next.

  The queue changes under a set that is playing: a record moves, loses its seat
  while it sounds, takes the floor back when the DJ cancels a passage, or fails to
  load. This value holds the few facts needed to go on from the right place, and
  every change to them. It knows no deck and no screen: callers pass the queue's
  current entries and the outgoing record as it is now, so timing follows cues
  edited since either was loaded.

  Records are named by `Beatgrid.Library.Track.playback_id/1`.
  """

  import Beatgrid.Library.Track, only: [playback_id: 1]

  alias Beatgrid.Library.Track
  alias Beatgrid.Sets

  @type key :: String.t()
  @typedoc "How a record came to the floor: it starts there, or it had it already."
  @type link :: :starts | :resumes

  @typedoc """
  The record the browser holds for the next passage: the hint from `Beatgrid.Sets`
  and how to tell it apart. `planned_track_id` is what the queue asked for and
  `delivery_id` what is there, since the DJ may load another record over it. `deck`
  is where the browser put it, nil until it says so.
  """
  @type armed :: %{
          required(:track) => Track.t(),
          required(:transition) => map() | nil,
          required(:planned_track_id) => key(),
          required(:delivery_id) => key(),
          required(:source_track_id) => key() | nil,
          required(:set_id) => String.t() | nil,
          required(:deck) => String.t() | nil,
          optional(atom()) => term()
        }

  @type t :: %__MODULE__{
          on_air: key() | nil,
          order: [key()],
          last: key() | nil,
          unseated: %{key() => [key()]},
          failed: MapSet.t(key()),
          loop: boolean(),
          armed: armed() | nil
        }

  # `last` is the last record on the floor, kept through a silence: the queue goes on from
  # there. `unseated` says where each record without a seat stands, as the ones behind it
  # from the nearest backwards. One that lost its seat comes first in its own list. One from
  # outside the queue is not there.
  defstruct on_air: nil,
            order: [],
            last: nil,
            unseated: %{},
            failed: MapSet.new(),
            loop: true,
            armed: nil

  @doc "Another queue was chosen. `predecessors` seats the record already on air, if any."
  @spec choose(t(), [Sets.entry()], [key()] | nil) :: t()
  def choose(place, entries, predecessors \\ nil) do
    unseated = if predecessors, do: %{place.on_air => [place.on_air | predecessors]}, else: %{}
    %{place | order: order(entries), last: place.on_air, unseated: unseated}
  end

  @doc "The seat a queue starts from: the first record still in the library."
  @spec opener([Sets.entry()]) :: Sets.entry()
  def opener([first | _] = entries),
    do: Enum.find(entries, first, &(&1.track.status == :present))

  @doc """
  The queue starts from its `opener/1`. The browser starts over, with nothing armed, and a
  record that failed before gets another chance.
  """
  @spec open(t(), [Sets.entry()]) :: t()
  def open(place, entries) do
    on_air = playback_id(opener(entries).track)
    spent(%{place | order: order(entries), on_air: on_air, last: on_air, failed: MapSet.new()})
  end

  @doc "The same queue in a new order."
  @spec edited(t(), [Sets.entry()], key() | nil) :: t()
  def edited(place, entries, requested \\ nil) do
    order = order(entries)

    left =
      for {key, index} <- Enum.with_index(place.order),
          key not in order,
          into: %{},
          do: {key, place.order |> Enum.take(index + 1) |> Enum.reverse()}

    unseated =
      place.unseated
      |> Map.merge(left)
      |> Map.drop(order)
      |> Map.replace_lazy(place.last, &behind(&1, place.order, order, requested))

    %{place | order: order, unseated: unseated}
  end

  # What a record without a seat goes on after, once the queue changed. A record moved or
  # asked for again is still to come. One whose seat went to another recording of the same
  # song, by a swap in the set editor or its copy in Duplicatas, leaves that seat played.
  defp behind(keys, before, order, requested) do
    {gone, heir} = swap(before, order)
    moved = before != order && Enum.find(keys, &moved?(&1, before, order))

    keys
    |> Enum.flat_map(&if(&1 == gone, do: [heir, &1], else: [&1]))
    |> Enum.reject(&(&1 in [moved, requested]))
  end

  defp moved?(key, before, order),
    do: key in before and key in order and List.delete(before, key) == List.delete(order, key)

  # Only that seat changed: in a queue written again, whatever stands there is still to come.
  defp swap(before, order) do
    case Enum.reject(Enum.zip(before, order), fn {old, new} -> old == new end) do
      [pair] when length(before) == length(order) -> pair
      _ -> {nil, nil}
    end
  end

  @doc """
  The records before the one on air. A former predecessor requested as Próxima now
  belongs ahead of it: keeping its old place would skip it on the next edit.
  """
  @spec predecessors(t(), key() | nil) :: [key()] | nil
  def predecessors(place, requested \\ nil)
  def predecessors(%{on_air: nil}, _requested), do: nil

  def predecessors(place, requested) do
    before = before(place)
    if requested && before, do: List.delete(before, requested), else: before
  end

  defp before(place) do
    case Enum.split_while(place.order, &(&1 != place.last)) do
      {_, []} -> place.unseated[place.last]
      {before, _} -> Enum.reverse(before)
    end
  end

  @doc """
  A record reached the floor. One without a seat takes no turn: the queue goes on after it
  from where it stood. That place is the record's own, so it still holds when the DJ gives
  the floor back.
  """
  @spec start(t(), key(), link()) :: t()
  def start(place, key, link) do
    seated? = key in place.order or (link == :resumes and is_map_key(place.unseated, key))
    unseated = if seated?, do: place.unseated, else: Map.put(place.unseated, key, stood(place))
    %{place | on_air: key, last: key, unseated: unseated}
  end

  @doc "Whether the record on air came from outside the queue."
  @spec outside?(t()) :: boolean()
  def outside?(%{on_air: key} = place),
    do: key not in place.order and key not in Map.get(place.unseated, key, [])

  defp stood(place) do
    before = before(place) || []
    if place.last in place.order, do: [place.last | before], else: before
  end

  @doc """
  A new process does not know where a record without a seat stood. The browser still
  holds the next one, `armed` from that place.
  """
  @spec recall(t(), key(), key()) :: t()
  def recall(place, key, armed) do
    if armed in place.order and key not in place.order do
      before = place.order |> Enum.take_while(&(&1 != armed)) |> Enum.reverse()
      put_in(place.unseated[key], before)
    else
      place
    end
  end

  @doc "A new process: the queue stands at the last of its records that the browser played."
  @spec stand_after(t(), Enumerable.t(key())) :: t()
  def stand_after(place, played),
    do: %{place | last: place.last || Enum.find(Enum.reverse(place.order), &(&1 in played))}

  @doc "The booth went quiet, or the paused record left its deck. The queue keeps its place."
  @spec silent(t()) :: t()
  def silent(place), do: spent(%{place | on_air: nil})

  @doc "A record could not be played. It is skipped until a passage goes through."
  @spec failed(t(), key()) :: t()
  def failed(place, key), do: update_in(place.failed, &MapSet.put(&1, key))

  @doc "A passage went through, so every record gets another chance."
  @spec passed(t()) :: t()
  def passed(place), do: %{place | failed: MapSet.new()}

  @doc "What plays after the record on air."
  @spec next(t(), [Sets.entry()], Track.t() | nil) :: map() | nil
  def next(_place, _entries, nil), do: nil

  def next(place, entries, outgoing),
    do: Sets.live_hint(playable(entries, place), outgoing, before(place), loop: place.loop)

  # A record out of the library keeps its seat and never reaches the floor by itself: the DJ
  # took it out. The one on air still marks where the queue stands.
  defp playable(entries, place) do
    Enum.filter(entries, fn %{track: track} ->
      track.status == :present or playback_id(track) == place.on_air
    end)
  end

  @doc """
  The passages that follow the record on air if nobody touches the booth, at most
  `count`. Each hint names the record it leaves in `:source_track_id`.
  """
  @spec ahead(t(), [Sets.entry()], Track.t() | nil, non_neg_integer()) :: [map()]
  def ahead(_place, _entries, _outgoing, 0), do: []

  def ahead(%{on_air: source} = place, entries, outgoing, count) do
    case next(place, entries, outgoing) do
      nil ->
        []

      %{track: track} = hint ->
        arrived = start(place, playback_id(track), :starts)
        hint = Map.put(hint, :source_track_id, source)
        [hint | ahead(arrived, entries, track, count - 1)]
    end
  end

  @doc """
  What the booth can play alone if nobody answers it: the armed record and the ones
  after it, at most `count`, each ready to be sent.
  """
  @spec reserve(t(), [Sets.entry()], pos_integer()) :: [armed()]
  def reserve(%{armed: nil}, _entries, _count), do: []

  def reserve(%{armed: %{delivery_id: key} = armed} = place, entries, count) do
    following = place |> start(key, :starts) |> ahead(entries, armed.track, count - 1)
    [armed | Enum.map(following, &identify(&1, &1.source_track_id, armed.set_id))]
  end

  @doc """
  What plays instead of `key`, which could not be played. Neither a record that
  already failed or left the library, nor the one on air: the loop would arm it over
  itself, or bounce between broken files forever.
  """
  @spec instead_of(t(), key(), [Sets.entry()], Track.t() | nil) :: map() | nil
  def instead_of(place, key, entries, outgoing) do
    if key == place.on_air and key not in place.order,
      do: next(place, entries, outgoing),
      else: skip(place, key, entries, outgoing)
  end

  defp skip(place, key, entries, outgoing) do
    left =
      Enum.reject(entries, fn %{track: track} ->
        id = playback_id(track)
        id != key and (id in place.failed or track.status != :present)
      end)

    hint = Sets.hint_after(left, key, outgoing, loop: place.loop)
    if hint && playback_id(hint.track) != place.on_air, do: hint
  end

  @doc """
  Arms `hint`, or nothing, and says what the browser must hear: `:keep` when it
  already holds this record, leaving the same way, for the same passage.

  A record the DJ loaded over the planned one stays while the passage is the same, or
  when the planned one left the queue. `choice` is that record; it is the one armed here,
  except after a reconnect, when only the browser knows it.
  """
  @spec arm(t(), map() | nil, [Sets.entry()], String.t() | nil, choice :: map() | nil) ::
          {:keep | :arm | :clear, t()}
  def arm(place, hint, entries, set_id, choice)

  def arm(%{armed: nil} = place, nil, _entries, _set_id, _choice), do: {:keep, place}
  def arm(place, nil, _entries, _set_id, _choice), do: {:clear, spent(place)}

  def arm(%{armed: held} = place, hint, entries, set_id, choice) do
    hint = hint |> identify(place.on_air, set_id) |> keep_choice(choice, entries)

    if same?(held, hint),
      do: {:keep, %{place | armed: %{hint | deck: held.deck}}},
      else: {:arm, %{place | armed: hint}}
  end

  @doc "The browser used what it held, or lost it: arming the same record again must be said again."
  @spec spent(t()) :: t()
  def spent(place), do: %{place | armed: nil}

  @doc "The DJ loaded `track` on `deck` over the armed record."
  @spec substitute(t(), Track.t(), String.t()) :: t()
  def substitute(place, track, deck),
    do: %{place | armed: %{replace(place.armed, track) | deck: deck}}

  @doc "The browser says which deck holds the armed record."
  @spec held_on(t(), String.t()) :: t()
  def held_on(place, deck), do: put_in(place.armed.deck, deck)

  defp identify(hint, source, set_id) do
    planned = playback_id(hint.track)

    Map.merge(hint, %{
      planned_track_id: planned,
      delivery_id: planned,
      source_track_id: source,
      set_id: set_id,
      deck: nil
    })
  end

  defp keep_choice(hint, %{delivery_id: actual, planned_track_id: planned} = choice, entries)
       when actual != planned do
    same_place? =
      choice.source_track_id == hint.source_track_id and choice.set_id == hint.set_id

    waiting? =
      Enum.any?(entries, &(playback_id(&1.track) == planned and &1.track.status == :present))

    if same_place? and (hint.planned_track_id == planned or not waiting?),
      do: replace(hint, choice.track),
      else: hint
  end

  defp keep_choice(hint, _nothing_chosen, _entries), do: hint

  # The exit stays the planned one. The entry is where the DJ left the record.
  defp replace(hint, track) do
    transition =
      hint.transition &&
        Map.merge(hint.transition, %{
          "to_ms" => nil,
          "alternative_type" => nil,
          "reason" => "O DJ substituiu a faixa que estava armada.",
          "timing_reason" =>
            "A saída segue o ponto armado. A substituta entra da posição escolhida no deck."
        })

    %{hint | track: track, delivery_id: playback_id(track), transition: transition}
  end

  defp same?(%{delivery_id: id, transition: transition} = held, hint),
    do:
      id == hint.delivery_id and transition == hint.transition and passage(held) == passage(hint)

  defp same?(nil, _hint), do: false

  defp passage(hint), do: Map.take(hint, [:planned_track_id, :source_track_id, :set_id])

  defp order(entries), do: Enum.map(entries, &playback_id(&1.track))
end
