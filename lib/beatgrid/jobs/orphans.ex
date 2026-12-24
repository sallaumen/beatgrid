defmodule Beatgrid.Jobs.Orphans do
  @moduledoc """
  Puts back in the queue a job that died together with the process running it.

  Oban leaves such a row `executing`, and its uniqueness then answers a new request
  for the same song with the dead job. `Oban.Plugins.Lifeline` only sees age, so it
  waits longer than the longest real job. This process knows which jobs are dead:

    * started before this server booted (a crash, a restart). Beatgrid runs on one
      node, and only the BEAM that owns the web port runs this process;
    * started by a queue producer of this boot that is gone. A producer that cannot
      reach Postgres crashes and takes its running jobs with it.

  A job with attempts left becomes available; one that must not repeat on its own
  (`max_attempts: 1`) becomes discarded, where the DJ can retry it.
  """
  use GenServer

  import Ecto.Query

  require Logger

  @interval :timer.seconds(30)

  @doc "`booted_at` comes from the supervisor, so a restart of this process keeps it."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  @impl GenServer
  def init(opts) do
    {:ok, %{booted_at: Keyword.fetch!(opts, :booted_at), seen: MapSet.new()},
     {:continue, :sweep}}
  end

  @impl GenServer
  def handle_continue(:sweep, state), do: {:noreply, sweep(state)}

  @impl GenServer
  def handle_info(:sweep, state), do: {:noreply, sweep(state)}
  def handle_info(_message, state), do: {:noreply, state}

  defp sweep(state) do
    Process.send_after(self(), :sweep, @interval)
    live = MapSet.new(Oban.check_all_queues(), & &1.uuid)
    seen = MapSet.union(state.seen, live)
    recover(state.booted_at, MapSet.difference(seen, live))
    %{state | seen: seen}
  rescue
    # The outage that kills producers also reaches this query; the next sweep repeats it.
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Orphan jobs not checked: #{Exception.message(error)}")
      state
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
