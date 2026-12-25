defmodule BeatgridWeb.NightReading do
  @moduledoc "Project the loaded booth queue onto the night's time scale without arming a pair."

  alias Beatgrid.Library.{Health, MusicalOpening, Track}
  alias Beatgrid.Sets

  @doc "Share the queue's existing respiro labels with the map, once per queue revision."
  @spec breathers([map()]) :: MapSet.t()
  def breathers(entries) do
    for entry <- entries, entry.transition, Sets.breather?(entry), into: MapSet.new() do
      Track.playback_id(entry.track)
    end
  end

  @doc "Resolve each boundary once, sharing it between the outgoing and incoming rows."
  @spec read([map()], MapSet.t()) :: map()
  def read(entries, breathers) do
    playable = Enum.reject(entries, &Health.blocking_problem(&1.track))
    rest_ms = round(Sets.breather_gap_s() * 1_000)

    pairs =
      playable
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.map(fn [%{track: from}, into] ->
        pause = MapSet.member?(breathers, Track.playback_id(into.track))
        boundary(from, into, if(pause, do: rest_ms))
      end)

    [playable, [nil | pairs], pairs ++ [nil]]
    |> Enum.zip()
    |> Map.new(fn {%{track: track}, incoming, outgoing} ->
      start = incoming[:in_ms] || MusicalOpening.info(track).start_ms
      stop = outgoing[:out_ms] || track.duration_ms

      row = %{
        ms: occupied(track.duration_ms, start, stop),
        in_ms: start,
        rest_ms: incoming[:rest_ms],
        jump: incoming[:jump],
        relation: incoming[:relation]
      }

      {Track.playback_id(track), row}
    end)
  end

  defp occupied(duration, start, stop) when is_integer(duration) and duration > 0,
    do: max(1, min(stop, duration) - start)

  defp occupied(_, _, _), do: nil

  defp boundary(from, into, rest_ms) do
    timing = timing(from, into)
    reading = Sets.passage_reading(from, into, timing, nil)

    # A respiro's from_ms starts the ending treatment. The room hears the
    # whole tail before the separate silence, not just up to that cue.
    %{
      out_ms: if(is_nil(rest_ms), do: timing.from_ms, else: from.duration_ms),
      in_ms: timing.to_ms,
      rest_ms: rest_ms,
      jump: if(:tempo_jump in reading.risks, do: reading.bpm_delta),
      relation: reading.harmony
    }
  end

  defp timing(from, %{transition: %{"enabled" => true}} = into), do: Sets.pair_timing(from, into)

  defp timing(from, into) do
    %{
      source: :record_end,
      from_ms: from.duration_ms,
      to_ms: MusicalOpening.info(into.track).start_ms
    }
  end
end
