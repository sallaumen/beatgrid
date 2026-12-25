defmodule Beatgrid.NextChoice do
  @moduledoc """
  Masked replay for a fixed catalogue. A suggestion matches by recording hash,
  falling back to track identity. Scores are expected credits over a uniform
  ordering of each tied group, including groups straddling the cutoff.
  """

  @type result :: %{hit3: float(), mrr12: float()}

  @spec credit([map()], map()) :: result()
  def credit(ranked, chosen) do
    key = recording(chosen)

    case Enum.find(ranked, &(recording(&1.track) == key)) do
      nil ->
        %{hit3: 0.0, mrr12: 0.0}

      %{score: score} ->
        above = Enum.count(ranked, &(&1.score > score))
        tied = Enum.count(ranked, &(&1.score == score))
        ranks = (above + 1)..(above + tied)
        reciprocal = for rank <- ranks, rank <= 12, do: 1 / rank
        %{hit3: Enum.count(ranks, &(&1 <= 3)) / tied, mrr12: Enum.sum(reciprocal) / tied}
    end
  end

  @spec mean([result(), ...]) :: result()
  def mean([_ | _] = rows) do
    %{hit3: average(rows, :hit3), mrr12: average(rows, :mrr12)}
  end

  defp average(rows, metric), do: Enum.sum_by(rows, &Map.fetch!(&1, metric)) / length(rows)

  defp recording(%{content_sha256: hash}) when is_binary(hash) and hash != "", do: {:hash, hash}
  defp recording(track), do: {:track, track.id}

  @doc "Compare equally weighted sets. Each result is paired with the same set under the default."
  @spec wins?([{atom(), result(), result()}, ...]) :: boolean()
  def wins?([_ | _] = pairs) do
    base = mean(Enum.map(pairs, &elem(&1, 1)))
    challenger = mean(Enum.map(pairs, &elem(&1, 2)))
    wins = Enum.count(pairs, fn {_, a, b} -> b.hit3 > a.hit3 end)

    stable? =
      pairs
      |> Enum.group_by(&elem(&1, 0), fn {_, a, b} -> b.hit3 - a.hit3 end)
      |> Enum.all?(fn {_, deltas} -> Enum.sum(deltas) / length(deltas) >= -0.05 end)

    stable? and wins * 3 >= length(pairs) * 2 and
      challenger.hit3 >= base.hit3 + 0.10 and challenger.mrr12 >= base.mrr12 + 0.05
  end
end
