defmodule Beatgrid.Library.VocalCue do
  @moduledoc """
  Finds an exact phrase the DJ marked in the closing and opening of two records.
  Times denote the start of the sung phrase in each source. Consumers decide
  whether to use the cut, respecting protected endings and authored passages.
  """
  alias Beatgrid.Library.Track

  @type match_result :: %{out_ms: non_neg_integer(), in_ms: non_neg_integer(), phrase: String.t()}
  @window_ms 32_000

  @spec match(Track.t() | map(), Track.t() | map()) :: match_result() | nil
  def match(outgoing, incoming) do
    matches =
      for {key, out_ms, phrase} <- cues(outgoing, :exit),
          {in_key, in_ms, _} <- cues(incoming, :entry),
          in_key == key do
        {{String.length(key), out_ms, -in_ms}, %{out_ms: out_ms, in_ms: in_ms, phrase: phrase}}
      end

    case Enum.max_by(matches, &elem(&1, 0), fn -> nil end) do
      nil -> nil
      {_priority, result} -> result
    end
  end

  defp cues(%{duration_ms: duration, cue_points: points}, side)
       when is_integer(duration) and duration > 0 and is_list(points) do
    window = min(@window_ms, div(duration * 3, 10))
    range = if side == :entry, do: 0..window, else: (duration - window)..(duration - 1)

    for %{"type" => "vocal", "source" => "manual", "ms" => ms, "label" => label} <- points,
        is_integer(ms) and ms >= 0 and ms < duration and ms in range,
        is_binary(label),
        key = phrase_key(label),
        key != "",
        do: {key, ms, label}
  end

  defp cues(_track, _side), do: []

  defp phrase_key(label) do
    label
    |> String.downcase()
    |> String.normalize(:nfd)
    |> String.replace(~r/\p{M}/u, "")
    |> String.replace(~r/[^\p{L}\p{N}]+/u, " ")
    |> String.trim()
  end
end
