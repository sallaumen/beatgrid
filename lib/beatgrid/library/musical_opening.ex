defmodule Beatgrid.Library.MusicalOpening do
  @moduledoc "File-bound opening evidence. Only verified silence or a high-confidence video opening may advance playback."
  alias Beatgrid.Library.{Marker, TimedLyrics}

  alias Beatgrid.YouTube.Link

  @version 1
  @limit 150_000

  @spec youtube?(map()) :: boolean()
  def youtube?(%{source_playlist: "youtube"}), do: true

  def youtube?(%{raw_tags: %{"youtube_url" => url}}) when is_binary(url),
    do: match?({:video, _}, Link.parse(url))

  def youtube?(_), do: false

  defguardp valid_position(sha, duration, ms)
            when is_binary(sha) and sha != "" and is_integer(duration) and is_integer(ms) and
                   ms >= 0 and ms <= @limit and ms < duration

  @spec marker(map(), map() | nil, list()) :: map() | nil
  def marker(
        %{content_sha256: sha, duration_ms: duration} = track,
        %{"ms" => ms, "reason" => reason} = point,
        lines
      )
      when valid_position(sha, duration, ms) and reason in ~w(original silence change video) do
    silence = if reason == "change", do: safe_prefix(track, lines, point["silence_ms"], ms)
    reason = if earlier_voice?(track, lines, ms), do: "voice", else: reason

    evidence = %{
      "version" => @version,
      "sha" => sha,
      "reason" => reason,
      "beat_ms" => point["beat_ms"]
    }

    evidence = if silence, do: Map.put(evidence, "silence_ms", silence), else: evidence
    %{"source" => "auto", "type" => "intro", "ms" => ms, "label" => nil, "opening" => evidence}
  end

  def marker(_, _, _), do: nil

  defp safe_prefix(track, lines, start, ms)
       when is_integer(start) and start >= 500 and start < ms do
    unless earlier_voice?(track, lines, start), do: start
  end

  defp safe_prefix(_, _, _, _), do: nil

  defp earlier_voice?(track, lines, ms) do
    Enum.any?(lines, &(&1["ms"] < ms)) or
      Enum.any?(TimedLyrics.lines(track.raw_tags || %{}), fn {start, _} -> start < ms end) or
      Enum.any?(Map.keys(Marker.vocal_labels(track.cue_points || [])), &(&1 < ms))
  end

  @spec info(map()) :: map()
  def info(track) do
    case Marker.manual(track, "intro") do
      %{"ms" => ms} -> result(ms, nil, :manual, :manual, nil)
      nil -> automatic(track, Marker.intro(track))
    end
  end

  defp automatic(
         %{content_sha256: sha, duration_ms: duration} = track,
         %{
           "ms" => ms,
           "opening" => %{"version" => @version, "sha" => sha, "reason" => why} = data
         }
       )
       when valid_position(sha, duration, ms) do
    beat = valid_beat(data["beat_ms"], ms, duration)
    info = decide(track, ms, why, beat)

    if info.confidence == :review and why in ~w(change voice) do
      %{info | start_ms: safe_prefix(track, [], data["silence_ms"], ms) || 0}
    else
      info
    end
  end

  defp automatic(_, _), do: unknown()

  defp valid_beat(beat, ms, duration) when is_integer(beat) and beat >= ms and beat < duration,
    do: beat

  defp valid_beat(_, _, _), do: nil

  defp decide(_, 0, "original", beat), do: result(0, nil, :low, :original, beat)

  defp decide(track, ms, "video", beat)
       when ms >= 59_800 and track.duration_ms - ms >= 24_000 and is_integer(beat) and
              beat - ms <= 1_000 do
    cond do
      not youtube?(track) -> unknown()
      earlier_voice?(track, [], ms) -> result(0, ms, :review, :voice, beat)
      true -> result(ms, ms, :high, :video, beat)
    end
  end

  defp decide(track, ms, why, beat) do
    cond do
      why == "silence" and ms >= 500 and not earlier_voice?(track, [], ms) ->
        result(ms, ms, :high, :silence, beat)

      why in ~w(voice change silence) and ms > 0 ->
        result(0, ms, :review, if(why == "change", do: :change, else: :voice), beat)

      true ->
        unknown()
    end
  end

  defp unknown, do: result(0, nil, :low, :unmeasured, nil)

  defp result(start, suggestion, confidence, reason, beat),
    do: %{
      start_ms: start,
      suggested_ms: suggestion,
      confidence: confidence,
      reason: reason,
      beat_ms: beat
    }
end
