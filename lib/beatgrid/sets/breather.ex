defmodule Beatgrid.Sets.Breather do
  @moduledoc "The salão pause cadence, shared by playlist selection and playback."
  alias Beatgrid.Settings

  @spec default_every() :: pos_integer()
  def default_every, do: 3

  @spec default_gap_s() :: float()
  def default_gap_s, do: 3.0

  @spec every() :: pos_integer()
  def every, do: Settings.get(:breather_every, default_every())

  @doc "Whether the incoming boundary at this one-based audible position gets a pause."
  @spec at_position?(pos_integer(), term()) :: boolean()
  def at_position?(position, every) when position > 1 and is_integer(every) and every > 0,
    do: rem(position - 1, every) == 0

  def at_position?(_position, _every), do: false
end
