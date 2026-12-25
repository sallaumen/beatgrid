defmodule Beatgrid.Rescue.SameTake do
  @moduledoc "Checks whether a replacement recording can use the original DJ's timestamps."

  @type verdict :: {:same, 90..100} | {:length, integer()} | :other_take | :unread | :reading
  @typep recording :: %{
           required(:duration_ms) => integer() | nil,
           required(:beat_times_ms) => [integer()] | nil,
           optional(atom()) => term()
         }

  @window_ms 50
  @duration_tolerance_ms 2_000
  @minimum_percent 90

  @doc "A clean decode may supply a corrected duration when the header ends too early."
  @spec duration_ms(integer() | nil, :ok | {:ok, pos_integer()}) :: integer() | nil
  def duration_ms(header, :ok), do: header

  def duration_ms(_header, {:ok, measured}) when is_integer(measured) and measured > 0,
    do: measured

  @doc "Whether two lengths can be the same recording. An unknown length never is."
  @spec same_length?(integer() | nil, integer() | nil) :: boolean()
  def same_length?(a, b) when is_integer(a) and is_integer(b),
    do: abs(a - b) <= @duration_tolerance_ms

  def same_length?(_a, _b), do: false

  @doc "Compares sorted beat grids without shifting either. Length is new minus old, in ms."
  @spec compare(recording(), recording()) :: verdict()
  def compare(old, new) do
    cond do
      not measured?(old) ->
        :unread

      not measured?(new) ->
        :reading

      not same_length?(old.duration_ms, new.duration_ms) ->
        {:length, new.duration_ms - old.duration_ms}

      true ->
        align(old.beat_times_ms, new.beat_times_ms, 0, 0)
    end
  end

  defp measured?(track),
    do:
      is_integer(track.duration_ms) and track.duration_ms > 0 and
        match?([_ | _], track.beat_times_ms)

  # Each original beat counts exactly once. Never round a near miss up to 90%.
  defp align([], _new, hits, total) do
    if hits * 100 >= total * @minimum_percent,
      do: {:same, round(hits * 100 / total)},
      else: :other_take
  end

  defp align([_ | rest], [], hits, total), do: align(rest, [], hits, total + 1)

  defp align([a | old] = left, [b | new] = right, hits, total) do
    cond do
      b < a - @window_ms -> align(left, new, hits, total)
      b > a + @window_ms -> align(old, right, hits, total + 1)
      true -> align(old, new, hits + 1, total + 1)
    end
  end
end
