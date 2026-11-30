defmodule Beatgrid.Library.VocalCue do
  @moduledoc """
  Matches phrase onsets near a pair's exit and entry. A DJ can mark a hook
  of one or two words to catch it at the start of another timed line.
  Embedded lyrics alone must match a whole line of at least two words.
  Manual cues take precedence over embedded lyrics.
  """
  alias Beatgrid.Library.{Marker, TimedLyrics, Track}

  @type match_result :: %{out_ms: non_neg_integer(), in_ms: non_neg_integer(), phrase: String.t()}
  @typep occurrence :: {manual :: 0 | 1, source_position :: integer(), phrase :: String.t()}
  @typep occurrences :: %{optional(String.t()) => occurrence()}
  @typep index :: %{phrases: occurrences(), openings: occurrences()}
  @opaque profile :: %{exit: index(), entry: index()}
  @empty_index %{phrases: %{}, openings: %{}}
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
          @empty_index
        else
          index(cues, exit, Marker.manual(markers, "outro"), 1)
        end
    }
  end

  def prepare(_), do: %{entry: @empty_index, exit: @empty_index}

  # Keep one occurrence per normalized phrase on each side. Rank authored marks
  # first, then later exits or earlier entries, with a stable spelling tie-break.
  defp index(cues, window, authored, direction) do
    phrases =
      Enum.reduce(cues, %{}, fn {key, positions, phrase, manual}, acc ->
        valid =
          for ms <- positions,
              ms in window,
              is_nil(authored) or authored["ms"] == ms,
              do: direction * ms

        keep_best(acc, key, manual, phrase, Enum.max(valid, fn -> nil end))
      end)

    openings =
      for {key, occurrence} <- phrases, hook <- opening_hooks(key), reduce: %{} do
        acc -> Map.update(acc, hook, occurrence, &max(&1, occurrence))
      end

    %{phrases: phrases, openings: openings}
  end

  defp opening_hooks(line) do
    case String.split(line, " ", parts: 3) do
      [first, second, _rest] -> [first, first <> " " <> second]
      [first, _second] -> [first]
      [_only] -> []
    end
  end

  defp keep_best(acc, _key, _manual, _phrase, nil), do: acc

  defp keep_best(acc, key, manual, phrase, position) do
    candidate = {manual, position, phrase}
    Map.update(acc, key, candidate, &max(&1, candidate))
  end

  @doc "Prefers more explicit marks, then a whole phrase over an opening hook."
  @spec match_prepared(profile(), profile()) :: match_result() | nil
  def match_prepared(%{exit: exits}, %{entry: entries}) do
    exact =
      for {key, {a, out_ms, phrase}} <- exits.phrases,
          {b, neg_in_ms, into_phrase} <- [Map.get(entries.phrases, key)] do
        label = if b > a, do: into_phrase, else: phrase
        {a + b, true, String.length(key), out_ms, neg_in_ms, label}
      end

    matches =
      exact ++
        marked_hook_matches(exits.openings, entries.phrases, :exit) ++
        marked_hook_matches(entries.openings, exits.phrases, :entry)

    case Enum.max(matches, fn -> nil end) do
      nil -> nil
      {_, _, _, out_ms, neg_in_ms, phrase} -> %{out_ms: out_ms, in_ms: -neg_in_ms, phrase: phrase}
    end
  end

  # A line clocks its opening, not the words later in the verse. The other
  # deck must have explicitly marked the complete opening hook.
  defp marked_hook_matches(openings, marks, side) do
    for {hook, {manual, position, _}} <- openings,
        {1, marked_position, label} <- [Map.get(marks, hook)] do
      {out_ms, neg_in_ms} =
        if side == :exit, do: {position, marked_position}, else: {marked_position, position}

      {manual + 1, false, String.length(hook), out_ms, neg_in_ms, label}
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
