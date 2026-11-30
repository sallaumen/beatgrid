defmodule Beatgrid.Library.VocalCue do
  @moduledoc """
  Matches phrase onsets near a pair's exit and entry. A DJ can annotate a
  single word. Embedded line-synchronized lyrics must match a whole line of
  at least two words. Manual cues take precedence over embedded lyrics.
  """
  alias Beatgrid.Library.{Marker, TimedLyrics, Track}

  @type match_result :: %{out_ms: non_neg_integer(), in_ms: non_neg_integer(), phrase: String.t()}
  @typep occurrence :: {manual :: 0 | 1, source_position :: integer(), phrase :: String.t()}
  @opaque profile :: %{exit: %{String.t() => occurrence()}, entry: %{String.t() => occurrence()}}
  @window_ms 32_000
  # The booth's live fire point cannot land inside the last 1.5 seconds.
  @exit_runway_ms 1_500

  @spec match(Track.t() | map(), Track.t() | map()) :: match_result() | nil
  def match(outgoing, incoming), do: match_prepared(prepare(outgoing), prepare(incoming))

  @doc "Prepares a record once for repeated ranking across a set."
  @spec prepare(map()) :: profile()
  def prepare(%{duration_ms: duration} = track) when is_integer(duration) and duration > 0 do
    window = min(@window_ms, div(duration * 3, 10))
    markers = %{duration_ms: duration, cue_points: Map.get(track, :cue_points) || []}
    cues = manual_cues(markers.cue_points) ++ timed_cues(Map.get(track, :raw_tags))

    entry = 0..window
    exit = (duration - window)..(duration - @exit_runway_ms)//1

    %{
      entry: index(cues, entry, Marker.manual(markers, "intro"), -1),
      exit:
        if Map.get(track, :sacred_ending) do
          %{}
        else
          index(cues, exit, Marker.manual(markers, "outro"), 1)
        end
    }
  end

  def prepare(_), do: %{entry: %{}, exit: %{}}

  # Keep one occurrence per normalized phrase on each side. Rank authored marks
  # first, then later exits or earlier entries, with a stable spelling tie-break.
  defp index(cues, window, authored, direction) do
    Enum.reduce(cues, %{}, fn {key, positions, phrase, manual}, acc ->
      valid =
        for ms <- positions,
            ms in window,
            is_nil(authored) or authored["ms"] == ms,
            do: direction * ms

      keep_best(acc, key, manual, phrase, Enum.max(valid, fn -> nil end))
    end)
  end

  defp keep_best(acc, _key, _manual, _phrase, nil), do: acc

  defp keep_best(acc, key, manual, phrase, position) do
    candidate = {manual, position, phrase}
    Map.update(acc, key, candidate, &max(&1, candidate))
  end

  @doc "Selects the best playable timed phrase, preferring explicit marks, then specificity."
  @spec match_prepared(profile(), profile()) :: match_result() | nil
  def match_prepared(%{exit: exits}, %{entry: entries}) do
    matches =
      for {key, {a, out_ms, phrase}} <- exits,
          {b, neg_in_ms, into_phrase} <- [Map.get(entries, key)] do
        label = if b > a, do: into_phrase, else: phrase
        {a + b, String.length(key), out_ms, neg_in_ms, label}
      end

    case Enum.max(matches, fn -> nil end) do
      nil -> nil
      {_, _, out_ms, neg_in_ms, phrase} -> %{out_ms: out_ms, in_ms: -neg_in_ms, phrase: phrase}
    end
  end

  defp manual_cues(points) do
    for %{"ms" => ms} = marker <- points,
        is_integer(ms),
        label = Marker.vocal_label(marker),
        is_binary(label),
        key = phrase_key(label),
        key != "",
        do: {key, [ms], label, 1}
  end

  defp timed_cues(tags) do
    for {positions, phrase} <- TimedLyrics.phrases(tags),
        key = phrase_key(phrase),
        String.contains?(key, " "),
        do: {key, positions, phrase, 0}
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
