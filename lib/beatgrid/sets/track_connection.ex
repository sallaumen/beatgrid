defmodule Beatgrid.Sets.TrackConnection do
  @moduledoc """
  Local evidence for a vocal or thematic link between two recordings. A marked
  phrase carries timing, a line in an embedded lyrics tag only proves shared
  text, and a DJ's explicit theme names a subject. Titles and prose notes do
  not establish what is sung. The planner prepares each recording once.
  """
  alias Beatgrid.Library.{TimedLyrics, Track, VocalCue}

  @type profile :: %{vocal: VocalCue.profile(), lines: MapSet.t(String.t()), themes: map()}

  @spec profile(Track.t()) :: profile()
  def profile(track) do
    %{vocal: VocalCue.prepare(track), lines: lyric_lines(track.raw_tags), themes: themes(track)}
  end

  @type evidence :: {:phrase, String.t()} | :line | {:theme, String.t()} | nil

  @spec evidence(profile(), profile(), boolean()) :: evidence()
  def evidence(outgoing, incoming, vocal? \\ true)

  def evidence(outgoing, incoming, false), do: shared_theme(outgoing.themes, incoming.themes)

  def evidence(outgoing, incoming, true) do
    cond do
      phrase = VocalCue.match_prepared(outgoing.vocal, incoming.vocal) ->
        {:phrase, phrase.phrase}

      not MapSet.disjoint?(outgoing.lines, incoming.lines) ->
        :line

      true ->
        shared_theme(outgoing.themes, incoming.themes)
    end
  end

  @spec bonus(evidence()) :: non_neg_integer()
  def bonus({:phrase, _}), do: 10
  def bonus(:line), do: 6
  def bonus({:theme, _}), do: 3
  def bonus(nil), do: 0

  @doc "Annotates the passage reason when these recordings share local evidence."
  @spec explain(String.t(), Track.t(), Track.t()) :: String.t()
  def explain(reason, outgoing, incoming) do
    case evidence(profile(outgoing), profile(incoming)) do
      {:phrase, phrase} -> reason <> " Frase com marcação de tempo nas duas faixas: “#{phrase}”."
      :line -> reason <> " Há um verso em comum nas letras do arquivo de cada faixa."
      {:theme, theme} -> reason <> " Tema marcado nas duas faixas: #{theme}."
      nil -> reason
    end
  end

  defp lyric_lines(tags) do
    for text <- TimedLyrics.contents(tags),
        line <- String.split(text, ~r/\R/u, trim: true),
        lyric = String.replace(line, ~r/^\s*(?:\[\d+:\d+(?:[.:]\d+)?\]\s*)+/u, ""),
        not String.contains?(lyric, ["[", "]", "<", ">"]),
        words = VocalCue.phrase_key(lyric),
        length(Enum.uniq(String.split(words))) >= 4,
        into: MapSet.new(),
        do: words
  end

  defp themes(track) do
    labels = (track.tags || []) ++ String.split(track.personal_note || "", ~r/\R/u, trim: true)

    for label <- labels,
        is_binary(label),
        [value] <- [
          Regex.run(~r/^\s*(?:tema|theme)\s*:\s*(.+?)\s*$/iu, label, capture: :all_but_first)
        ],
        key = VocalCue.phrase_key(value),
        key != "",
        into: %{},
        do: {key, value}
  end

  defp shared_theme(a, b) do
    a
    |> Map.keys()
    |> Enum.sort()
    |> Enum.find_value(fn key ->
      if Map.has_key?(b, key), do: {:theme, a[key]}
    end)
  end
end
