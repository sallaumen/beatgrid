defmodule Beatgrid.Library.TempoReference do
  @moduledoc "The three readings of a reference pulse shared by the library filter and pitch fader."

  @type pulse :: :half | :original | :double
  @type band :: %{pulse: pulse(), center: number(), reach: float()}

  @doc "Scale the pitch range with each pulse, keeping all values in BPM."
  @spec bands(number(), pos_integer()) :: [band()]
  def bands(reference, percent) do
    for {pulse, center} <- [half: reference / 2, original: reference, double: reference * 2] do
      %{pulse: pulse, center: center, reach: center * percent / 100}
    end
  end

  @doc "A candidate's distance from the nearest pulse before display rounding."
  @spec nearest(number(), number(), pos_integer()) :: {pulse(), number(), float()}
  def nearest(bpm, reference, percent) do
    band = reference |> bands(percent) |> Enum.min_by(&abs(bpm - &1.center))
    delta = bpm - band.center
    {band.pulse, delta, delta / band.reach}
  end
end
