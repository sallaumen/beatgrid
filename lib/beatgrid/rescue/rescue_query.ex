defmodule Beatgrid.Rescue.RescueQuery do
  @moduledoc "Read side of the Resgate census: integrity counts and damaged rows."

  import Ecto.Query

  alias Beatgrid.GroupSessions.Session
  alias Beatgrid.Library.Track
  alias Beatgrid.Repo
  alias Beatgrid.SetGroups.Group
  alias Beatgrid.Sets.SetTrack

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

  @doc "Named positions to be kept by the missing track, read only when comparing it."
  @spec seats(Ecto.UUID.t()) :: [{String.t(), pos_integer()}]
  def seats(id) do
    Repo.all(
      from st in SetTrack,
        join: s in assoc(st, :rec_set),
        where: st.track_id == ^id,
        order_by: [s.name, st.position],
        select: {s.name, st.position}
    )
  end

  @doc "IDs that cannot be retired without losing a seat, a saved queue entry or a group style."
  @spec assigned_ids([Ecto.UUID.t()]) :: MapSet.t(Ecto.UUID.t())
  def assigned_ids([]), do: MapSet.new()

  def assigned_ids(ids) do
    seats = from st in SetTrack, select: st.track_id
    slots = from s in Session, select: %{id: fragment("(unnest(?))->>'track_id'", s.slots)}
    styles = from g in Group, select: %{id: fragment("jsonb_object_keys(?)", g.styles)}

    from(t in Track,
      where: t.id in ^ids,
      where:
        t.id in subquery(seats) or
          fragment("?::text", t.id) in subquery(slots) or
          fragment("?::text", t.id) in subquery(styles),
      select: t.id
    )
    |> Repo.all()
    |> MapSet.new()
  end
end
