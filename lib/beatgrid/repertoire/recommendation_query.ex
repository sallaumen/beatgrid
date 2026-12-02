defmodule Beatgrid.Repertoire.RecommendationQuery do
  @moduledoc "Reads for `Beatgrid.Repertoire.Recommendation`."
  import Ecto.Query
  alias Beatgrid.Repertoire.Recommendation
  alias Beatgrid.Repo

  def list_by(opts \\ []) do
    opts
    |> Keyword.put_new(:order_by, desc: :inserted_at)
    |> Enum.reduce(Recommendation, &reduce_opt/2)
    |> Repo.all()
  end

  def count(opts \\ []) do
    opts |> Enum.reduce(Recommendation, &reduce_opt/2) |> Repo.aggregate(:count, :id)
  end

  defp reduce_opt({:genre_folder, k}, q), do: where(q, [r], r.genre_folder == ^k)
  defp reduce_opt({:track_id, id}, q), do: where(q, [r], r.track_id == ^id)
  defp reduce_opt({:source, s}, q), do: where(q, [r], r.source == ^s)
  defp reduce_opt({:status, s}, q), do: where(q, [r], r.status == ^s)
  defp reduce_opt({:statuses, ss}, q), do: where(q, [r], r.status in ^ss)
  defp reduce_opt({:artist, a}, q), do: where(q, [r], r.artist == ^a)
  defp reduce_opt({:song, s}, q), do: where(q, [r], r.song == ^s)

  defp reduce_opt({:same_artist, value}, query), do: same_text(query, :artist, value)
  defp reduce_opt({:same_song, value}, query), do: same_text(query, :song, value)

  defp reduce_opt({:preload, p}, q), do: preload(q, ^p)
  defp reduce_opt({:order_by, o}, q), do: order_by(q, ^o)

  defp reduce_opt({opt, value}, _q),
    do: raise(Beatgrid.Query.FilterError, field: opt, value: value)

  # PostgreSQL btrim defaults to ASCII space. Use the Unicode White_Space characters
  # on both inputs, including older rows that retained padding from the AI response.
  @whitespace "\t\n\v\f\r \u0085\u00A0\u1680" <>
                List.to_string(Enum.to_list(0x2000..0x200A)) <> "\u2028\u2029\u202F\u205F\u3000"

  defp same_text(query, field_name, value) do
    where(
      query,
      [r],
      fragment(
        "lower(btrim(?, ?)) = lower(btrim(?, ?))",
        field(r, ^field_name),
        ^@whitespace,
        type(^value, :string),
        ^@whitespace
      )
    )
  end
end
