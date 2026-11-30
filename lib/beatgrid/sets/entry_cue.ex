defmodule Beatgrid.Sets.EntryCue do
  @moduledoc "Selects the incoming record position for a prepared pair, in source milliseconds."
  alias Beatgrid.Library
  alias Beatgrid.Library.Marker

  @max_intro_skip_ms 10_000
  @max_section_ms 32_000

  @spec select(Library.Track.t(), Library.Track.t(), {integer() | nil, atom()}, map() | nil) ::
          non_neg_integer()
  def select(outgoing, incoming, exit, transition) do
    if authored = Marker.manual(incoming, "intro") do
      authored["ms"]
    else
      detected_entry(outgoing, incoming, exit, transition)
    end
  end

  defp detected_entry(outgoing, incoming, exit, transition) do
    case Marker.intro(incoming) do
      %{"ms" => head}
      when head <= @max_intro_skip_ms and
             (not is_integer(incoming.duration_ms) or head < incoming.duration_ms) ->
        blend_entry(outgoing, incoming, exit, transition, head)

      _long_or_missing ->
        0
    end
  end

  # The detector's auto cues are beat-synchronous structural changes. A plain
  # hot cue has no such meaning. Look only in the opening fifth of the record.
  defp first_section(%{duration_ms: duration, cue_points: cues}, head)
       when is_integer(duration) and duration > 0 do
    ceiling = min(@max_section_ms, div(duration, 5))

    for(
      %{"type" => "cue", "source" => "auto", "ms" => ms} <- cues,
      is_integer(ms) and ms > head and ms <= ceiling,
      do: ms
    )
    |> Enum.min(fn -> nil end)
  end

  defp first_section(_incoming, _head), do: nil

  # SYNC holds B at A's tempo during these two transitions. Count the beats
  # available on A, then reserve that many source beats before B changes section.
  defp blend_entry(outgoing, incoming, {exit, :marker}, %{"type" => type}, head)
       when type in ["crossfade", "bass_swap"] and is_integer(outgoing.duration_ms) do
    with section when is_integer(section) <- first_section(incoming, head),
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
