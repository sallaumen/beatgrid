defmodule Beatgrid.Organization.MoveSuggestionQuery do
  @moduledoc "All reads for `Beatgrid.Organization.MoveSuggestion`."

  import Ecto.Query

  alias Beatgrid.Organization.MoveSuggestion
  alias Beatgrid.Repo

  @type list_opt ::
          {:status, atom()}
          | {:statuses, [atom()]}
          | {:source, atom()}
          | {:confidence_min, number()}
          | {:ids, [Ecto.UUID.t()]}
          | {:track_ids, [Ecto.UUID.t()]}
          | {:to_genre_folder, String.t()}
          | {:from_genre_folder, String.t() | nil}
          | {:batch_id, Ecto.UUID.t()}
          | {:preload, list()}

  @doc "Distinct `to_genre_folder` keys across pending suggestions."
  @spec pending_to_folders() :: [String.t()]
  def pending_to_folders do
    MoveSuggestion
    |> where([s], s.status == :pending)
    |> distinct(true)
    |> select([s], s.to_genre_folder)
    |> Repo.all()
  end

  @doc """
  Pending suggestions of one source counted by the folder they would enter and by
  the folder their track sits in today (`nil` = no folder yet).
  """
  @spec pending_flow(atom()) :: %{
          entering: %{String.t() => pos_integer()},
          leaving: %{(String.t() | nil) => pos_integer()}
        }
  def pending_flow(source) do
    rows =
      MoveSuggestion
      |> join(:inner, [s], t in assoc(s, :track))
      |> where([s], s.status == :pending and s.source == ^source)
      |> group_by([s, t], [t.genre_folder, s.to_genre_folder])
      |> select([s, t], {t.genre_folder, s.to_genre_folder, count(s.id)})
      |> Repo.all()

    %{entering: sum_by_folder(rows, 1), leaving: sum_by_folder(rows, 0)}
  end

  defp sum_by_folder(rows, position) do
    Enum.reduce(rows, %{}, fn row, acc ->
      Map.update(acc, elem(row, position), elem(row, 2), &(&1 + elem(row, 2)))
    end)
  end

  @spec list_by([list_opt()]) :: [MoveSuggestion.t()]
  def list_by(opts \\ []) do
    opts
    |> Keyword.put_new(:order_by, asc: :inserted_at)
    |> Enum.reduce(MoveSuggestion, &reduce_opt/2)
    |> Repo.all()
  end

  @spec count([list_opt()]) :: non_neg_integer()
  def count(opts \\ []) do
    opts
    |> Enum.reduce(MoveSuggestion, &reduce_opt/2)
    |> Repo.aggregate(:count, :id)
  end

  defp reduce_opt({:status, status}, q), do: where(q, [s], s.status == ^status)
  defp reduce_opt({:statuses, statuses}, q), do: where(q, [s], s.status in ^statuses)
  defp reduce_opt({:source, source}, q), do: where(q, [s], s.source == ^source)
  defp reduce_opt({:confidence_min, min}, q), do: where(q, [s], s.confidence >= ^min)

  # A selection id that is not a UUID matches nothing instead of failing the cast.
  defp reduce_opt({:ids, ids}, q) do
    ids = Enum.filter(ids, &match?({:ok, _}, Ecto.UUID.cast(&1)))
    where(q, [s], s.id in ^ids)
  end

  defp reduce_opt({:track_ids, ids}, q), do: where(q, [s], s.track_id in ^ids)

  defp reduce_opt({:to_genre_folder, folder}, q),
    do: where(q, [s], s.to_genre_folder == ^folder)

  # Where the track sits today, which is the folder the move would take it out of.
  defp reduce_opt({:from_genre_folder, folder}, q) do
    q = join(q, :inner, [s], t in assoc(s, :track), as: :from_track)

    if is_nil(folder),
      do: where(q, [from_track: t], is_nil(t.genre_folder)),
      else: where(q, [from_track: t], t.genre_folder == ^folder)
  end

  defp reduce_opt({:batch_id, batch_id}, q), do: where(q, [s], s.batch_id == ^batch_id)
  defp reduce_opt({:preload, preloads}, q), do: preload(q, ^preloads)
  defp reduce_opt({:order_by, order}, q), do: order_by(q, ^order)

  defp reduce_opt({opt, value}, _q),
    do: raise(Beatgrid.Query.FilterError, field: opt, value: value)
end
