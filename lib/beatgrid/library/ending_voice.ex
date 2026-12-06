defmodule Beatgrid.Library.EndingVoice do
  @moduledoc "Checks whether an automatic mix-out would interrupt the end of a marked phrase."
  alias Beatgrid.Library.{Marker, TimedLyrics}

  @release_ms 500
  # A line without a located stop: the voice was still sounding past the transcript's end.
  @unmeasured_ms 5_000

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

  defp stop(%{"ms" => start, "voice_end_ms" => stop}) when is_integer(stop) and stop > start,
    do: stop

  defp stop(%{"ms" => start, "end_ms" => stop}) when is_integer(stop) and stop > start,
    do: stop + @unmeasured_ms

  defp stop(%{"ms" => start}), do: start + @unmeasured_ms
end
