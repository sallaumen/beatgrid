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
    embedded = for {start, _} <- TimedLyrics.lines(track.raw_tags), do: start
    reviewed = Map.keys(Marker.vocal_labels(track.cue_points || []))

    Enum.any?(Map.keys(ends) ++ embedded ++ reviewed, fn start ->
      start >= 0 and start < track.duration_ms and
        Map.get(ends, start, start + @unmeasured_ms) + @release_ms > ms
    end)
  end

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
    embedded = for {start, _} <- TimedLyrics.lines(track.raw_tags), do: start
    reviewed = Map.keys(Marker.vocal_labels(track.cue_points || []))

    for start <- Map.keys(ends) ++ embedded ++ reviewed,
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
