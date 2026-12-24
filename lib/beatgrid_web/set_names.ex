defmodule BeatgridWeb.SetNames do
  @moduledoc "Keeps open set pickers in sync without restarting the editor or the booth."

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1]

  alias Beatgrid.Sets

  def on_mount(_mode, _params, _session, socket) do
    if connected?(socket), do: Sets.subscribe_names()

    hook = fn message, socket ->
      case handle_names(message, socket) do
        {:halt, socket} -> {:halt, BeatgridWeb.SetChoices.refresh(socket)}
        result -> result
      end
    end

    {:cont, attach_hook(socket, :set_names, :handle_info, hook)}
  end

  defp handle_names({:set_renamed, id}, socket) do
    sets = Sets.list()
    socket = assign(socket, :sets, sets)

    with %{id: ^id} = selected <- socket.assigns.set,
         %{name: name} <- Enum.find(sets, &(&1.id == id)) do
      {:halt, assign(socket, :set, %{selected | name: name})}
    else
      _ -> {:halt, socket}
    end
  end

  defp handle_names({:set_list_changed, _id}, socket) do
    {:halt, socket |> assign(:sets, Sets.list()) |> refresh_health()}
  end

  defp handle_names(_message, socket), do: {:cont, socket}

  # The editor sorts its sets by a fuller reading than the booth's picker shows.
  defp refresh_health(%{assigns: %{set_summaries: _}} = socket),
    do: assign(socket, :set_summaries, Sets.summaries())

  defp refresh_health(socket), do: assign(socket, :set_health, Sets.set_health())
end
