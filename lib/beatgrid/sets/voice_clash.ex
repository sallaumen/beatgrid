defmodule Beatgrid.Sets.VoiceClash do
  @moduledoc """
  Whether a transition makes two voices sing over each other, from the stored
  lyric timing of both records.

  The rulebook allows a voice over a voice for two beats at most; the caller
  passes that tolerance. Records the booth never plays together (a cut, a drop,
  a breather, a sequential pair) are `:apart` whatever their lyrics say, and a
  record without stored lines is `:unknown` unless the other one is known to be
  silent in the window: no lyrics never reads as a clean mix.
  """

  # Milliseconds after the fire: {the incoming record becomes audible, the outgoing
  # dry voice is gone}. Mirrors RAMP in assets/js/dj/engine.js at the reference length.
  # shortcut: ignores the booth's length knob, the per-fire squeeze and tempo sync
  # (at most 8%), so the booth can blend shorter or longer than this; push the
  # live scale from the engine when the warning must follow the knob.
  @blends %{
    "fade" => {0, 2_200},
    "crossfade" => {0, 8_000},
    # The repeats that ring on are the treatment itself, not a second singer.
    "echo" => {2_400, 3_000},
    "filter" => {0, 4_000},
    "lowpass" => {0, 4_000},
    "bass_swap" => {0, 6_400}
  }

  # A line with no measured end, as `lineSpans` draws it in assets/js/dj/lyrics_lane.js.
  @unmeasured_line_ms 5_000

  @typedoc "The stretch both records are audible: where it starts on each clock and how long it lasts."
  @type window :: %{out_ms: non_neg_integer(), in_ms: non_neg_integer(), ms: pos_integer()}

  @type span :: %{
          out_ms: non_neg_integer(),
          in_ms: non_neg_integer(),
          ms: pos_integer(),
          out_label: String.t(),
          in_label: String.t()
        }

  @type t :: %{
          status: :clash | :clear | :apart | :unknown,
          ms: non_neg_integer(),
          spans: [span()]
        }

  @doc """
  The overlap of an effective transition (the booth hint's: type, `from_ms`,
  `to_ms`, breather). `nil` is a sequential pair.
  """
  @spec window(map() | nil) :: window() | :apart | :unknown
  def window(%{"breather" => true}), do: :apart

  def window(%{"type" => type} = transition) when is_map_key(@blends, type) do
    {lead, stop} = @blends[type]

    case transition do
      %{"from_ms" => from, "to_ms" => to} when is_integer(from) and is_integer(to) ->
        %{out_ms: from + lead, in_ms: to + lead, ms: stop - lead}

      _unplaced ->
        :unknown
    end
  end

  def window(_cut_or_sequential), do: :apart

  @doc """
  Compares the stored lines of the outgoing and incoming records inside `window`.
  `ms` is the total time both sing; it is a `:clash` past `tolerance_ms`.
  """
  @spec check([map()], [map()], window() | :apart | :unknown, non_neg_integer()) :: t()
  def check(out_lines, in_lines, window, tolerance_ms \\ 1_000)
  def check(_out, _in, :apart, _tolerance), do: result(:apart)
  def check(_out, _in, :unknown, _tolerance), do: result(:unknown)

  def check(out_lines, in_lines, window, tolerance_ms) do
    out = sung(out_lines, window.out_ms, window.ms)
    into = sung(in_lines, window.in_ms, window.ms)

    spans =
      for {a_from, a_to, out_label} <- out,
          {b_from, b_to, in_label} <- into,
          from = max(a_from, b_from),
          ms = min(a_to, b_to) - from,
          ms > 0,
          do: %{
            out_ms: window.out_ms + from,
            in_ms: window.in_ms + from,
            ms: ms,
            out_label: out_label,
            in_label: in_label
          }

    total = spans |> Enum.map(& &1.ms) |> Enum.sum()

    cond do
      total > tolerance_ms -> %{status: :clash, ms: total, spans: spans}
      silent?(out_lines, out) or silent?(in_lines, into) -> result(:clear, total)
      out_lines == [] or in_lines == [] -> result(:unknown)
      true -> result(:clear, total)
    end
  end

  defp result(status, ms \\ 0), do: %{status: status, ms: ms, spans: []}

  # Known lines, none of them inside the window.
  defp silent?(lines, in_window), do: lines != [] and in_window == []

  # Sung stretches as offsets into the window, clipped to it.
  defp sung(lines, start, length) do
    lines
    |> Enum.zip(Enum.drop(lines, 1) ++ [nil])
    |> Enum.flat_map(fn {%{"ms" => ms} = line, next} ->
      stop = min(voice_stop(line), (next && next["ms"]) || :infinity)
      from = max(ms - start, 0)
      to = min(stop - start, length)
      if to > from, do: [{from, to, line["label"]}], else: []
    end)
  end

  defp voice_stop(%{"ms" => ms, "voice_end_ms" => stop}) when stop > ms, do: stop
  defp voice_stop(%{"end_ms" => stop}), do: stop
  defp voice_stop(%{"ms" => ms}), do: ms + @unmeasured_line_ms
end
