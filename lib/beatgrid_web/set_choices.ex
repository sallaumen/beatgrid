defmodule BeatgridWeb.SetChoices do
  @moduledoc "Recognizable labels for same-name sets in the editor and booth pickers."
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1]
  alias Beatgrid.Sets
  alias BeatgridWeb.UI.Format

  def refresh(socket) do
    groups =
      socket.assigns.sets
      |> Enum.group_by(&name_key/1)
      |> Map.values()
      |> Enum.reject(&match?([_], &1))

    ids = for group <- groups, set <- group, do: set.id
    openings = Sets.opening_titles(ids)
    details = Map.new(Enum.flat_map(groups, &labels(&1, openings)))
    socket |> subscribe(ids) |> assign(:set_details, details)
  end

  @doc "A picker label: the set name, plus its distinguishing detail when it has a namesake."
  def label(set, details) do
    if detail = details[set.id], do: "#{set.name} · #{detail}", else: set.name
  end

  def subscribe(socket, ids) do
    if connected?(socket) do
      subscribed = socket.assigns.subscribed_sets
      for id <- ids, not MapSet.member?(subscribed, id), do: Sets.subscribe_set(id)
      assign(socket, :subscribed_sets, Enum.into(ids, subscribed))
    else
      socket
    end
  end

  defp name_key(set) do
    set.name |> String.normalize(:nfc) |> String.downcase() |> String.split() |> Enum.join(" ")
  end

  defp labels(sets, openings) do
    choices =
      Enum.map(sets, fn set ->
        opening = openings[set.id]
        detail = if opening, do: "Abre com " <> opening, else: "Sem faixas"
        {set, detail}
      end)

    choices
    |> Enum.group_by(fn {_set, detail} -> detail end)
    |> Enum.flat_map(fn
      {detail, [{set, _}]} -> [{set.id, detail}]
      {detail, tied} -> dated_labels(tied, detail)
    end)
  end

  defp dated_labels(choices, detail) do
    choices
    |> Enum.group_by(fn {set, _} -> Format.local_time(set.inserted_at, "%d/%m/%Y") end)
    |> Enum.flat_map(fn
      {date, [{set, _}]} ->
        [{set.id, "#{detail} · #{date}"}]

      {date, tied} ->
        coded_labels(tied, "#{detail} · #{date}")
    end)
  end

  defp coded_labels(choices, detail) do
    suffixes = Enum.frequencies_by(choices, fn {set, _} -> String.slice(set.id, -4, 4) end)

    for {set, _} <- choices do
      suffix = String.slice(set.id, -4, 4)
      code = if suffixes[suffix] == 1, do: suffix, else: set.id
      {set.id, "#{detail} · #{code}"}
    end
  end
end
