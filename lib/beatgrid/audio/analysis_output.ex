defmodule Beatgrid.Audio.AnalysisOutput do
  @moduledoc "Checks numeric fields shared by the Python audio protocols before persistence."

  @spec tempo?(term()) :: boolean()
  def tempo?(nil), do: true
  def tempo?(value), do: is_number(value) and value > 0

  @spec measurements?(term(), term(), term()) :: boolean()
  def measurements?(bpm, nil, nil), do: tempo?(bpm)
  def measurements?(bpm, key, mode), do: tempo?(bpm) and key in 0..11 and mode in [0, 1]

  @spec position?(term()) :: boolean()
  def position?(ms), do: ms in 0..2_147_483_647

  @spec positions?(term()) :: boolean()
  def positions?(values) when is_list(values), do: increasing?(values, -1)
  def positions?(_values), do: false

  defp increasing?([], _previous), do: true

  defp increasing?([ms | rest], previous),
    do: position?(ms) and ms > previous and increasing?(rest, ms)
end
