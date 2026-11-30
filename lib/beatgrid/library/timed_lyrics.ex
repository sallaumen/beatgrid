defmodule Beatgrid.Library.TimedLyrics do
  @moduledoc """
  Reads line-synchronized LRC inside local audio tags. Each time is a source
  position for the start of a complete lyric line, including repeated choruses.
  Untimed text, section headings and enhanced word-timing markup are skipped.
  """

  @lyric_tag ~r/^(?:lyrics?|syncedlyrics|unsyncedlyrics|uslt|sylt)(?:$|[-_:])/i
  @stamp ~r/\[(\d{1,3}):([0-5]\d)(?:[.](\d{1,3}))?\]/
  @line ~r/^((?:\[\d{1,3}:[0-5]\d(?:[.]\d{1,3})?\])+)[ \t]*([^\[<>].*)$/u
  @offset ~r/^\s*\[offset:\s*([+-]?\d{1,8})\s*\]\s*$/mi

  @doc "Timestamped lyric lines in milliseconds from recognized text tags."
  @spec lines(map() | nil) :: [{integer(), String.t()}]
  def lines(tags), do: for({positions, text} <- phrases(tags), ms <- positions, do: {ms, text})

  @doc "Each embedded lyric line with all its source positions, including repeated choruses."
  @spec phrases(map() | nil) :: [{[integer()], String.t()}]
  def phrases(tags), do: tags |> contents() |> Enum.flat_map(&parse/1)

  @doc "Text from the recognized local lyric fields, including unsynchronized recordings."
  @spec contents(map() | nil) :: [String.t()]
  def contents(tags) when is_map(tags) do
    for {tag, content} <- tags,
        is_binary(tag) and is_binary(content) and byte_size(content) <= 262_144,
        Regex.match?(@lyric_tag, tag),
        do: content
  end

  def contents(_), do: []

  defp parse(content) do
    offset =
      case Regex.run(@offset, content, capture: :all_but_first) do
        [value] -> String.to_integer(value)
        nil -> 0
      end

    for line <- String.split(content, ~r/\R/u, trim: true),
        [_, times, text] <- [Regex.run(@line, String.trim(line))],
        phrase = String.trim(text),
        not String.contains?(phrase, ["[", "]", "<", ">"]) do
      positions =
        for stamp <- Regex.scan(@stamp, times, capture: :all_but_first),
            do: milliseconds(stamp) - offset

      {positions, phrase}
    end
  end

  defp milliseconds([minutes, seconds]), do: milliseconds([minutes, seconds, ""])

  defp milliseconds([minutes, seconds, fraction]) do
    (String.to_integer(minutes) * 60 + String.to_integer(seconds)) * 1000 +
      String.to_integer(String.pad_trailing(fraction, 3, "0"))
  end
end
