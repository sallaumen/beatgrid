defmodule BeatgridWeb.NameDiff do
  @moduledoc "Lines a file's current name up with its proposed one, marking the words that change."

  @type part :: {:same | :changed | :gap | :extension, String.t()}

  # shortcut: the review list holds 72 mono characters at 1280px; a wider list could show more
  @columns 72

  @doc """
  Both names as rows of `{current, proposed}`. What stays is in the same column of the two:
  a gap fills in for words only the other has, and a long name breaks at the same word.
  A row where one of the names has nothing left to say leaves that side empty.
  When less than half of the shorter name survives, neither is marked or lined up:
  colouring almost everything points at nothing.
  """
  @spec rows(String.t() | nil, String.t() | nil, pos_integer()) :: [{[part()], [part()]}]
  def rows(from, to, columns \\ @columns)

  def rows(from, to, columns) when is_binary(from) and is_binary(to) do
    {from_stem, to_stem} = {Path.rootname(from), Path.rootname(to)}
    diff = List.myers_difference(tokens(from_stem), tokens(to_stem))
    kept = for {:eq, words} <- diff, word <- words, reduce: 0, do: (n -> n + String.length(word))

    rows =
      if 2 * kept < min(String.length(from_stem), String.length(to_stem)),
        do: [{[same: from_stem], [same: to_stem]}],
        else: diff |> cells() |> break(columns) |> Enum.map(&line_up/1)

    {old, new} = Enum.unzip(rows)
    Enum.zip(finish(old, extension(from)), finish(new, extension(to)))
  end

  def rows(from, to, _columns), do: [{plain(from), plain(to)}]

  # The extension closes the last line that says something.
  defp finish(lines, extension) do
    last = Enum.find_index(Enum.reverse(lines), &(&1 != [])) || 0
    List.update_at(lines, -1 - last, &(&1 ++ extension))
  end

  defp plain(nil), do: [same: "—"]
  defp plain(name), do: [same: Path.rootname(name)] ++ extension(name)

  defp extension(name) do
    case Path.extname(name) do
      "" -> []
      extension -> [extension: extension]
    end
  end

  defp tokens(name),
    do: ~r/\s+|[\p{L}\p{N}]+|[^\s\p{L}\p{N}]/u |> Regex.scan(name) |> List.flatten()

  # A cell is what both names show side by side: a word that stays, or one change.
  defp cells([]), do: []
  defp cells([{:eq, words} | rest]), do: Enum.map(words, &{&1, &1}) ++ cells(rest)
  defp cells([{:del, old}, {:ins, new} | rest]), do: change(old, new) ++ cells(rest)
  defp cells([{:ins, new}, {:del, old} | rest]), do: change(old, new) ++ cells(rest)
  defp cells([{:del, old} | rest]), do: change(old, []) ++ cells(rest)
  defp cells([{:ins, new} | rest]), do: change([], new) ++ cells(rest)

  # The space before a change is a cell of its own, so a line can break after it.
  defp change(old, new) do
    {old_space, old} = Enum.split_while(old, &(String.trim(&1) == ""))
    {new_space, new} = Enum.split_while(new, &(String.trim(&1) == ""))

    for {before, proposed} <- [{old_space, new_space}, {old, new}],
        before ++ proposed != [],
        do: {:change, Enum.join(before), Enum.join(proposed)}
  end

  defp break(cells, columns) do
    Enum.chunk_while(
      cells,
      {[], 0},
      fn cell, {row, used} ->
        size = width(cell)

        if row != [] and used + size > columns,
          do: {:cont, Enum.reverse(row), {[cell], size}},
          else: {:cont, {[cell | row], used + size}}
      end,
      fn {row, _used} -> {:cont, Enum.reverse(row), []} end
    )
  end

  defp width({:change, old, new}), do: max(String.length(old), String.length(new))
  defp width({word, _same}), do: String.length(word)

  defp line_up(row), do: {side(row, 1), side(row, 2)}

  defp side(row, position) do
    row
    |> Enum.flat_map(fn
      {:change, old, new} = cell ->
        text = elem(cell, position)
        marks(text) ++ gap(max(String.length(old), String.length(new)) - String.length(text))

      {word, word} ->
        [same: word]
    end)
    |> Enum.chunk_by(&elem(&1, 0))
    |> Enum.map(fn [{kind, _} | _] = run -> {kind, Enum.map_join(run, &elem(&1, 1))} end)
    |> drop_last_gap()
  end

  # The spaces around a change stay outside its mark.
  defp marks(text) do
    [before, words, rest] = Regex.run(~r/^(\s*)(.*?)(\s*)$/su, text, capture: :all_but_first)
    Enum.reject([same: before, changed: words, same: rest], &(elem(&1, 1) == ""))
  end

  defp gap(0), do: []
  defp gap(size), do: [gap: String.duplicate(" ", size)]

  # Nothing left to line up after it.
  defp drop_last_gap(parts) do
    case List.last(parts) do
      {:gap, _} -> Enum.drop(parts, -1)
      _part -> parts
    end
  end
end
