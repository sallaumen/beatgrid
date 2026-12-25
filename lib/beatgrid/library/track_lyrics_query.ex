defmodule Beatgrid.Library.TrackLyricsQuery do
  @moduledoc "All reads for `Beatgrid.Library.TrackLyrics`."

  import Ecto.Query

  alias Beatgrid.Library.{Normalize, Track, TrackLyrics}
  alias Beatgrid.Repo

  @spec for_track(Ecto.UUID.t()) :: TrackLyrics.t() | nil
  def for_track(track_id), do: Repo.get_by(TrackLyrics, track_id: track_id)

  @doc "The file signature each of `track_ids` was transcribed from; never-transcribed ids are absent."
  @spec files_for([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => map()}
  def files_for(track_ids) do
    from(l in TrackLyrics, where: l.track_id in ^track_ids, select: {l.track_id, l.file})
    |> Repo.all()
    |> Map.new()
  end

  @doc "The stored lines of each of `track_ids`; never-transcribed ids are absent."
  @spec lines_for([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => [TrackLyrics.line()]}
  def lines_for(track_ids) do
    from(l in TrackLyrics, where: l.track_id in ^track_ids, select: {l.track_id, l.lines})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Every present track whose file can be read, with the file signature its stored lyrics were made from
  (`nil` when it was never transcribed). The caller compares it with the disk.
  """
  @spec present_with_lyrics_file() ::
          [%{id: Ecto.UUID.t(), rel_path: String.t(), file: map() | nil}]
  def present_with_lyrics_file do
    from(t in Track,
      left_join: l in TrackLyrics,
      on: l.track_id == t.id,
      where: t.status == :present and t.integrity_status not in [:missing_file, :corrupt],
      order_by: t.rel_path,
      select: %{id: t.id, rel_path: t.rel_path, file: l.file}
    )
    |> Repo.all()
  end

  @type hit :: %{ms: non_neg_integer(), label: String.t()}

  # Postgres has no `unaccent` here; this table covers what Portuguese lyrics use.
  # Postgres translate walks its source alphabet for each character. List
  # common unchanged letters first so they skip the entire accent table.
  @common " abcdefghijklmnopqrstuvwxyz"
  @accented @common <> "ÁÀÂÃÄÅÉÈÊËÍÌÎÏÓÒÔÕÖÚÙÛÜÇÑáàâãäåéèêëíìîïóòôõöúùûüçñ"
  # translate/3 removes trailing characters without a counterpart. A decomposed
  # cedilla or accent belongs to its letter and must not become a word break.
  @combining "\u0300\u0301\u0302\u0303\u0308\u030A\u0327"
  @from_chars @accented <> @combining
  @plain @common <> "AAAAAAEEEEIIIIOOOOOUUUUCNaaaaaaeeeeiiiiooooouuuucn"

  @doc """
  Sung lines containing `phrase` within the candidate tracks, in song order. Case, accents and
  punctuation are ignored. A phrase under three letters matches nothing: it
  would hit every recording. `split/2` cuts one line around the matched words;
  a common phrase hits hundreds of lines, so only a line on screen pays for it.
  """
  @spec matching_lines(String.t()) :: %{Ecto.UUID.t() => [hit()]}
  @spec matching_lines(String.t(), Ecto.Queryable.t()) :: %{Ecto.UUID.t() => [hit()]}
  def matching_lines(phrase, candidates \\ Track) when is_binary(phrase) do
    case Normalize.normalize(phrase) do
      term when byte_size(term) >= 3 -> matching(term, candidates)
      _short -> %{}
    end
  end

  # This still scans every candidate line, fine for a library of a few
  # hundred recordings; past a few thousand, store a folded text column with a
  # pg_trgm index (new migration) and match on that.
  defp matching(term, candidates) do
    ids = select(candidates, [t], t.id)

    # Resolve candidate IDs once. With stale statistics after an import,
    # IN (SELECT ...) can rerun the full BPM join for each recording.
    from(l in TrackLyrics,
      where: fragment("? = ANY(ARRAY(?))", l.track_id, subquery(ids)),
      join: line in fragment("unnest(?)", l.lines),
      on: true,
      where: ^line_match(term),
      select: {l.track_id, fragment("?", line)}
    )
    |> Repo.all()
    |> Enum.flat_map(&hit/1)
    |> Enum.sort_by(fn {_track_id, hit} -> hit.ms end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc "SQL text in lower case without accents, the way `Normalize` folds a phrase."
  @spec folded(Ecto.Query.dynamic_expr()) :: Ecto.Query.dynamic_expr()
  def folded(text),
    do: dynamic(fragment("lower(translate(?, ?, ?))", ^text, @from_chars, @plain))

  defp line_match(term) do
    folded = folded(dynamic([_, line], fragment("?->>'label'", line)))

    # Punctuation and whitespace only need collapsing between words.
    text =
      if String.contains?(term, " ") do
        dynamic(fragment("regexp_replace(?, '[^a-z0-9]+', ' ', 'g')", ^folded))
      else
        folded
      end

    dynamic(fragment("strpos(?, ?) > 0", ^text, ^term))
  end

  defp hit({track_id, %{"ms" => ms, "label" => label}}) when is_integer(ms) and ms >= 0,
    do: [{track_id, %{ms: ms, label: label}}]

  defp hit(_row), do: []

  @doc """
  `label` cut around the words `phrase` matched, as `{before, match, rest}` in
  the text as it was sung. Without a match the whole label comes back first.
  """
  @spec split(String.t(), String.t()) :: {String.t(), String.t(), String.t()}
  def split(label, phrase) when is_binary(label) and is_binary(phrase) do
    graphemes = String.graphemes(label)

    # Folds one grapheme at a time, remembering where each folded character
    # came from, so the match maps back onto the original text.
    folded =
      graphemes
      |> Enum.with_index()
      |> Enum.reduce([], fn {grapheme, index}, acc ->
        case {fold(grapheme), acc} do
          {"", [{?\s, _} | _]} -> acc
          {"", _} -> [{?\s, index} | acc]
          {plain, _} -> Enum.reduce(String.to_charlist(plain), acc, &[{&1, index} | &2])
        end
      end)
      |> Enum.reverse()

    case Normalize.normalize(phrase) do
      "" -> {label, "", ""}
      term -> cut(graphemes, folded, term) || {label, "", ""}
    end
  end

  defp cut(graphemes, folded, term) do
    case :binary.match(List.to_string(Enum.map(folded, &elem(&1, 0))), term) do
      {at, length} ->
        {_char, first} = Enum.at(folded, at)
        {_char, last} = Enum.at(folded, at + length - 1)
        {before, rest} = Enum.split(graphemes, first)
        {match, rest} = Enum.split(rest, last - first + 1)
        {Enum.join(before), Enum.join(match), Enum.join(rest)}

      :nomatch ->
        nil
    end
  end

  # Plain letters and digits skip the Unicode fold: they are most of a lyric.
  defp fold(<<c>>) when c in ?a..?z or c in ?0..?9, do: <<c>>
  defp fold(<<c>>) when c in ?A..?Z, do: <<c + 32>>
  defp fold(grapheme), do: Normalize.normalize(grapheme)
end
