defmodule Beatgrid.GroupSessions do
  @moduledoc "Isolated running orders. Lock one session per edit, never write back into linked sets."
  alias Beatgrid.{Error, Repo, SetGroups, Sets}
  alias Beatgrid.GroupSessions.{Session, SessionQuery}
  alias Beatgrid.Library.Track
  alias Beatgrid.SetGroups.GroupQuery
  alias Beatgrid.Sets.RecSetQuery

  defdelegate get(id), to: SessionQuery
  defdelegate list(group_id), to: SessionQuery
  defdelegate latest(), to: SessionQuery
  defdelegate entries(session), to: SessionQuery

  @doc "Listen for Beatgrid.Events.group_sessions_changed/0 after a committed queue change."
  def subscribe, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, "group_sessions")

  defp notify({:ok, _} = result, group_id) when is_binary(group_id) do
    Phoenix.PubSub.broadcast_from(
      Beatgrid.PubSub,
      self(),
      "group_sessions",
      {:group_sessions_changed, group_id}
    )

    result
  end

  defp notify(result, _), do: result

  def start(group_id, origin) when origin in [:planner, :booth] do
    Repo.transact(fn ->
      with %{} = group <- GroupQuery.lock(group_id),
           ids = Enum.map(group.blocks, & &1["set_id"]),
           _locked = RecSetQuery.lock_sources(Enum.uniq(ids)),
           %{ready: true, missing: 0} = plan <- SetGroups.plan(group) do
        slots = plan.blocks |> Enum.with_index(1) |> Enum.flat_map(&snapshot/1)
        save(group_id, group.name, slots, nil)
      else
        _ -> failure(:incomplete_group)
      end
    end)
    |> notify(group_id)
  end

  defp snapshot({block, number}) do
    label = %{"number" => number, "name" => block.name, "color" => block.color}

    block.tracks
    |> Enum.map_reduce(nil, fn row, from ->
      slot = %{
        "id" => Uniq.UUID.uuid7(),
        "track_id" => row.id,
        "role" => row.role,
        "transition" => if(from, do: row.transition),
        "from" => from,
        "block" => label
      }

      {slot, slot["id"]}
    end)
    |> elem(0)
  end

  def copy(%Session{id: id}, :booth) do
    case get(id) do
      %Session{} = session ->
        save(
          session.group_id,
          Sets.RecSet.copy_name(session.name),
          session.slots,
          session.fx_profile
        )
        |> notify(session.group_id)

      nil ->
        failure(:missing_session)
    end
  end

  defp save(group_id, name, slots, profile) do
    %Session{}
    |> Session.changeset(%{group_id: group_id, name: name, slots: slots, fx_profile: profile})
    |> Repo.insert()
  end

  # The booth keeps the struct it opened. Compare with the row, or Ecto sees no change to save.
  def profile(%Session{id: id}, profile, :booth) do
    Repo.transact(fn ->
      with %Session{} = session <- SessionQuery.lock(id),
           changeset = Session.changeset(session, %{fx_profile: profile}),
           {:ok, saved} <- Repo.update(changeset) do
        {:ok, saved.fx_profile}
      else
        nil -> failure(:missing_session)
        error -> error
      end
    end)
  end

  def move(session, key, position, order \\ :unchecked, :booth) do
    edit(session, order, fn slots ->
      with index when is_integer(index) <- index_for(slots, key),
           true <- position in 1..length(slots) do
        {slot, rest} = List.pop_at(slots, index)
        {:ok, List.insert_at(rest, position - 1, slot), position}
      else
        _ -> failure(:invalid_position)
      end
    end)
  end

  def remove(session, track, order \\ :unchecked, :booth) do
    edit(session, order, fn slots ->
      case index_for(slots, Track.playback_id(track)) do
        nil ->
          failure(:stale_order)

        index ->
          {slot, rest} = List.pop_at(slots, index)

          undo = %{
            entry: %{slot: slot, track: track, position: index + 1},
            order: Enum.map(rest, &Session.key/1)
          }

          {:ok, rest, undo}
      end
    end)
  end

  def restore(session, seat, order, :booth) do
    result =
      edit(session, order, fn slots ->
        {:ok, List.insert_at(slots, seat.position - 1, seat.slot), :restored}
      end)

    with {:ok, :restored} <- result, do: :ok
  end

  def replace(session, old, new, position, :booth) do
    edit(session, fn slots ->
      if index_for(slots, Track.playback_id(old)) == position - 1 do
        slot = Enum.at(slots, position - 1)
        next = %{slot | "id" => Uniq.UUID.uuid7(), "track_id" => new.id, "transition" => nil}
        {:ok, List.replace_at(slots, position - 1, next), next}
      else
        failure(:stale_order)
      end
    end)
  end

  @doc """
  Adds a request at the end, at an ordinal or as the Próxima: right after the slot on
  air or, when that one is not in the queue, after its nearest surviving predecessor.
  """
  def add(session, track, place, pointer, predecessors, :booth) do
    {target, order} =
      case place do
        {:next, order} -> {:next, order}
        other -> {other, :unchecked}
      end

    edit(session, order, fn slots ->
      position = insert_position(slots, target, [pointer | predecessors || []])

      if position in 1..(length(slots) + 1) do
        slot = %{
          "id" => Uniq.UUID.uuid7(),
          "track_id" => track.id,
          "transition" => nil,
          "block" => %{"name" => "Pedido", "number" => 0, "color" => 6}
        }

        {:ok, List.insert_at(slots, position - 1, slot), Session.tag(track, Session.key(slot))}
      else
        failure(:invalid_position)
      end
    end)
  end

  defp insert_position(slots, :end, _), do: length(slots) + 1

  defp insert_position(slots, :next, anchors),
    do: Enum.find_value(anchors, -1, &index_for(slots, &1)) + 2

  defp insert_position(_, position, _), do: position

  @doc "Every saved queue plays the copy that replaced a recording, from the same slots."
  def adopt_track(from_id, to_id) do
    Enum.each(SessionQuery.holding(from_id), fn session ->
      {:ok, _} =
        edit(session, fn slots -> {:ok, Enum.map(slots, &repoint(&1, from_id, to_id)), :ok} end)
    end)
  end

  defp repoint(%{"track_id" => from_id} = slot, from_id, to_id), do: %{slot | "track_id" => to_id}
  defp repoint(slot, _from_id, _to_id), do: slot

  defp index_for(slots, key), do: Enum.find_index(slots, &(Session.key(&1) == key))

  defp check_order(_slots, :unchecked), do: :ok

  defp check_order(slots, order) do
    if Enum.map(slots, &Session.key/1) == order, do: :ok, else: failure(:stale_order)
  end

  defp edit(%Session{id: id, group_id: group_id}, order \\ :unchecked, change) do
    result =
      Repo.transact(fn ->
        with %Session{} = session <- SessionQuery.lock(id),
             current = SessionQuery.surviving(session.slots),
             :ok <- check_order(current, order),
             {:ok, slots, value} <- change.(current),
             {:ok, _} <- session |> Session.changeset(%{slots: slots}) |> Repo.update() do
          {:ok, value}
        else
          nil -> failure(:missing_session)
          error -> error
        end
      end)

    if match?({:ok, _}, result), do: Sets.broadcast_set_changed(id)
    notify(result, group_id)
  end

  defp failure(code),
    do: {:error, Error.new(code, "The performance queue is unavailable or has changed")}
end
