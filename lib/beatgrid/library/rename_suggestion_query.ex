defmodule Beatgrid.Library.RenameSuggestionQuery do
  @moduledoc "All reads for `Beatgrid.Library.RenameSuggestion`."

  import Ecto.Query

  alias Beatgrid.Library.RenameSuggestion
  alias Beatgrid.Repo

  @type list_opt ::
          {:status, atom()}
          | {:statuses, [atom()]}
          | {:confidence, atom()}
          | {:ids, [Ecto.UUID.t()]}
          | {:track_ids, [Ecto.UUID.t()]}
          | {:genre_folder, String.t()}
          | {:preload, list()}
          | {:order_by, term()}

  @spec list_by([list_opt()]) :: [RenameSuggestion.t()]
  def list_by(opts \\ []) do
    opts
    |> Keyword.put_new(:order_by, asc: :from_rel_path)
    |> Enum.reduce(RenameSuggestion, &reduce_opt/2)
    |> Repo.all()
  end

  @spec count([list_opt()]) :: non_neg_integer()
  def count(opts \\ []) do
    opts
    |> Enum.reduce(RenameSuggestion, &reduce_opt/2)
    |> Repo.aggregate(:count, :id)
  end

  defp reduce_opt({:status, status}, q), do: where(q, [s], s.status == ^status)
  defp reduce_opt({:statuses, statuses}, q), do: where(q, [s], s.status in ^statuses)
  defp reduce_opt({:confidence, confidence}, q), do: where(q, [s], s.confidence == ^confidence)
  defp reduce_opt({:ids, ids}, q), do: where(q, [s], s.id in ^uuids(ids))
  defp reduce_opt({:track_ids, ids}, q), do: where(q, [s], s.track_id in ^uuids(ids))

  defp reduce_opt({:genre_folder, key}, q) do
    q
    |> join(:inner, [s], t in assoc(s, :track), as: :folder_track)
    |> where([folder_track: t], t.genre_folder == ^key)
  end

  defp reduce_opt({:preload, preloads}, q), do: preload(q, ^preloads)
  defp reduce_opt({:order_by, order}, q), do: order_by(q, ^order)

  defp reduce_opt({opt, value}, _q),
    do: raise(Beatgrid.Query.FilterError, field: opt, value: value)

  # Ids arrive from job args and UI selections: one that is not a UUID matches
  # nothing instead of failing the whole query on the cast.
  defp uuids(ids), do: Enum.filter(ids, &match?({:ok, _}, Ecto.UUID.cast(&1)))
end
