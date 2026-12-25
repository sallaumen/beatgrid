defmodule Beatgrid.Sets.Fit do
  @moduledoc """
  Where a record sits best in an order already built. Pure.

  A place costs what its two passages ask of the floor, less the passage they replace: the
  tempo jump, in units of the jump that already deserves a warning, and the distance between
  the keys. A passage over a respiro is free, because the floor starts again there. The opening
  is never offered: who opens the night is the DJ's choice, not arithmetic.
  """

  alias Beatgrid.{Library, Mixing}
  alias Beatgrid.Library.Track
  alias Beatgrid.Sets.Breather

  # Same ratio as the set's tempo_jump risk.
  @tempo_jump_ratio 0.08
  # Less than this and moving is not worth the DJ's attention.
  @worth 0.5
  @worst_tempo 3.0
  @unknown_tempo 1.0

  @type place :: %{position: pos_integer(), previous: Track.t(), next: Track.t() | nil}

  @doc "A clearly better place for the member `track_id`, or nil when it is fine where it is."
  @spec better_place([Track.t()], Ecto.UUID.t(), pos_integer()) :: place() | nil
  def better_place(tracks, track_id, every) do
    with at when is_integer(at) <- Enum.find_index(tracks, &(&1.id == track_id)),
         {track, others} = List.pop_at(tracks, at),
         [_ | _] <- others do
      heard = Enum.map([track | others], &Library.effective/1)
      [mine | theirs] = heard
      theirs = List.to_tuple(theirs)
      cost = &cost(theirs, mine, &1, every)

      best = Enum.min_by(1..length(others), cost)

      if at == 0 or cost.(at) - cost.(best) < @worth,
        do: nil,
        else: %{
          position: best + 1,
          previous: Enum.at(others, best - 1),
          next: Enum.at(others, best)
        }
    else
      _ -> nil
    end
  end

  # `at` others come before the record, so it holds position at + 1.
  defp cost(others, mine, at, every) do
    previous = elem(others, at - 1)
    next = if at < tuple_size(others), do: elem(others, at)

    enters = passage(previous, mine, at + 1, every)

    if next,
      do: enters + passage(mine, next, at + 2, every) - passage(previous, next, at + 1, every),
      else: enters
  end

  defp passage(from, into, position, every) do
    if Breather.at_position?(position, every),
      do: 0.0,
      else: tempo(from.bpm, into.bpm) + 1.0 - Mixing.harmony(from.camelot, into.camelot)
  end

  defp tempo(from, into) when is_number(from) and is_number(into) and from > 0,
    do: min(@worst_tempo, abs(into - from) / (from * @tempo_jump_ratio))

  defp tempo(_from, _into), do: @unknown_tempo
end
