defmodule Beatgrid.Sets.Seam do
  @moduledoc """
  A cut between two records before there is a saved transition. Each voice
  gap uses the recording's native tempo. Times are source milliseconds.
  """

  alias Beatgrid.Library
  alias Beatgrid.Library.{EndingVoice, Track}
  alias Beatgrid.Sets.TransitionTiming

  @type t :: %{
          from_ms: non_neg_integer(),
          to_ms: non_neg_integer() | nil,
          source: :marker | :protected | :record_end,
          out_beat_ms: float() | nil,
          in_beat_ms: float() | nil,
          voice_end_ms: non_neg_integer() | nil,
          voice_start_ms: non_neg_integer() | nil,
          out_beats: float() | nil,
          in_beats: float() | nil,
          gap_beats: non_neg_integer() | nil,
          gap_ms: non_neg_integer() | nil,
          estimated?: boolean(),
          cuts?: boolean()
        }

  @spec page(Track.t(), [Track.t()], %{Ecto.UUID.t() => [map()]}) :: %{Ecto.UUID.t() => t() | nil}
  def page(reference, tracks, lines) do
    last =
      reference
      |> EndingVoice.phrases(Map.get(lines, reference.id, []))
      |> Enum.max_by(& &1.start_ms, fn -> nil end)

    records = Enum.uniq_by([reference | tracks], & &1.id)
    Map.new(records, &{&1.id, compare(reference, &1, last, Map.get(lines, &1.id, []))})
  end

  defguardp measured(track) when is_integer(track.duration_ms) and track.duration_ms > 0

  defp compare(from, into, last, lines) when measured(from) and measured(into) do
    # The undecided branch of Sets.pair_timing/2. The booth's last-resort
    # trigger window is not an authored exit for the DJ to audition.
    timing = TransitionTiming.resolve(from, into, nil)
    {exit, source} = exit_point(timing, from)
    entry = if from.id != into.id, do: timing.to_ms
    first = if entry, do: first_voice(into, lines, entry)
    stop = last && last.stop_ms
    start = first && first.start_ms
    out_beat = beat(from)
    in_beat = if entry, do: beat(into)
    before = distance(exit, stop)
    later = distance(start, entry)
    left = beats(before, out_beat)
    right = beats(later, in_beat)

    %{
      from_ms: exit,
      to_ms: entry,
      source: source,
      out_beat_ms: out_beat,
      in_beat_ms: in_beat,
      voice_end_ms: stop,
      voice_start_ms: start,
      out_beats: left,
      in_beats: right,
      gap_beats: sum(left, right),
      gap_ms: sum(before, later),
      estimated?: estimated?(last, first, entry),
      cuts?: is_integer(stop) and stop > exit
    }
  end

  defp compare(_from, _into, _last, _lines), do: nil

  defp exit_point(%{source: :fallback}, from), do: {from.duration_ms, :record_end}
  defp exit_point(timing, _from), do: {timing.from_ms, timing.source}

  defp distance(later, earlier) when is_number(later) and is_number(earlier),
    do: max(0, later - earlier)

  defp distance(_later, _earlier), do: nil

  defp beats(ms, beat) when is_number(ms) and is_number(beat), do: ms / beat
  defp beats(_ms, _beat), do: nil

  defp sum(a, b) when is_number(a) and is_number(b), do: round(a + b)
  defp sum(_a, _b), do: nil

  defp beat(track) do
    case Library.effective(track).bpm do
      bpm when is_number(bpm) and bpm > 0 -> 60_000 / bpm
      _unknown -> nil
    end
  end

  defp first_voice(track, lines, entry) do
    track
    |> EndingVoice.phrases(lines)
    |> Enum.filter(&(&1.start_ms >= entry or (is_integer(&1.stop_ms) and &1.stop_ms > entry)))
    |> Enum.min_by(& &1.start_ms, fn -> nil end)
  end

  defp estimated?(%{estimated?: true}, _first, _entry), do: true
  defp estimated?(_last, %{estimated?: true, start_ms: start}, entry), do: start < entry
  defp estimated?(_last, _first, _entry), do: false
end
