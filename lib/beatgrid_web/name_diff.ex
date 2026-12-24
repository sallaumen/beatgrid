defmodule BeatgridWeb.NameDiff do
  @moduledoc "Marks the words that change between a file's current name and its proposed one."

  @type part :: {:same | :changed, String.t()}

  @doc """
  Both names cut into runs, each kept or changed. When less than half of the
  shorter name survives, neither is marked: colouring almost everything points at nothing.
  """
  @spec parts(String.t() | nil, String.t() | nil) :: {[part()], [part()]}
  def parts(from, to) when is_binary(from) and is_binary(to) do
    diff = List.myers_difference(tokens(from), tokens(to))

    kept =
      for {:eq, words} <- diff, word <- words, reduce: 0, do: (sum -> sum + String.length(word))

    if 2 * kept < min(String.length(from), String.length(to)),
      do: {[same: from], [same: to]},
      else: {side(diff, :del), side(diff, :ins)}
  end

  def parts(from, to), do: {[same: from || "—"], [same: to || "—"]}

  defp tokens(name),
    do: ~r/\s+|[\p{L}\p{N}]+|[^\s\p{L}\p{N}]/u |> Regex.scan(name) |> List.flatten()

  # The space before an added word stays outside the mark.
  defp side(diff, change) do
    Enum.flat_map(diff, fn
      {:eq, words} ->
        [same: Enum.join(words)]

      {^change, words} ->
        [space, text] = Regex.run(~r/^(\s*)(.*)$/su, Enum.join(words), capture: :all_but_first)
        Enum.reject([same: space, changed: text], &(elem(&1, 1) == ""))

      _other ->
        []
    end)
  end
end
