defmodule Beatgrid.Imports.PlaylistImportQuery do
  @moduledoc "Looks up an imported playlist and the sets awaiting a confirmed video."
  import Ecto.Query
  alias Beatgrid.Imports.PlaylistImport
  alias Beatgrid.Repo

  @spec for_source(String.t()) :: Beatgrid.Sets.RecSet.t() | nil
  def for_source(url) do
    Repo.one(
      from i in PlaylistImport, join: s in assoc(i, :set), where: i.source_url == ^url, select: s
    )
  end

  @spec get(Ecto.UUID.t()) :: struct() | nil
  def get(id), do: Repo.get(PlaylistImport, id)

  @spec linked_sources([String.t()]) :: %{String.t() => Ecto.UUID.t()}
  def linked_sources([]), do: %{}

  def linked_sources(urls) do
    from(i in PlaylistImport, where: i.source_url in ^urls, select: {i.source_url, i.set_id})
    |> Repo.all()
    |> Map.new()
  end

  @spec receipt(Ecto.UUID.t()) :: map() | nil
  def receipt(id) do
    Repo.one(
      from i in PlaylistImport,
        join: s in assoc(i, :set),
        where: i.set_id == ^id,
        select: %{id: s.id, name: s.name, url: i.source_url, rows: i.manifest}
    )
    |> case do
      nil ->
        nil

      %{rows: %{"rows" => rows}} = receipt ->
        receipt
        |> Map.delete(:rows)
        |> Map.merge(%{
          total: length(rows),
          ready: Enum.count(rows, &Map.has_key?(&1, "track_id"))
        })
    end
  end

  @spec waiting(String.t()) :: [Ecto.UUID.t()]
  def waiting(video_id) do
    pending = %{"rows" => [%{"video_id" => video_id}]}

    Repo.all(
      from i in PlaylistImport,
        where: fragment("? @> ?", i.manifest, type(^pending, :map)),
        order_by: i.set_id,
        select: i.set_id
    )
  end

  @spec lock_source(String.t()) :: :ok
  def lock_source(url) do
    Repo.query!(
      "SELECT pg_advisory_xact_lock(hashtext('beatgrid:playlist-import'), hashtext($1))",
      [url]
    )

    :ok
  end
end
