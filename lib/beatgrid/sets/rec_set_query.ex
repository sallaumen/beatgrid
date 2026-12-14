defmodule Beatgrid.Sets.RecSetQuery do
  @moduledoc "All reads for `Beatgrid.Sets.RecSet` and its ordered tracks."

  import Ecto.Query

  alias Beatgrid.Library.Track
  alias Beatgrid.Repo
  alias Beatgrid.Sets.{RecSet, SetTrack}

  @spec list() :: [RecSet.t()]
  def list, do: Repo.all(from s in RecSet, order_by: [desc: s.inserted_at])

  @doc "Opening recording title by set ID, using the filename when no title is tagged."
  @spec opening_titles([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => String.t()}
  def opening_titles([]), do: %{}

  def opening_titles(ids) do
    from(st in SetTrack,
      join: track in assoc(st, :track),
      where: st.rec_set_id in ^ids,
      distinct: st.rec_set_id,
      order_by: [asc: st.rec_set_id, asc: st.position],
      select:
        {st.rec_set_id, coalesce(fragment("NULLIF(?, '')", track.tag_title), track.filename)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @spec get(Ecto.UUID.t()) :: RecSet.t() | nil
  def get(id), do: Repo.get(RecSet, id)

  @spec count(Ecto.UUID.t()) :: non_neg_integer()
  def count(set_id) do
    SetTrack |> where([st], st.rec_set_id == ^set_id) |> Repo.aggregate(:count, :id)
  end

  @doc "Highest occupied position (0 for an empty set) — deletions may leave holes, so count is not it."
  @spec max_position(Ecto.UUID.t()) :: non_neg_integer()
  def max_position(set_id) do
    SetTrack
    |> where([st], st.rec_set_id == ^set_id)
    |> Repo.aggregate(:max, :position)
    |> Kernel.||(0)
  end

  @doc "Row-locks the set for the current transaction, serializing concurrent membership writes."
  @spec lock(Ecto.UUID.t()) :: RecSet.t() | nil
  def lock(set_id) do
    RecSet
    |> where([s], s.id == ^set_id)
    |> lock("FOR UPDATE")
    |> Repo.one()
  end

  @doc "Locks both source sets in the same order even when two merges start from opposite sides."
  @spec lock_sources([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => RecSet.t()}
  def lock_sources(ids) do
    from(s in RecSet, where: s.id in ^ids, order_by: s.id, lock: "FOR UPDATE")
    |> Repo.all()
    |> Map.new(&{&1.id, &1})
  end

  @doc "The union of both sources, including unavailable recordings still in a set."
  @spec merge_tracks([Ecto.UUID.t()]) :: [Track.t()]
  def merge_tracks(ids) do
    members = from(st in SetTrack, where: st.rec_set_id in ^ids, select: st.track_id)

    from(t in Track,
      where: t.id in subquery(members),
      order_by: t.id,
      lock: "FOR KEY SHARE",
      preload: [:soundcharts_song]
    )
    |> Repo.all()
  end

  @doc "IDs and names of the other sets whose playlist filenames are reserved."
  @spec other_export_names(Ecto.UUID.t()) :: [{Ecto.UUID.t(), String.t()}]
  def other_export_names(set_id) do
    RecSet |> where([s], s.id != ^set_id) |> select([s], {s.id, s.name}) |> Repo.all()
  end

  @doc "The set's tracks, in position order, with the soundcharts song preloaded."
  @spec ordered_tracks(Ecto.UUID.t()) :: [Beatgrid.Library.Track.t()]
  def ordered_tracks(set_id) do
    SetTrack
    |> where([st], st.rec_set_id == ^set_id)
    |> order_by([st], asc: st.position)
    |> preload(track: :soundcharts_song)
    |> Repo.all()
    |> Enum.map(& &1.track)
  end

  @doc "The opener, with the same song preload as the whole queue."
  @spec first_track(Ecto.UUID.t()) :: Beatgrid.Library.Track.t() | nil
  def first_track(set_id), do: Repo.one(ordered_candidate(set_id))

  @doc "The first member following the current track, including across gaps in stored positions."
  @spec next_track(Ecto.UUID.t(), Ecto.UUID.t()) :: Beatgrid.Library.Track.t() | nil
  def next_track(set_id, track_id), do: following_track(ordered_candidate(set_id), track_id)

  @doc "The next present member after the current track, including across unavailable members."
  @spec next_present_track(Ecto.UUID.t(), Ecto.UUID.t()) :: Track.t() | nil
  def next_present_track(set_id, track_id) do
    set_id
    |> ordered_candidate()
    |> where([track], track.status == :present)
    |> following_track(track_id)
  end

  defp following_track(candidates, track_id) do
    case Ecto.UUID.cast(track_id) do
      :error ->
        nil

      {:ok, uuid} ->
        candidates
        |> join(:inner, [seat: st], current in SetTrack,
          on:
            current.rec_set_id == st.rec_set_id and current.track_id == ^uuid and
              current.position < st.position
        )
        |> Repo.one()
    end
  end

  defp ordered_candidate(set_id) do
    from(track in Track,
      join: st in SetTrack,
      as: :seat,
      on: st.track_id == track.id,
      left_join: song in assoc(track, :soundcharts_song),
      where: st.rec_set_id == ^set_id,
      order_by: st.position,
      limit: 1,
      select: track,
      preload: [soundcharts_song: song]
    )
  end

  @doc "The set's entries (track + section role + incoming transition) in position order."
  @spec ordered_entries(Ecto.UUID.t()) :: [
          %{
            track: Beatgrid.Library.Track.t(),
            role: String.t() | nil,
            position: integer(),
            transition: map() | nil
          }
        ]
  def ordered_entries(set_id) do
    SetTrack
    |> where([st], st.rec_set_id == ^set_id)
    |> order_by([st], asc: st.position)
    |> preload(track: :soundcharts_song)
    |> Repo.all()
    |> Enum.map_reduce({1, nil}, fn row, {ordinal, previous} ->
      transition = SetTrack.bind_legacy_learning(row.transition, previous)
      entry = %{track: row.track, role: row.role, position: ordinal, transition: transition}
      {entry, {ordinal + 1, row.track_id}}
    end)
    |> elem(0)
  end

  @doc "Every set's incoming-transition decisions in playing order, keyed by set id."
  @spec transitions_by_set() :: %{Ecto.UUID.t() => [map() | nil]}
  def transitions_by_set do
    from(st in SetTrack,
      order_by: [asc: st.rec_set_id, asc: st.position],
      select: {st.rec_set_id, st.transition}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc "Set-track rows in position order."
  @spec rows(Ecto.UUID.t()) :: [SetTrack.t()]
  def rows(set_id), do: set_id |> ordered_rows() |> Repo.all()

  @doc "Locks the ordered members during an edit, including against library deletions that cascade into the set."
  @spec lock_rows(Ecto.UUID.t()) :: [SetTrack.t()]
  def lock_rows(set_id), do: set_id |> ordered_rows() |> lock("FOR NO KEY UPDATE") |> Repo.all()

  defp ordered_rows(set_id) do
    SetTrack
    |> where([st], st.rec_set_id == ^set_id)
    |> order_by([st], asc: st.position)
  end

  @doc "Track ids excluded by a selection of other sets; empty or missing selections are ignored."
  @spec cross_set_track_ids([Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  def cross_set_track_ids(set_ids) when is_list(set_ids),
    do: set_ids |> Enum.reject(&is_nil/1) |> track_ids_in()

  def cross_set_track_ids(_), do: []

  @doc "Distinct track ids that appear in ANY of the given sets (cross-set dedup)."
  @spec track_ids_in([Ecto.UUID.t()]) :: [Ecto.UUID.t()]
  def track_ids_in([]), do: []

  def track_ids_in(set_ids) do
    ids = for id <- set_ids, {:ok, uuid} <- [Ecto.UUID.cast(id)], do: uuid

    SetTrack
    |> where([st], st.rec_set_id in ^ids)
    |> distinct([st], st.track_id)
    |> select([st], st.track_id)
    |> Repo.all()
  end

  @doc "The membership row of `track_id` in `set_id` — raises if it isn't a member."
  @spec row!(Ecto.UUID.t(), Ecto.UUID.t()) :: SetTrack.t()
  def row!(set_id, track_id),
    do: Repo.get_by!(SetTrack, rec_set_id: set_id, track_id: track_id)

  @doc "The membership row of `track_id` in `set_id`, or an error for a stale reference."
  @spec fetch_row(Ecto.UUID.t(), Ecto.UUID.t()) :: {:ok, SetTrack.t()} | {:error, :not_a_member}
  def fetch_row(set_id, track_id) do
    case Repo.get_by(SetTrack, rec_set_id: set_id, track_id: track_id) do
      nil -> {:error, :not_a_member}
      row -> {:ok, row}
    end
  end

  @doc "Locks a single set membership while editing its incoming transition."
  @spec lock_row(Ecto.UUID.t(), Ecto.UUID.t()) :: SetTrack.t() | nil
  def lock_row(set_id, track_id) do
    SetTrack
    |> where([st], st.rec_set_id == ^set_id and st.track_id == ^track_id)
    |> lock("FOR NO KEY UPDATE")
    |> Repo.one()
  end

  @doc "Every membership row pointing at `track_id`, across all sets."
  @spec rows_for_track(Ecto.UUID.t()) :: [SetTrack.t()]
  def rows_for_track(track_id),
    do: SetTrack |> where([st], st.track_id == ^track_id) |> Repo.all()

  @doc "Every seat of every set with its track's length: what the set list summarizes."
  @spec seats() :: [
          %{rec_set_id: Ecto.UUID.t(), track_id: Ecto.UUID.t(), duration_ms: integer() | nil}
        ]
  def seats do
    # shortcut: every seat is read and grouped in memory (about a thousand rows);
    # aggregate in SQL if the set list ever becomes slow.
    SetTrack
    |> join(:inner, [st], t in assoc(st, :track))
    |> select([st, t], %{
      rec_set_id: st.rec_set_id,
      track_id: st.track_id,
      duration_ms: t.duration_ms
    })
    |> Repo.all()
  end

  @doc "Names of the sets each track sits in: `%{track_id => [name]}` (absent when in none)."
  @spec names_by_track([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => [String.t()]}
  def names_by_track([]), do: %{}

  def names_by_track(track_ids) do
    from(st in SetTrack,
      join: s in assoc(st, :rec_set),
      where: st.track_id in ^track_ids,
      order_by: s.name,
      select: {st.track_id, s.name}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc "Sets holding seats that point at non-present tracks: `%{rec_set_id => count}`."
  @spec broken_seat_counts() :: %{Ecto.UUID.t() => non_neg_integer()}
  def broken_seat_counts do
    SetTrack
    |> join(:inner, [st], t in assoc(st, :track))
    |> where([_st, t], t.status != :present)
    |> group_by([st], st.rec_set_id)
    |> select([st], {st.rec_set_id, count()})
    |> Repo.all()
    |> Map.new()
  end
end
