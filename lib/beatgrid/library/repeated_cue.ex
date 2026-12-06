defmodule Beatgrid.Library.RepeatedCue do
  @moduledoc "Refines matched arrangement entrances with source-timed, repeated lyric lines."
  alias Beatgrid.Library.{Marker, TimedLyrics, VocalCue}

  @max_line_gap_ms 8_000
  @line_drift_ms 1_000

  @doc """
  Builds playable cues from the detector's two source positions for each repeated passage.

  With a transcript, a repeat is kept only where the same line is sung at both
  positions: an arrangement repeat under different words is not offered as a cue.
  """
  @spec from_detection(map(), map(), [map()]) :: [map()]
  def from_detection(detection, track, transcript \\ [])
  def from_detection(%{repeats: []}, _track, _transcript), do: []

  def from_detection(detection, track, transcript) do
    beat = detection[:beat_ms]
    tolerance = if is_integer(beat) and beat > 0, do: min(2 * beat, 1_500), else: 0
    lines = vocal_lines(track, transcript)

    previous =
      lines |> Enum.chunk_every(2, 1, :discard) |> Map.new(fn [line, {ms, _}] -> {ms, line} end)

    for %{"ms" => ms, "repeat_ms" => later} <- detection[:repeats] || [],
        playable_pair?(ms, later, track.duration_ms),
        cue <-
          entrance(aligned_lyric(lines, ms, later, tolerance), ms, later, previous, transcript),
        do: cue
  end

  defp entrance(nil, ms, later, _previous, []),
    do: [cue(ms, later, "repeated_section", "Entrada de seção repetida")]

  # The transcript has other words, or none, at one of the two positions.
  defp entrance(nil, _ms, _later, _previous, _transcript), do: []

  defp entrance({first, second}, _ms, _later, previous, _transcript) do
    {entry, reprise} = passage_start(first, second, previous)
    [cue(entry, reprise, "repeated_vocal", "Entrada de frase repetida")]
  end

  @doc "First arrangement repeat in source order where two distinct adjacent vocal lines recur."
  @spec vocal_opening([map()], map()) :: map() | nil
  def vocal_opening(cues, track) do
    case Enum.filter(cues, &(&1["role"] == "repeated_vocal")) do
      [] ->
        nil

      vocal ->
        pairs =
          for [{a, line}, {b, next}] <- Enum.chunk_every(vocal_lines(track), 2, 1, :discard),
              line != next and b - a <= @max_line_gap_ms,
              into: %{},
              do: {a, {line, next, b - a}}

        Enum.find(vocal, &same_passage?(pairs, &1["ms"], &1["repeat_ms"]))
    end
  end

  defp same_passage?(pairs, a, b) do
    with {line, next, span} <- pairs[a], {^line, ^next, other_span} <- pairs[b] do
      a + span < b and abs(span - other_span) <= @line_drift_ms
    else
      _ -> false
    end
  end

  defp playable_pair?(first, second, duration),
    do: in_recording?(first, duration) and in_recording?(second, duration) and first < second

  defp in_recording?(ms, duration) when is_integer(ms) and ms >= 0,
    do: is_nil(duration) or ms < duration

  defp in_recording?(_ms, _duration), do: false

  defp cue(ms, later, role, label),
    do: %{
      "ms" => ms,
      "repeat_ms" => later,
      "role" => role,
      "type" => "cue",
      "source" => "auto",
      "label" => label
    }

  defp vocal_lines(track, transcript \\ []) do
    reviewed =
      for %{"ms" => ms} = cue <- track.cue_points || [],
          phrase = Marker.vocal_label(cue),
          do: {ms, phrase, :reviewed}

    # A reviewed line supersedes an embedded or transcribed line at the same position.
    embedded = for {ms, text} <- TimedLyrics.lines(track.raw_tags), do: {ms, text, :embedded}

    heard =
      for %{"ms" => ms, "label" => text} <- transcript,
          is_integer(ms) and is_binary(text),
          do: {ms, text, :transcript}

    lines = reviewed ++ embedded ++ heard

    for(
      {ms, text, source} <- Enum.uniq_by(lines, &elem(&1, 0)),
      in_recording?(ms, track.duration_ms),
      key = VocalCue.phrase_key(text),
      key != "" and (source == :reviewed or String.contains?(key, " ")),
      do: {ms, key}
    )
    |> Enum.sort()
  end

  defp aligned_lyric(lines, first, second, tolerance) do
    left = Enum.filter(lines, fn {ms, _} -> abs(ms - first) <= tolerance end)
    right = Enum.filter(lines, fn {ms, _} -> abs(ms - second) <= tolerance end)

    for({a, key} <- left, {b, ^key} <- right, do: {a, b})
    |> Enum.min(fn -> nil end)
  end

  # If both preceding lines also match at a comparable interval, the audio
  # landmark was inside an already-sung passage. Keep both source clocks.
  defp passage_start(first, second, previous) do
    with {a, key} <- previous[first],
         {b, ^key} <- previous[second],
         true <- first - a <= @max_line_gap_ms and second - b <= @max_line_gap_ms,
         true <- abs(first - a - (second - b)) <= @line_drift_ms do
      passage_start(a, b, previous)
    else
      _ -> {first, second}
    end
  end
end
