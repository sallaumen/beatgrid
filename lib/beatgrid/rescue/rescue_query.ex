defmodule Beatgrid.Rescue.RescueQuery do
  @moduledoc "Read side of the Resgate census: integrity counts and damaged rows."

  import Ecto.Query

  alias Beatgrid.Library.Track
  alias Beatgrid.Repo

  @doc "Present-track counts by integrity status (absent statuses omitted)."
  @spec integrity_counts() :: %{atom() => non_neg_integer()}
  def integrity_counts do
    Track
    |> where([t], t.status == :present)
    |> group_by([t], t.integrity_status)
    |> select([t], {t.integrity_status, count()})
    |> Repo.all()
    |> Map.new()
  end

  @doc "Present tracks whose file is gone or no longer decodes, worst first."
  @spec damaged() :: [Track.t()]
  def damaged do
    Track
    |> where([t], t.status == :present)
    |> where([t], t.integrity_status in [:missing_file, :corrupt])
    |> order_by([t], asc: t.integrity_status, asc: t.rel_path)
    |> Repo.all()
  end

  @doc "When the present library last had a file checked, or nil before any check."
  @spec last_checked_at() :: DateTime.t() | nil
  def last_checked_at do
    Track
    |> where([t], t.status == :present)
    |> select([t], max(t.integrity_checked_at))
    |> Repo.one()
  end

  @doc "How many present tracks got a verdict at or after `started_at`."
  @spec checked_since(DateTime.t()) :: non_neg_integer()
  def checked_since(started_at) do
    Track
    |> where([t], t.status == :present and t.integrity_checked_at >= ^started_at)
    |> Repo.aggregate(:count)
  end

  @doc "Present tracks that share a normalized title with any of `tracks`."
  @spec twins([Track.t()]) :: [Track.t()]
  def twins(tracks) do
    titles = for %{norm_title: title} <- tracks, title not in [nil, ""], uniq: true, do: title

    Track
    |> where([t], t.status == :present and t.norm_title in ^titles)
    |> order_by([t], asc: t.rel_path)
    |> Repo.all()
  end
end
