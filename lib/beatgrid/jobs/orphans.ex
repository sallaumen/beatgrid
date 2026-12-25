defmodule Beatgrid.Jobs.Orphans do
  @moduledoc """
  Puts back in the queue a job that died together with the process running it.

  Oban leaves such a row `executing`, and its uniqueness then answers a new request
  for the same song with the dead job. `Oban.Plugins.Lifeline` only sees age, so it
  waits longer than the longest real job. This process knows which jobs are dead:

    * started before this server booted (a crash, a restart). Beatgrid runs on one
      node, and only the BEAM that owns the web port runs this process;
    * started by a queue producer of this boot that is gone. A producer that cannot
      reach Postgres crashes and takes its running jobs with it. One that is only slow
      to answer is still alive, and so are its jobs: only its process says it is gone.

  A job with attempts left becomes available; one that must not repeat on its own
  (`max_attempts: 1`) becomes discarded, where the DJ can retry it.
  """
  use GenServer

  import Ecto.Query

  require Logger

  @interval :timer.seconds(30)

  @doc """
  `booted_at` comes from the supervisor, so a restart of this process keeps it.
  `:oban` names another Oban instance (tests).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  @impl GenServer
  def init(opts) do
    state = %{
      booted_at: Keyword.fetch!(opts, :booted_at),
      oban: Keyword.get(opts, :oban, Oban),
      producers: %{}
    }

    {:ok, state, {:continue, :sweep}}
  end

  @impl GenServer
  def handle_continue(:sweep, state), do: {:noreply, sweep(state)}

  @impl GenServer
  def handle_info(:sweep, state), do: {:noreply, sweep(state)}
  def handle_info(_message, state), do: {:noreply, state}

  defp sweep(state) do
    Process.send_after(self(), :sweep, @interval)
    state = %{state | producers: attempt(state.producers, fn -> meet(state) end)}
    dead = for {pid, uuid} <- state.producers, not Process.alive?(pid), do: uuid
    attempt(0, fn -> recover(state.booted_at, dead) end)
    state
  end

  # The outage that kills producers also reaches these calls; the next sweep repeats them.
  # Any other error stays here too: this process sweeps as soon as it starts, so one that
  # comes back would crash it in a loop and end the whole app in the middle of a set.
  defp attempt(otherwise, fun) do
    fun.()
  rescue
    error -> not_checked(Exception.message(error), otherwise)
  catch
    :exit, reason -> not_checked(inspect(reason), otherwise)
  end

  defp not_checked(reason, otherwise) do
    Logger.warning("Orphan jobs not checked: #{reason}")
    otherwise
  end

  # A producer is asked for its id once. One waiting on Postgres answers a later sweep.
  defp meet(%{oban: oban, producers: known}) do
    for {queue, _opts} <- Oban.config(oban).queues,
        pid = Oban.Registry.whereis(oban, {:producer, to_string(queue)}),
        not is_map_key(known, pid),
        %{uuid: uuid} <- [Oban.check_queue(oban, queue: queue)],
        into: known,
        do: {pid, uuid}
  end

  @doc "Recovers jobs started before `booted_at` or by one of the `dead` producers."
  @spec recover(DateTime.t(), Enumerable.t(String.t())) :: non_neg_integer()
  def recover(booted_at, dead) do
    orphans =
      where(
        Oban.Job,
        [j],
        j.attempted_at < ^booted_at or fragment("?[2]", j.attempted_by) in ^Enum.to_list(dead)
      )

    {:ok, jobs} = Oban.Engine.rescue_jobs(Oban.config(), orphans, rescue_after: 0)
    if jobs != [], do: Logger.warning("Recovered #{length(jobs)} interrupted job(s)")
    length(jobs)
  end
end
