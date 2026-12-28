defmodule Beatgrid.BoothQueue do
  @moduledoc "Route booth edits to exactly one owner. Individual sets retain their existing editing contract."
  alias Beatgrid.{GroupSessions, Sets}
  alias Beatgrid.GroupSessions.{Session, SessionQuery}
  alias Beatgrid.Library.{Track, Tracks}
  alias Beatgrid.Sets.{RecSet, RecSetQuery}

  def get(id), do: Sets.get(id) || GroupSessions.get(id)

  @doc """
  Runs `take_out`, which removes a record from the library, and tells every booth whose
  queue holds it. A booth with that record armed would otherwise put it on the floor, or
  go silent when its file is gone.
  """
  @spec record_leaves(Track.t(), (-> result)) :: result
        when result: {:ok, term()} | {:error, term()}
  def record_leaves(%Track{id: id}, take_out) do
    # Read first: a deleted track takes its seats along.
    queues =
      Enum.map(RecSetQuery.rows_for_track(id), & &1.rec_set_id) ++
        Enum.map(SessionQuery.holding(id), & &1.id)

    result = take_out.()
    if match?({:ok, _}, result), do: Enum.each(queues, &Sets.broadcast_set_changed/1)
    result
  end

  @doc "Carry the currently sounding opener into a private queue without restarting its audio."
  def handoff(%Session{}, [%{track: %{id: id} = first} | _], %{id: id}),
    do: [Track.playback_id(first)]

  def handoff(%Session{}, _, _), do: []
  def handoff(%RecSet{}, _, _), do: nil

  @doc "A library load takes the next matching occurrence. A load from the queue is already exact."
  def load_key(entries, pointer, id) do
    matches = Enum.filter(entries, &(&1.track.id == id))

    position =
      Enum.find_value(entries, 0, &(Track.playback_id(&1.track) == pointer && &1.position))

    case Enum.find(matches, List.first(matches), &(&1.position > position)) do
      nil -> id
      entry -> Track.playback_id(entry.track)
    end
  end

  def track(key) when is_binary(key) do
    with id <- Session.recording_id(key),
         {:ok, _} <- Ecto.UUID.cast(id),
         %Track{} = track <- Tracks.get_with_song(id) do
      Session.tag(track, key)
    else
      _ -> nil
    end
  end

  def track(_), do: nil

  def entries(%Session{} = session), do: GroupSessions.entries(session)
  def entries(%RecSet{} = set), do: Sets.entries(set)

  def profile(%Session{fx_profile: value}), do: value
  def profile(%RecSet{} = set), do: Sets.fx_profile(set)
  def save_profile(%Session{} = s, value, :booth), do: GroupSessions.profile(s, value, :booth)
  def save_profile(%RecSet{} = s, value, :booth), do: Sets.set_fx_profile(s, value, :booth)

  def move(queue, key, to, order \\ :unchecked, origin)

  def move(%Session{} = s, key, to, order, :booth),
    do: GroupSessions.move(s, key, to, order, :booth)

  def move(%RecSet{} = s, key, to, order, :booth), do: Sets.move_to_position(s, key, to, order)

  def remove(queue, track, order \\ :unchecked, origin)

  def remove(%Session{} = s, track, order, :booth),
    do: GroupSessions.remove(s, track, order, :booth)

  def remove(%RecSet{} = s, track, order, :booth), do: Sets.remove_for_undo(s, track, order)

  def restore(%Session{} = s, seat, order, :booth),
    do: GroupSessions.restore(s, seat, order, :booth)

  def restore(%RecSet{} = s, seat, order, :booth), do: Sets.restore(s, [seat], order)

  def replace(%Session{} = s, old, new, position, :booth),
    do: GroupSessions.replace(s, old, new, position, :booth)

  def replace(%RecSet{} = s, old, new, position, :booth), do: Sets.replace(s, old, new, position)

  def add(%Session{} = s, track, place, pointer, predecessors, :booth),
    do: GroupSessions.add(s, track, place, pointer, predecessors, :booth)

  def add(%RecSet{} = set, track, {:next, order}, pointer, predecessors, :booth) do
    with {:ok, %{seat: seat}} <- Sets.play_next(set, track, pointer, predecessors, order),
         do: {:ok, track, seat}
  end

  def add(%RecSet{} = set, track, place, pointer, predecessors, :booth) do
    result =
      case place do
        :end -> Sets.append(set, track)
        :next -> Sets.play_next(set, track, pointer, predecessors)
        position -> Sets.queue_at(set, track, position)
      end

    with {:ok, _} <- result, do: {:ok, track}
  end
end
