defmodule Beatgrid.Library.VocalCue do
  @moduledoc """
  Matches phrase onsets near a pair's exit and entry. A DJ can annotate a
  single word. Embedded line-synchronized lyrics must match a whole line of
  at least two words. Manual cues take precedence over embedded lyrics.
  """
  alias Beatgrid.Library.{TimedLyrics, Track}

  @type match_result :: %{out_ms: non_neg_integer(), in_ms: non_neg_integer(), phrase: String.t()}
  @typep cue ::
           {key :: String.t(), ms :: non_neg_integer(), phrase :: String.t(), manual :: 0 | 1}
  @opaque profile :: %{exit: [cue()], entry: [cue()]}
  @window_ms 32_000

  @spec match(Track.t() | map(), Track.t() | map()) :: match_result() | nil
  def match(outgoing, incoming), do: match_prepared(prepare(outgoing), prepare(incoming))

  @doc "Prepares a record once for repeated ranking across a set."
  @spec prepare(map()) :: profile()
  def prepare(%{duration_ms: duration} = track) when is_integer(duration) and duration > 0 do
    window = min(@window_ms, div(duration * 3, 10))
    cues = manual_cues(Map.get(track, :cue_points) || []) ++ timed_cues(Map.get(track, :raw_tags))

    %{
      entry: Enum.filter(cues, fn {_, ms, _, _} -> ms >= 0 and ms <= window end),
      exit: Enum.filter(cues, fn {_, ms, _, _} -> ms >= duration - window and ms < duration end)
    }
  end

  def prepare(_), do: %{entry: [], exit: []}

  @doc "Selects the best matching timed phrase, preferring explicit marks, then specificity."
  @spec match_prepared(profile(), profile()) :: match_result() | nil
  def match_prepared(%{exit: exits}, %{entry: entries}) do
    matches =
      for {key, out_ms, phrase, a} <- exits, {in_key, in_ms, _, b} <- entries, key == in_key do
        {{a + b, String.length(key), out_ms, -in_ms},
         %{out_ms: out_ms, in_ms: in_ms, phrase: phrase}}
      end

    case Enum.max_by(matches, &elem(&1, 0), fn -> nil end) do
      nil -> nil
      {_priority, result} -> result
    end
  end

  defp manual_cues(points) do
    for %{"type" => "vocal", "source" => "manual", "ms" => ms, "label" => label} <- points,
        is_integer(ms) and is_binary(label),
        key = phrase_key(label),
        key != "",
        do: {key, ms, label, 1}
  end

  defp timed_cues(tags) do
    for {ms, phrase} <- TimedLyrics.lines(tags),
        key = phrase_key(phrase),
        String.contains?(key, " "),
        do: {key, ms, phrase, 0}
  end

  @doc "Normalizes text for exact comparison while preserving the stored wording."
  @spec phrase_key(String.t()) :: String.t()
  def phrase_key(label) do
    label
    |> String.downcase()
    |> String.normalize(:nfd)
    |> String.replace(~r/\p{M}/u, "")
    |> String.replace(~r/[^\p{L}\p{N}]+/u, " ")
    |> String.trim()
  end
end
