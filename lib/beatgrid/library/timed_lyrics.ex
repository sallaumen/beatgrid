defmodule Beatgrid.Library.TimedLyrics do
  @moduledoc """
  Reads plain and word-timed LRC inside local audio tags. A line is anchored
  at its first sung segment when explicit word times are present. Repeated
  plain lines retain every timestamp. Untimed text and headings are skipped.
  """

  @lyric_tag ~r/^(?:lyrics?|syncedlyrics|unsyncedlyrics|uslt|sylt)(?:$|[-_:])/i
  @stamp ~r/\[(\d{1,3}):([0-5]\d)(?:[.](\d{1,3}))?\]/
  @word_stamp ~r/<(\d{1,3}):([0-5]\d)(?:[.](\d{1,3}))?>/
  @line ~r/^((?:\[\d{1,3}:[0-5]\d(?:[.]\d{1,3})?\])+)[ \t]*(.+)$/u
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
        positions = timestamps(@stamp, times),
        {onsets, phrase} <- lyric(positions, String.trim(text)) do
      {Enum.map(onsets, &(&1 - offset)), phrase}
    end
  end

  defp timestamps(pattern, text) do
    for stamp <- Regex.scan(pattern, text, capture: :all_but_first), do: milliseconds(stamp)
  end

  defp lyric(positions, text) do
    cond do
      text == "" or String.contains?(text, ["[", "]"]) -> []
      String.contains?(text, ["<", ">"]) -> word_timed_line(positions, text)
      true -> [{positions, text}]
    end
  end

  # Inline clocks refer to a single performance. A second header on the same
  # line does not tell us when its individual syllables were sung.
  defp word_timed_line([line_ms], text) do
    clocks = [line_ms | timestamps(@word_stamp, text)]
    parts = Regex.split(@word_stamp, text)
    phrase = parts |> Enum.join() |> String.trim()

    with false <- String.contains?(phrase, ["<", ">"]),
         true <- Enum.all?(Enum.zip(clocks, tl(clocks)), fn {a, b} -> a <= b end),
         {onset, _} <- Enum.find(Enum.zip(clocks, parts), fn {_, part} -> sung?(part) end) do
      [{[onset], phrase}]
    else
      _ -> []
    end
  end

  defp word_timed_line(_ambiguous_repeats, _text), do: []

  defp sung?(segment), do: Regex.match?(~r/[\p{L}\p{N}]/u, segment)

  defp milliseconds([minutes, seconds]), do: milliseconds([minutes, seconds, ""])

  defp milliseconds([minutes, seconds, fraction]) do
    (String.to_integer(minutes) * 60 + String.to_integer(seconds)) * 1000 +
      String.to_integer(String.pad_trailing(fraction, 3, "0"))
  end
end
