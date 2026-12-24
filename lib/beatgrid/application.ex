defmodule Beatgrid.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  alias Beatgrid.Playback.QuietMode

  @impl true
  def start(type, args) do
    # A sleeping Postgres used to surface as a wall of Oban supervisor crashes.
    # Probe it first and say the one useful thing instead.
    if Application.get_env(:beatgrid, :db_preflight, true) do
      case Beatgrid.Preflight.database() do
        :ok ->
          boot(type, args)

        {:error, reason} ->
          Beatgrid.Preflight.log_unavailable(reason)
          {:error, :database_unavailable}
      end
    else
      boot(type, args)
    end
  end

  defp boot(_type, _args) do
    booted_at = DateTime.utc_now()

    # Structured logs for every Oban job (start/stop/exception, with worker, queue,
    # duration and the full error + stacktrace on failure). Without this, failed or
    # crashed background jobs are invisible. Idempotent — safe across hot restarts.
    Oban.Telemetry.attach_default_logger(
      level: :info,
      events: ~w(job notifier peer queue stager)a
    )

    Beatgrid.Analysis.attach_job_results()
    Beatgrid.Jobs.attach_settled()

    children = [
      BeatgridWeb.Telemetry,
      Beatgrid.Repo,
      {DNSCluster, query: Application.get_env(:beatgrid, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Beatgrid.PubSub},
      Beatgrid.Playback.NowPlaying,
      QuietMode,
      {Task.Supervisor, name: Beatgrid.TaskSupervisor},
      {Oban, Application.fetch_env!(:beatgrid, Oban)},
      # Start to serve requests, typically the last entry
      BeatgridWeb.Endpoint
    ]

    # After the endpoint: only the BEAM that owns the web port may judge whose jobs are dead.
    children =
      if Phoenix.Endpoint.server?(:beatgrid, BeatgridWeb.Endpoint) do
        children ++ [{Beatgrid.Jobs.Orphans, booted_at: booted_at, name: Beatgrid.Jobs.Orphans}]
      else
        children
      end

    # Upkeep that assumes an always-on server never fires on a machine that
    # naps: catch up on boot — a day-less backup gets one now. (Off in test.)
    children =
      if Application.get_env(:beatgrid, :backup_catch_up_on_boot, true) do
        children ++ [{Task, &Beatgrid.Backup.catch_up/0}]
      else
        children
      end

    # The app may be coming back in the middle of a set, with the record still playing in the
    # browser: maintenance waits for the booth to report. (Off in test.)
    children =
      if Application.get_env(:beatgrid, :quiet_on_boot, true) do
        children ++
          [Supervisor.child_spec({Task, &QuietMode.hold/0}, id: :quiet_on_boot)]
      else
        children
      end

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Beatgrid.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    BeatgridWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
