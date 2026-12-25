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
  @typedoc "How a record came to the floor: after `key`, or taking it back from `key`."
  @type link :: {:from, key() | nil} | {:back_from, key() | nil}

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
          predecessors: [key()] | nil,
          unseated: %{key() => [key()]},
          failed: MapSet.t(key()),
          loop: boolean(),
          armed: armed() | nil
        }

  # `predecessors` runs from the nearest record backwards and is nil when the record
  # on air never had a seat. `unseated` keeps the same list for each record that
  # lost its seat, since it can still reach the floor.
  defstruct on_air: nil,
            order: [],
            predecessors: nil,
            unseated: %{},
            failed: MapSet.new(),
            loop: true,
            armed: nil

  @doc "Another queue was chosen. `predecessors` seats the record already on air, if any."
  @spec choose(t(), [Sets.entry()], [key()] | nil) :: t()
  def choose(place, entries, predecessors \\ nil) do
    unseated = if predecessors, do: %{place.on_air => predecessors}, else: %{}
    %{place | order: order(entries), predecessors: predecessors, unseated: unseated}
  end

  @doc "The seat a queue starts from: the first record still in the library."
  @spec opener([Sets.entry()]) :: Sets.entry()
  def opener([first | _] = entries),
    do: Enum.find(entries, first, &(&1.track.status == :present))

  @doc "The queue starts from its `opener/1`. The browser starts over, with nothing armed."
  @spec open(t(), [Sets.entry()]) :: t()
  def open(place, entries) do
    on_air = playback_id(opener(entries).track)
    spent(%{place | order: order(entries), on_air: on_air, predecessors: nil})
  end

  @doc "The same queue in a new order."
  @spec edited(t(), [Sets.entry()], key() | nil) :: t()
  def edited(place, entries, requested \\ nil) do
    order = order(entries)

    left =
      for {key, index} <- Enum.with_index(place.order), key not in order, into: %{} do
        before = place.order |> Enum.take(index) |> Enum.reverse()

        {key,
         if(key == place.on_air, do: heir(place.order, order, index) ++ before, else: before)}
      end

    %{
      place
      | order: order,
        predecessors:
          cond do
            before = left[place.on_air] -> List.delete(before, requested)
            place.on_air -> predecessors(place, requested)
            true -> place.predecessors
          end,
        unseated: place.unseated |> Map.merge(left) |> Map.drop(order)
    }
  end

  # The seat of the record on air went to another recording of the same song: a swap in the
  # set editor, or its copy in Duplicatas. That seat has played. Only that seat changed: in a
  # queue written again, whatever stands there is still to come.
  defp heir(before, order, index) do
    heir = Enum.at(order, index)
    if heir && List.replace_at(before, index, heir) == order, do: [heir], else: []
  end

  @doc """
  The records before the one on air. A former predecessor requested as Próxima now
  belongs ahead of it: keeping its old place would skip it on the next edit.
  """
  @spec predecessors(t(), key() | nil) :: [key()] | nil
  def predecessors(place, requested \\ nil)
  def predecessors(%{on_air: nil}, _requested), do: nil

  def predecessors(place, requested) do
    before =
      case Enum.split_while(place.order, &(&1 != place.on_air)) do
        {_, []} -> place.predecessors
        {before, _} -> Enum.reverse(before)
      end

    if requested && before, do: List.delete(before, requested), else: before
  end

  @doc """
  A record reached the floor. One that lost its seat goes on from where it stood
  only when this start is part of the set: it follows its predecessor, or takes the
  floor back from its successor. Removed earlier and loaded by hand, it stays outside.
  """
  @spec start(t(), key(), link(), [Sets.entry()], Track.t() | nil) :: t()
  def start(place, key, link, entries, outgoing) do
    place = %{place | on_air: key, predecessors: nil}

    if key in place.order do
      place
    else
      resumed = %{place | predecessors: place.unseated[key]}

      if resumed.predecessors && follows?(resumed, link, entries, outgoing),
        do: resumed,
        else: place
    end
  end

  defp follows?(_place, {_direction, nil}, _entries, _outgoing), do: false

  defp follows?(place, {:from, neighbour}, _entries, _outgoing),
    do: List.first(place.predecessors) == neighbour

  defp follows?(place, {:back_from, neighbour}, entries, outgoing) do
    hint = next(place, entries, outgoing)
    hint != nil and playback_id(hint.track) == neighbour
  end

  @doc """
  A new process does not know where a record without a seat stood. The browser still
  holds the next one, `armed` from that place.
  """
  @spec recall(t(), key(), key()) :: {:ok, t()} | :unknown
  def recall(place, key, armed) do
    if armed in place.order and key not in place.order do
      before = place.order |> Enum.take_while(&(&1 != armed)) |> Enum.reverse()
      {:ok, put_in(place.unseated[key], before)}
    else
      :unknown
    end
  end

  @doc "The booth went quiet. The record may still be resumed, so its place is kept."
  @spec silent(t()) :: t()
  def silent(place), do: spent(%{place | on_air: nil})

  @doc "The paused record left its deck: nothing can resume it."
  @spec vacate(t()) :: t()
  def vacate(place), do: spent(%{place | on_air: nil, predecessors: nil})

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
    do: Sets.live_hint(playable(entries, place), outgoing, place.predecessors, loop: place.loop)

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
        arrived = start(place, playback_id(track), {:from, source}, entries, outgoing)
        hint = Map.put(hint, :source_track_id, source)
        [hint | ahead(arrived, entries, track, count - 1)]
    end
  end

  @doc """
  What the booth can play alone if nobody answers it: the armed record and the ones
  after it, at most `count`, each ready to be sent. A record from outside the queue
  takes no turn, so the planned one follows it.
  """
  @spec reserve(t(), [Sets.entry()], pos_integer()) :: [armed()]
  def reserve(%{armed: nil}, _entries, _count), do: []

  def reserve(%{armed: %{delivery_id: key} = armed} = place, entries, count) do
    predecessors =
      if key not in place.order, do: [place.on_air | place.predecessors || []]

    arrived = %{place | on_air: key, predecessors: predecessors}
    following = ahead(arrived, entries, armed.track, count - 1)
    [armed | Enum.map(following, &identify(&1, &1.source_track_id, armed.set_id))]
  end

  @doc """
  What plays instead of `key`, which could not be played. Neither a record that
  already failed or left the library, nor the one on air: the loop would arm it over
  itself, or bounce between broken files forever.
  """
  @spec instead_of(t(), key(), [Sets.entry()], Track.t() | nil) :: map() | nil
  def instead_of(place, key, entries, outgoing) do
    if key == place.on_air and is_list(place.predecessors) and key not in place.order,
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
