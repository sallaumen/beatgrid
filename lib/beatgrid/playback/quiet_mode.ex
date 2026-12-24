defmodule Beatgrid.Playback.QuietMode do
  @moduledoc """
  Pauses unrelated maintenance while a set is playing. Downloads and track
  preparation keep their usual queue limits, including during playback.

  Each player holds a claim while it needs silence. Closing a tab or pausing a
  preview releases only its claim. Work resumes when the last player releases it.

  A player's process also ends when its connection falls, and the record goes on in
  the browser. So a claim that ends that way is held for a while, and so are the
  queues of an app that just started: the player may be about to come back.

  This is intentionally small and process-local: Beatgrid is a single-user local
  app, and audio smoothness matters more than continuing background throughput
  during a set.
  """
  use GenServer

  @type scope :: :all | [atom()]

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec activate(GenServer.server()) :: :ok | {:error, term()}
  def activate(server \\ __MODULE__), do: GenServer.call(server, {:activate, self()})

  @spec deactivate(GenServer.server()) :: :ok | {:error, term()}
  def deactivate(server \\ __MODULE__), do: GenServer.call(server, {:deactivate, self()})

  @doc "Keeps maintenance paused for the grace period, as when a player's connection falls."
  @spec hold(GenServer.server()) :: :ok
  def hold(server \\ __MODULE__), do: GenServer.call(server, :hold)

  @spec active?(GenServer.server()) :: boolean()
  def active?(server \\ __MODULE__), do: GenServer.call(server, :active?)

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       owners: %{},
       hold: nil,
       grace_ms: Keyword.get_lazy(opts, :grace_ms, &grace_ms/0),
       controller: Keyword.get(opts, :controller),
       scope: Keyword.get(opts, :scope)
     }}
  end

  @impl GenServer
  def handle_call({:activate, owner}, _from, state) do
    result = if paused?(state), do: :ok, else: controller(state).pause(scope(state))
    owners = Map.put_new_lazy(state.owners, owner, fn -> Process.monitor(owner) end)
    {:reply, result, %{state | owners: owners}}
  end

  def handle_call({:deactivate, owner}, _from, state) do
    {result, state} = release(state, owner)
    {:reply, result, state}
  end

  def handle_call(:active?, _from, state), do: {:reply, paused?(state), state}

  def handle_call(:hold, _from, state) do
    if not paused?(state), do: controller(state).pause(scope(state))
    {:reply, :ok, hold_claim(state)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, %{owners: owners} = state)
      when is_map_key(owners, pid) and :erlang.map_get(pid, owners) == ref do
    state = %{state | owners: Map.delete(owners, pid)}
    {:noreply, if(state.owners == %{}, do: hold_claim(state), else: state)}
  end

  def handle_info({:release_hold, ref}, %{hold: ref} = state) do
    state = %{state | hold: nil}
    if not paused?(state), do: controller(state).resume(scope(state))
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp release(state, owner) do
    case Map.pop(state.owners, owner) do
      {nil, _owners} ->
        {:ok, state}

      {ref, owners} ->
        Process.demonitor(ref, [:flush])
        # The DJ stopped. Nothing is about to come back.
        state = %{state | owners: owners, hold: if(owners == %{}, do: nil, else: state.hold)}
        {if(paused?(state), do: :ok, else: controller(state).resume(scope(state))), state}
    end
  end

  defp paused?(state), do: state.owners != %{} or state.hold != nil

  defp hold_claim(state) do
    ref = make_ref()
    Process.send_after(self(), {:release_hold, ref}, state.grace_ms)
    %{state | hold: ref}
  end

  defp grace_ms do
    :beatgrid |> Application.fetch_env!(__MODULE__) |> Keyword.fetch!(:grace_ms)
  end

  defp controller(%{controller: controller}) when is_atom(controller) and not is_nil(controller),
    do: controller

  defp controller(_state) do
    :beatgrid
    |> Application.get_env(__MODULE__)
    |> Kernel.||([])
    |> Keyword.get(:controller, __MODULE__.ObanController)
  end

  defp scope(%{scope: scope}) when not is_nil(scope), do: scope

  defp scope(_state) do
    :beatgrid
    |> Application.fetch_env!(__MODULE__)
    |> Keyword.fetch!(:scope)
  end
end
