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

  @typep cadence :: pos_integer() | (Ecto.UUID.t(), pos_integer() -> boolean())
  @typep passage :: %{from: map(), into: map(), jump: boolean(), breather: boolean()}
  @type destination :: %{
          position: pos_integer(),
          cost: float(),
          fit: :good | :near | nil,
          enters: passage(),
          leaves: passage() | nil,
          eases: number() | nil,
          best: boolean()
        }

  @doc "The relative change that warrants a warning in a continuous passage."
  @spec tempo_jump?(number() | nil, number() | nil) :: boolean()
  def tempo_jump?(from, into) when is_number(from) and is_number(into),
    do: abs(into - from) > from * @tempo_jump_ratio

  def tempo_jump?(_, _), do: false

  @doc "A clearly better place for the member `track_id`, or nil when it is fine where it is."
  @spec better_place([Track.t()], Ecto.UUID.t(), cadence()) :: place() | nil
  def better_place(tracks, track_id, cadence) do
    if best = Enum.find(places(tracks, [track_id], cadence), & &1.best) do
      others = Enum.reject(tracks, &(&1.id == track_id))

      %{
        position: best.position,
        previous: Enum.at(others, best.position - 2),
        next: Enum.at(others, best.position - 1)
      }
    end
  end

  @doc """
  Scores each new seat in the resulting order, keeping the block in set order.
  A saved set can supply a pause predicate to honor its hand-edited transitions.
  """
  @spec places([Track.t()], [Ecto.UUID.t()], cadence()) :: [destination()]
  def places(tracks, ids, cadence) do
    selected = MapSet.new(ids)
    member? = &MapSet.member?(selected, &1.id)
    {block, rest} = Enum.split_with(tracks, member?)

    if block == [] or rest == [] or length(block) != MapSet.size(selected) do
      []
    else
      origin = Enum.find_index(tracks, member?) + 1
      ends = {reading(hd(block)), reading(List.last(block)), length(block)}
      others = Enum.map(rest, &reading/1)

      others
      |> Enum.zip(tl(others) ++ [nil])
      |> Enum.with_index(fn pair, i -> destination(pair, ends, i + 2, cadence) end)
      |> mark_best(origin, ends)
    end
  end

  defp reading(track), do: {track.id, Library.effective(track)}

  defp mark_best(choices, origin, {{_, first}, {_, last}, _}) do
    # Even at the closing seat the UI describes the whole block by both ends.
    measured = known?(first) and known?(last)
    best = Enum.min_by(choices, & &1.cost)
    worthwhile = origin > 1 and Enum.at(choices, origin - 2).cost - best.cost >= @worth

    for choice <- choices, choice.position != origin do
      if measured,
        do: %{choice | best: worthwhile and choice.position == best.position},
        else: %{choice | fit: nil, eases: nil}
    end
  end

  defp destination({previous, next}, {first, last, size}, position, cadence) do
    enters = passage(previous, first, position, cadence)
    leaves = passage(last, next, position + size, cadence)
    replaced = passage(previous, next, position, cadence)
    cost = cost(enters) + cost(leaves) - cost(replaced)
    {fit, eases} = assess(enters, leaves, replaced, cost)

    %{
      position: position,
      cost: cost,
      fit: fit,
      enters: enters,
      leaves: leaves,
      eases: eases,
      best: false
    }
  end

  defp assess(enters, leaves, replaced, cost) do
    sides = if leaves, do: [enters, leaves], else: [enters]

    cond do
      not Enum.all?(sides, &(known?(&1.from) and known?(&1.into))) ->
        {nil, nil}

      not Enum.any?(sides, & &1.jump) ->
        if Enum.all?(sides, &in_key?/1), do: {:good, nil}, else: {:near, nil}

      cost <= -@worth and match?(%{jump: true}, replaced) ->
        {:near, replaced.into.bpm - replaced.from.bpm}

      true ->
        {nil, nil}
    end
  end

  defp known?(reading),
    do: is_number(reading.bpm) and reading.bpm > 0 and is_binary(reading.camelot)

  defp in_key?(passage),
    do: passage.breather or Mixing.harmony(passage.from.camelot, passage.into.camelot) >= 0.8

  defp passage(_, nil, _, _), do: nil

  defp passage({_, from}, {id, into}, position, cadence) do
    pause =
      if is_integer(cadence),
        do: Breather.at_position?(position, cadence),
        else: cadence.(id, position)

    jump =
      not pause and tempo_jump?(from.bpm, into.bpm)

    %{from: from, into: into, jump: jump, breather: pause}
  end

  defp cost(nil), do: 0.0
  defp cost(%{breather: true}), do: 0.0

  defp cost(%{from: from, into: into}),
    do: tempo(from.bpm, into.bpm) + 1.0 - Mixing.harmony(from.camelot, into.camelot)

  defp tempo(from, into) when is_number(from) and is_number(into) and from > 0,
    do: min(@worst_tempo, abs(into - from) / (from * @tempo_jump_ratio))

  defp tempo(_from, _into), do: @unknown_tempo
end
