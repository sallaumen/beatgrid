defmodule Beatgrid.Library.GenreFolderQuery do
  @moduledoc "All reads for `Beatgrid.Library.GenreFolder`."

  import Ecto.Query

  alias Beatgrid.Library.{GenreFolder, Track}
  alias Beatgrid.Repo

  @spec list() :: [GenreFolder.t()]
  def list do
    GenreFolder
    |> order_by([g], asc: g.sort_order, asc: g.display_name)
    |> Repo.all()
  end

  @spec get_by_key(String.t()) :: GenreFolder.t() | nil
  def get_by_key(key), do: Repo.get_by(GenreFolder, key: key)

  @spec next_sort_order() :: integer()
  def next_sort_order do
    case Repo.aggregate(GenreFolder, :max, :sort_order) do
      nil -> 0
      max -> max + 1
    end
  end

  @spec has_tracks?(String.t()) :: boolean()
  def has_tracks?(key), do: Repo.exists?(from t in Track, where: t.genre_folder == ^key)

  @spec keys_with_tracks() :: [String.t()]
  def keys_with_tracks do
    from(t in Track,
      where: not is_nil(t.genre_folder),
      distinct: true,
      select: t.genre_folder
    )
    |> Repo.all()
  end
end
