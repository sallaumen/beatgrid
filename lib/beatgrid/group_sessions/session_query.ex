defmodule Beatgrid.GroupSessions.SessionQuery do
  @moduledoc "Hydrate current library metadata in bulk while keeping the performance order."
  import Ecto.Query
  alias Beatgrid.GroupSessions.Session
  alias Beatgrid.Library.Track
  alias Beatgrid.Repo

  # Slots are JSON with no foreign key: a recording deleted from the library stays in them.
  defmacrop surviving_count(slots) do
    quote do
      fragment(
        "(SELECT count(*) FROM unnest(?) slot JOIN tracks t ON t.id = (slot->>'track_id')::uuid)",
        unquote(slots)
      )
    end
  end

  def get(id), do: Repo.get(Session, id)
  def lock(id), do: Repo.one(from s in Session, where: s.id == ^id, lock: "FOR UPDATE")

  def latest do
    Repo.all(
      from s in Session,
        where: not is_nil(s.group_id),
        distinct: s.group_id,
        order_by: [asc: s.group_id, desc: s.updated_at, desc: s.id],
        select: {s.group_id, %{id: s.id, name: s.name, count: surviving_count(s.slots)}}
    )
    |> Map.new()
  end

  def list(group_id) do
    Repo.all(
      from s in Session,
        where: s.group_id == ^group_id,
        order_by: [desc: s.inserted_at, desc: s.id],
        select: %{
          id: s.id,
          name: s.name,
          created: s.inserted_at,
          count: surviving_count(s.slots)
        }
    )
  end

  @doc "Sessions with this recording in any slot."
  def holding(track_id) do
    Repo.all(
      from s in Session,
        where:
          fragment(
            "EXISTS (SELECT 1 FROM unnest(?) slot WHERE slot->>'track_id' = ?)",
            s.slots,
            ^track_id
          ),
        order_by: s.id
    )
  end

  @doc "The slots `entries/1` shows, so an ordinal means the same place on screen and in an edit."
  def surviving(slots) do
    ids = Enum.map(slots, & &1["track_id"])
    found = MapSet.new(Repo.all(from t in Track, where: t.id in ^ids, select: t.id))
    Enum.filter(slots, &(&1["track_id"] in found))
  end

  def entries(%Session{id: id}) do
    case get(id) do
      nil -> []
      session -> project(session.slots)
    end
  end

  defp project(slots) do
    ids = Enum.map(slots, & &1["track_id"])

    tracks =
      from(t in Track, where: t.id in ^ids, preload: [:soundcharts_song])
      |> Repo.all()
      |> Map.new(&{&1.id, &1})

    slots
    |> Enum.filter(&Map.has_key?(tracks, &1["track_id"]))
    |> Enum.with_index(1)
    |> Enum.map_reduce(nil, fn {slot, pos}, prev ->
      track = Session.tag(tracks[slot["track_id"]], Session.key(slot))

      entry = %{
        track: track,
        position: pos,
        role: slot["role"],
        block: slot["block"],
        transition: if(prev == slot["from"], do: slot["transition"])
      }

      {entry, slot["id"]}
    end)
    |> elem(0)
  end
end
