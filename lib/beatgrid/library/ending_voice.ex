defmodule Beatgrid.Library.EndingVoice do
  @moduledoc "Checks whether an automatic mix-out would interrupt the end of a marked phrase."
  alias Beatgrid.Library.{Marker, TimedLyrics}

  @release_ms 500
  # A line without a located stop: the voice was still sounding past the transcript's end.
  @unmeasured_ms 5_000
  # The quietest fall the detector must have measured before Auto trusts its exit.
  @min_drop_db 6

  @doc "Whether the recording has a transcript or timed lyrics, so a silent ending is evidence."
  @spec heard?(map(), [map()]) :: boolean()
  def heard?(track, lines), do: lines != [] or TimedLyrics.lines(track.raw_tags) != []

  @spec protected?(map(), [map()], non_neg_integer()) :: boolean()
  def protected?(track, lines, ms) do
    ends = Map.new(lines, fn %{"ms" => start} = line -> {start, stop(line)} end)

    Enum.any?(starts(track, ends), fn start ->
      start >= 0 and start < track.duration_ms and
        Map.get(ends, start, start + @unmeasured_ms) + @release_ms > ms
    end)
  end

  defp starts(track, ends) do
    embedded = for {start, _} <- TimedLyrics.lines(track.raw_tags), do: start
    reviewed = Map.keys(Marker.vocal_labels(track.cue_points || []))
    Map.keys(ends) ++ embedded ++ reviewed
  end

  @type phrase :: %{
          start_ms: non_neg_integer(),
          stop_ms: non_neg_integer() | nil,
          estimated?: boolean()
        }

  @doc """
  Phrases heard in the recording, without the extra room Auto leaves for safety.
  A timed tag or a reviewed cue establishes an onset, never an end. A transcript
  ending is an estimate only when there is no measured vocal stop.
  """
  @spec phrases(map(), [map()]) :: [phrase()]
  def phrases(track, lines) do
    ends = Map.new(lines, &{&1["ms"], measured_stop(&1)})

    for start <- Enum.uniq(starts(track, ends)),
        is_integer(start) and start >= 0 and start < track.duration_ms do
      {stop, estimated?} = Map.get(ends, start, {nil, false})
      %{start_ms: start, stop_ms: stop && min(stop, track.duration_ms), estimated?: estimated?}
    end
  end

  defp measured_stop(%{"ms" => start, "voice_end_ms" => ms}) when is_integer(ms) and ms >= start,
    do: {ms, false}

  defp measured_stop(%{"ms" => start, "end_ms" => ms}) when is_integer(ms) and ms > start,
    do: {ms, true}

  defp measured_stop(_line), do: {nil, false}

  @type verdict :: :sacred | :no_outro | :cuts_phrase | :no_drop | :clear

  @doc """
  What the exit marker of one track is worth, from what is already stored: the
  marker, its measured drop and where the last heard phrase stops. The set
  engine and the track page both read this, so they cannot disagree.

  A manual exit is the DJ's decision and needs no measured drop; an automatic
  one opens a mix only after a drop of 6 dB with no phrase still sounding.
  """
  @spec verdict(map(), [map()]) :: {verdict(), map()}
  def verdict(%{sacred_ending: true}, _lines), do: {:sacred, %{}}

  def verdict(track, lines) do
    case Marker.outro(track) do
      %{"ms" => ms} = outro when is_integer(track.duration_ms) and ms < track.duration_ms ->
        details = %{
          outro_ms: ms,
          drop_db: outro["drop_db"],
          remaining_ms: track.duration_ms - ms,
          source: Marker.source(outro),
          voice_end_ms: voice_end(track, lines),
          heard?: heard?(track, lines)
        }

        cond do
          Marker.auto?(outro) and not measured_drop?(outro) -> {:no_drop, details}
          protected?(track, lines, ms) -> {:cuts_phrase, suggest(details, track)}
          true -> {:clear, details}
        end

      _ ->
        {:no_outro, %{}}
    end
  end

  defp measured_drop?(%{"drop_db" => drop}), do: is_number(drop) and drop >= @min_drop_db
  defp measured_drop?(_outro), do: false

  defp suggest(%{voice_end_ms: stop} = details, track) do
    ms = stop + @release_ms
    Map.put(details, :suggested_ms, if(ms < track.duration_ms, do: ms))
  end

  defp voice_end(track, lines) do
    ends = Map.new(lines, fn %{"ms" => start} = line -> {start, stop(line)} end)

    for start <- starts(track, ends),
        start >= 0 and start < track.duration_ms,
        reduce: nil do
      latest -> max(latest || 0, Map.get(ends, start, start + @unmeasured_ms))
    end
  end

  defp stop(%{"ms" => start, "voice_end_ms" => stop}) when is_integer(stop) and stop > start,
    do: stop

  defp stop(%{"ms" => start, "end_ms" => stop}) when is_integer(stop) and stop > start,
    do: stop + @unmeasured_ms

  defp stop(%{"ms" => start}), do: start + @unmeasured_ms
end
