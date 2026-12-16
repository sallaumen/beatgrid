defmodule Beatgrid.Sets.EntryCue do
  @moduledoc "Selects the incoming record position for a prepared pair, in source milliseconds."
  alias Beatgrid.Library
  alias Beatgrid.Library.{Marker, MusicalOpening, RepeatedCue}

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

  @doc "Source times for the booth. A suggestion is not permission to seek."
  @spec opening_info(map()) :: map()
  def opening_info(incoming), do: MusicalOpening.info(incoming)

  defp opening(incoming) do
    cond do
      manual = Marker.manual(incoming, "intro") -> {:manual, manual["ms"]}
      MusicalOpening.youtube?(incoming) -> measured_head(opening_info(incoming))
      true -> {:auto, intro_head(incoming)}
    end
  end

  # start_ms is the verified prefix. A later suggested_ms never drives playback.
  defp measured_head(%{start_ms: ms}) when ms > 0, do: {:auto, ms}
  defp measured_head(_), do: {:auto, nil}

  @doc "First credible opening for a direct launch, giving the DJ's marked chorus priority."
  @spec repeated_opening(Library.Track.t()) :: non_neg_integer() | nil
  def repeated_opening(incoming) do
    with %{to_ms: ms} <- direct_opening(incoming), do: ms
  end

  @doc "The supported direct entry and its evidence, unless the DJ has marked the intro."
  @spec direct_opening(Library.Track.t()) :: %{to_ms: integer(), entry_source: atom()} | nil
  def direct_opening(incoming) do
    if is_nil(Marker.manual(incoming, "intro")), do: first_section(incoming, 0, :direct)
  end

  defp detected_entry(
         %{id: id},
         incoming,
         {_exit, exit_source},
         %{
           "type" => "cut",
           "repeated_entry_from_track_id" => id
         },
         head
       )
       when exit_source in [:marker, :record_end] do
    first_section(incoming, 0, :direct) || %{to_ms: head || 0}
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
  defp first_section(%{duration_ms: duration, cue_points: cues} = incoming, head, mode)
       when is_integer(duration) and duration > 0 do
    ceiling = min(@max_section_ms, div(duration, 5))

    early =
      for %{"type" => "cue", "ms" => ms} = cue <- cues || [],
          is_integer(ms) and ms >= head and ms <= ceiling,
          do: cue

    sorted = Enum.sort_by(early, & &1["ms"])

    case Enum.find(sorted, &match?(%{"source" => "manual", "role" => "chorus"}, &1)) do
      %{"ms" => ms} ->
        %{to_ms: ms, entry_source: :chorus}

      nil ->
        recurring_entry(incoming, sorted, mode)
    end
  end

  defp first_section(_incoming, _head, _mode), do: nil

  defp recurring_entry(incoming, sorted, mode) do
    repeats = Enum.filter(sorted, &recurrence?(&1, incoming.duration_ms))

    cue =
      if mode == :blend,
        do: List.first(repeats),
        else: RepeatedCue.vocal_opening(repeats, incoming)

    if cue, do: %{to_ms: cue["ms"], entry_source: :recurring}
  end

  defp recurrence?(
         %{"source" => "auto", "role" => role, "ms" => ms, "repeat_ms" => later},
         duration
       )
       when role in ["repeated_section", "repeated_vocal"] and is_integer(later),
       do: later > ms and later < duration

  defp recurrence?(_cue, _duration), do: false

  # SYNC holds B at A's tempo during these two transitions. Count the beats
  # available on A, then reserve that many source beats before B changes section.
  defp blend_entry(outgoing, incoming, {exit, :marker}, %{"type" => type}, head)
       when type in ["crossfade", "bass_swap"] and is_integer(outgoing.duration_ms) do
    with %{to_ms: section} <- first_section(incoming, head, :blend),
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
