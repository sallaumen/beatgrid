defmodule Beatgrid.Library.EndingVoice do
  @moduledoc "Checks whether an automatic mix-out would interrupt the end of a marked phrase."
  alias Beatgrid.Library.{Marker, TimedLyrics}

  @release_ms 500
  @spec protected?(map(), [map()], non_neg_integer()) :: boolean()
  def protected?(track, lines, ms) do
    ends =
      Map.new(lines, fn %{"ms" => start} = line ->
        stop = line["voice_end_ms"] || line["end_ms"]
        {start, if(is_integer(stop) and stop > start, do: stop, else: start + 5_000)}
      end)

    embedded = for {start, _} <- TimedLyrics.lines(track.raw_tags), do: start
    reviewed = Map.keys(Marker.vocal_labels(track.cue_points || []))

    Enum.any?(Map.keys(ends) ++ embedded ++ reviewed, fn start ->
      start >= 0 and start < track.duration_ms and
        Map.get(ends, start, start + 5_000) + @release_ms > ms
    end)
  end
end
