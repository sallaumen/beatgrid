defmodule Beatgrid.Sets.EntryCue do
  @moduledoc "Selects the incoming record position for a prepared pair, in source milliseconds."
  alias Beatgrid.Library
  alias Beatgrid.Library.Marker

  @max_intro_skip_ms 10_000
  @max_section_ms 32_000

  @doc "The incoming position before a pair has a transition decision."
  @spec opening_ms(Library.Track.t()) :: non_neg_integer()
  def opening_ms(incoming) do
    {_source, head} = opening(incoming)
    head || 0
  end

  @spec resolve(Library.Track.t(), Library.Track.t(), {integer() | nil, atom()}, map() | nil) ::
          %{
            required(:to_ms) => non_neg_integer(),
            optional(:entry_source) => :chorus | :recurring
          }
  def resolve(outgoing, incoming, exit, transition) do
    case opening(incoming) do
      {:manual, ms} -> %{to_ms: ms}
      {:auto, head} -> detected_entry(outgoing, incoming, exit, transition, head)
    end
  end

  defp opening(incoming) do
    case Marker.manual(incoming, "intro") do
      %{"ms" => ms} -> {:manual, ms}
      nil -> {:auto, intro_head(incoming)}
    end
  end

  @doc "First credible opening for a direct launch, giving the DJ's marked chorus priority."
  @spec repeated_opening(Library.Track.t()) :: non_neg_integer() | nil
  def repeated_opening(incoming) do
    with nil <- Marker.manual(incoming, "intro"),
         %{to_ms: ms} <- first_section(incoming, 0) do
      ms
    else
      _ -> nil
    end
  end

  defp detected_entry(
         %{id: id},
         incoming,
         {_exit, :marker},
         %{
           "type" => "cut",
           "repeated_entry_from_track_id" => id
         },
         head
       ) do
    first_section(incoming, 0) || %{to_ms: head || 0}
  end

  defp detected_entry(_outgoing, _incoming, _exit, _transition, nil), do: %{to_ms: 0}

  defp detected_entry(outgoing, incoming, exit, transition, head),
    do: %{to_ms: blend_entry(outgoing, incoming, exit, transition, head)}

  defp intro_head(incoming) do
    case Marker.intro(incoming) do
      %{"ms" => head}
      when head <= @max_intro_skip_ms and
             (not is_integer(incoming.duration_ms) or head < incoming.duration_ms) ->
        head

      _long_or_missing ->
        nil
    end
  end

  # A confirmed chorus takes precedence over a detected recurrence within the opening fifth.
  defp first_section(%{duration_ms: duration, cue_points: cues}, head)
       when is_integer(duration) and duration > 0 do
    ceiling = min(@max_section_ms, div(duration, 5))

    candidates =
      for %{"type" => "cue", "ms" => ms} = cue <- cues || [],
          is_integer(ms) and ms >= head and ms <= ceiling,
          source = section_source(cue, duration),
          do: %{to_ms: ms, entry_source: source}

    Enum.min_by(candidates, &{&1.entry_source != :chorus, &1.to_ms}, fn -> nil end)
  end

  defp first_section(_incoming, _head), do: nil

  defp section_source(%{"source" => "manual", "role" => "chorus"}, _duration), do: :chorus

  defp section_source(
         %{"source" => "auto", "role" => role, "ms" => ms, "repeat_ms" => later},
         duration
       )
       when role in ["repeated_section", "repeated_vocal"] and is_integer(later) and
              later > ms and later < duration,
       do: :recurring

  defp section_source(_cue, _duration), do: nil

  # SYNC holds B at A's tempo during these two transitions. Count the beats
  # available on A, then reserve that many source beats before B changes section.
  defp blend_entry(outgoing, incoming, {exit, :marker}, %{"type" => type}, head)
       when type in ["crossfade", "bass_swap"] and is_integer(outgoing.duration_ms) do
    with %{to_ms: section} <- first_section(incoming, head),
         a when is_number(a) and a >= 45 and a <= 240 <- Library.effective(outgoing).bpm,
         b when is_number(b) and b >= 45 and b <= 240 and abs(a - b) <= a * 0.08 <-
           Library.effective(incoming).bpm,
         runway = outgoing.duration_ms - exit,
         lengths = if(type == "crossfade", do: [16, 8], else: [8, 4]),
         beats when is_integer(beats) <- Enum.find(lengths, &(round(&1 * 60_000 / a) <= runway)) do
      max(head, section - round(beats * 60_000 / b))
    else
      _ -> head
    end
  end

  defp blend_entry(_outgoing, _incoming, _exit, _transition, head), do: head
end
