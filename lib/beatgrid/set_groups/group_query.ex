defmodule Beatgrid.SetGroups.GroupQuery do
  @moduledoc "Bulk reads for the planner. Do not load beat grids or transcripts for a duration summary."
  import Ecto.Query
  alias Beatgrid.Library.GenreFolder
  alias Beatgrid.Repo
  alias Beatgrid.SetGroups.Group
  alias Beatgrid.Sets.{RecSet, SetTrack}

  def list, do: Repo.all(from g in Group, order_by: [desc: g.updated_at, desc: g.id])

  def totals(ids) do
    Repo.all(
      from st in SetTrack,
        join: t in assoc(st, :track),
        where: st.rec_set_id in ^ids,
        group_by: st.rec_set_id,
        select:
          {st.rec_set_id,
           %{
             count: count(st.id),
             duration: coalesce(sum(t.duration_ms), 0),
             pending: count(st.id) - count(t.duration_ms),
             missing: filter(count(st.id), t.status != :present)
           }}
    )
    |> Map.new()
  end

  def get(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} when is_binary(id) -> Repo.get(Group, id)
      _ -> nil
    end
  end

  def lock(id), do: Repo.one(from g in Group, where: g.id == ^id, lock: "FOR UPDATE")

  @doc "Groups where the DJ gave this recording a style of its own."
  def styling(track_id) do
    Repo.all(
      from g in Group, where: not is_nil(g.styles[^track_id]), order_by: g.id, select: g.id
    )
  end

  def sources(ids) do
    names = Repo.all(from s in RecSet, where: s.id in ^ids, select: {s.id, s.name})

    tracks =
      from(st in SetTrack,
        join: t in assoc(st, :track),
        left_join: f in GenreFolder,
        on: f.key == t.genre_folder,
        where: st.rec_set_id in ^ids,
        order_by: [st.position, st.id],
        select: %{
          set_id: st.rec_set_id,
          id: t.id,
          title: coalesce(t.tag_title, t.filename),
          artist: t.tag_artist,
          status: t.status,
          duration_ms: t.duration_ms,
          style: coalesce(f.display_name, t.tag_genre),
          transition: st.transition,
          role: st.role
        }
      )
      |> Repo.all()
      |> Enum.group_by(& &1.set_id)

    Map.new(names, fn {id, name} -> {id, {name, Map.get(tracks, id, [])}} end)
  end
end
