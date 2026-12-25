defmodule Beatgrid.Playback.QuietMode do
  @moduledoc """
  Pauses unrelated maintenance while a set is playing. Downloads and track
  preparation keep their usual queue limits, including during playback.

  Each player holds a claim while it needs silence. Closing a tab or pausing a
  preview releases only its claim. Work resumes a while after the last claim ends.

  The wait covers a silence that is not the end of the music. The DJ pauses between two
  records, or the connection falls and the record goes on in the browser, or the app
  just started and its booth is about to come back. A job let out in that gap would run
  through the rest of the set.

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

  @doc "Keeps maintenance paused for the grace period, as after a claim."
  @spec hold(GenServer.server()) :: :ok
  def hold(server \\ __MODULE__), do: GenServer.call(server, :hold)

  @doc "Whether maintenance is paused, which outlasts the music by the grace period."
  @spec active?(GenServer.server()) :: boolean()
  def active?(server \\ __MODULE__), do: GenServer.call(server, :active?)

  @doc "Whether something may be playing: a claim, or one whose connection just fell."
  @spec sounding?(GenServer.server()) :: boolean()
  def sounding?(server \\ __MODULE__), do: GenServer.call(server, :sounding?)

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       owners: %{},
       hold: nil,
       lost_until: nil,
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

  def handle_call(:sounding?, _from, state),
    do: {:reply, state.owners != %{} or recent_disconnect?(state.lost_until), state}

  def handle_call(:hold, _from, state) do
    if not paused?(state), do: controller(state).pause(scope(state))
    {result, state} = hold_claim(state)
    {:reply, result, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, reason}, %{owners: owners} = state)
      when is_map_key(owners, pid) and :erlang.map_get(pid, owners) == ref do
    # A page the DJ left took its audio along. Any other end may be only the connection's.
    {_result, state} = release(state, pid, reason != {:shutdown, :left})
    {:noreply, state}
  end

  def handle_info({:release_hold, ref}, %{hold: ref} = state) do
    state = %{state | hold: nil}
    if not paused?(state), do: controller(state).resume(scope(state))
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp release(state, owner, lost? \\ false) do
    case Map.pop(state.owners, owner) do
      {nil, _owners} ->
        {:ok, state}

      {ref, owners} ->
        Process.demonitor(ref, [:flush])
        # Another window can stop while the disconnected player is still
        # sounding. Only the disconnect starts its protection interval.
        lost_until =
          if lost?,
            do: System.monotonic_time(:millisecond) + state.grace_ms,
            else: state.lost_until

        state = %{state | owners: owners, lost_until: lost_until}
        if owners == %{}, do: hold_claim(state), else: {:ok, state}
    end
  end

  defp recent_disconnect?(nil), do: false
  defp recent_disconnect?(until), do: System.monotonic_time(:millisecond) < until

  defp paused?(state), do: state.owners != %{} or state.hold != nil

  defp hold_claim(%{grace_ms: 0} = state), do: {controller(state).resume(scope(state)), state}

  defp hold_claim(state) do
    ref = make_ref()
    Process.send_after(self(), {:release_hold, ref}, state.grace_ms)
    {:ok, %{state | hold: ref}}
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
