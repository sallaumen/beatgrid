defmodule Beatgrid.SetGroups do
  @moduledoc "Reusable night plans. Edits change references and overrides only, never library files."
  alias Beatgrid.{Error, Repo, Sets}
  alias Beatgrid.SetGroups.{Group, GroupQuery, Plan}

  defdelegate list(), to: GroupQuery

  @doc "Lightweight totals for the chooser. Repeated blocks count each time."
  def choices do
    groups = list()
    ids = groups |> Enum.flat_map(& &1.blocks) |> Enum.map(& &1["set_id"]) |> Enum.uniq()
    totals = GroupQuery.totals(ids)

    Enum.map(groups, fn group ->
      sources = Enum.map(group.blocks, & &1["set_id"])
      rows = sources |> Enum.map(&totals[&1]) |> Enum.reject(&is_nil/1)

      %{
        id: group.id,
        name: group.name,
        sources: sources,
        count: Enum.sum_by(rows, & &1.count),
        duration_ms: Enum.sum_by(rows, & &1.duration),
        pending: Enum.any?(rows, &(&1.pending > 0)),
        ready:
          rows != [] and length(rows) == length(sources) and Enum.all?(rows, &(&1.missing == 0))
      }
    end)
  end

  def plan(%Group{} = group) do
    ids = Enum.map(group.blocks, & &1["set_id"])
    Plan.build(group, GroupQuery.sources(ids))
  end

  def plan(id) do
    if group = GroupQuery.get(id), do: plan(group)
  end

  def create(name, :planner) do
    %Group{} |> Group.changeset(%{name: String.trim(name)}) |> Repo.insert() |> notify()
  end

  def create_with_set(name, id, :planner) do
    with {:ok, uuid} when is_binary(uuid) <- Ecto.UUID.cast(id),
         %{} = source <- Sets.get(uuid) do
      %Group{}
      |> Group.changeset(%{name: String.trim(name), blocks: [reference(source, [], nil)]})
      |> Repo.insert()
      |> notify()
    else
      _ -> invalid()
    end
  end

  def rename(id, name, :planner), do: edit(id, fn _ -> %{name: String.trim(name)} end)

  def link(id, source_id, minutes, :planner) do
    with {:ok, uuid} when is_binary(uuid) <- Ecto.UUID.cast(source_id),
         %{} = source <- Sets.get(uuid),
         true <- valid_minutes?(minutes) do
      edit(id, fn group ->
        %{blocks: group.blocks ++ [reference(source, group.blocks, minutes)]}
      end)
    else
      _ -> invalid()
    end
  end

  defp reference(source, blocks, minutes) do
    used = Enum.map(blocks, & &1["color"])
    color = Enum.find(0..6, rem(length(used), 7), &(&1 not in used))

    %{
      "id" => Uniq.UUID.uuid7(),
      "name" => source.name,
      "set_id" => source.id,
      "minutes" => minutes,
      "color" => color
    }
  end

  def target(id, block_id, minutes, :planner) do
    if valid_minutes?(minutes) do
      change_block(id, block_id, fn blocks, index ->
        List.update_at(blocks, index, &Map.put(&1, "minutes", minutes))
      end)
    else
      invalid()
    end
  end

  def move(id, block_id, position, :planner) do
    change_block(id, block_id, fn blocks, index ->
      if is_integer(position) and position in 1..length(blocks) do
        {block, rest} = List.pop_at(blocks, index)
        List.insert_at(rest, position - 1, block)
      end
    end)
  end

  def unlink(id, block_id, :planner), do: change_block(id, block_id, &List.delete_at/2)

  def style(id, track_id, name, :planner) do
    name = String.trim(name)

    edit(id, fn group ->
      if String.length(name) <= 80 and member?(group, track_id) do
        %{styles: change_style(group.styles, track_id, name)}
      end
    end)
  end

  defp change_style(styles, track_id, ""), do: Map.delete(styles, track_id)
  defp change_style(styles, track_id, name), do: Map.put(styles, track_id, name)

  @doc "The copy that replaced a recording inherits its group style, unless it has its own."
  def adopt_style(from_id, to_id) do
    Enum.each(GroupQuery.styling(from_id), fn id ->
      {:ok, _} =
        edit(id, fn group ->
          {style, styles} = Map.pop(group.styles, from_id)
          %{styles: Map.put_new(styles, to_id, style)}
        end)
    end)
  end

  defp member?(group, track_id) do
    Enum.any?(plan(group).blocks, fn block -> Enum.any?(block.tracks, &(&1.id == track_id)) end)
  end

  defp valid_minutes?(minutes),
    do: is_nil(minutes) or (is_integer(minutes) and minutes in 1..1440)

  defp change_block(id, block_id, action) do
    edit(id, fn group ->
      with index when is_integer(index) <- Enum.find_index(group.blocks, &(&1["id"] == block_id)),
           blocks when is_list(blocks) <- action.(group.blocks, index) do
        %{blocks: blocks}
      end
    end)
  end

  defp edit(id, fun) do
    Repo.transact(fn ->
      with %Group{} = group <- GroupQuery.lock(id), %{} = attrs <- fun.(group) do
        group |> Group.changeset(attrs) |> Repo.update()
      else
        _ -> invalid()
      end
    end)
    |> notify()
  end

  defp invalid, do: {:error, Error.new(:invalid_group, "Invalid or stale group selection")}

  @doc "Listen for Beatgrid.Events.group_changed/0."
  def subscribe, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, "groups")

  defp notify({:ok, group} = result) do
    Phoenix.PubSub.broadcast_from(Beatgrid.PubSub, self(), "groups", {:group_changed, group.id})
    result
  end

  defp notify(error), do: error
end
