defmodule Beatgrid.Backup do
  @moduledoc """
  Database backups of the CURATION — sets, manual markers, ratings, dedup
  decisions and recorte provenance all live only in Postgres, so one docker
  mishap would erase months of work. Dumps land in `library_root/_Backups/DB`
  (the folder the DJ already keeps safe), pruned to the newest `keep/0` dumps.

  Restoring intentionally stays a guided MANUAL step (`restore_command/1`):
  dropping the live database from inside the running app is a footgun.
  """
  require Logger

  alias Beatgrid.Library
  alias Beatgrid.Workers.DbBackupWorker

  @dumper Application.compile_env(
            :beatgrid,
            [Beatgrid.Backup.Dumper, :adapter],
            Beatgrid.Backup.DumperCli
          )

  @keep_default 14

  @doc "How many dumps the retention keeps — the safety-net depth (Ajustes)."
  @spec keep() :: pos_integer()
  def keep, do: Beatgrid.Settings.get(:backup_keep, @keep_default)
  @topic "backup"

  @doc "Subscribe to backup completions (`{:backup_tick}` — contract: `Beatgrid.Events`)."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @topic)

  @doc "Broadcast a tick so the Painel refreshes the last-backup card."
  @spec broadcast_tick() :: :ok
  def broadcast_tick, do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @topic, {:backup_tick})

  @doc """
  Dumps the database into a timestamped file (tmp + rename, so a killed dump
  never leaves a half-written "backup") and prunes to the newest `keep/0`.
  """
  @spec dump() :: {:ok, String.t()} | {:error, term()}
  def dump do
    directory = dir()

    with :ok <- File.mkdir_p(directory),
         {:ok, dest} <- write_dump(directory) do
      prune()
      broadcast_tick()
      {:ok, dest}
    end
  end

  defp write_dump(directory) do
    stamp = Calendar.strftime(DateTime.utc_now(), "%Y-%m-%d-%H%M%S-%f")
    dest = Path.join(directory, "beatgrid-#{stamp}.dump")
    tmp = dest <> ".dumping"

    with :ok <- @dumper.dump(repo_config(), tmp),
         :ok <- check_dump(tmp),
         :ok <- File.rename(tmp, dest) do
      {:ok, dest}
    else
      {:error, reason} = error ->
        File.rm(tmp)
        Logger.error("backup: #{inspect(reason)}")
        error
    end
  end

  defp check_dump(tmp) do
    case File.lstat(tmp) do
      {:ok, %{type: :regular, size: size}} when size > 0 -> :ok
      {:ok, _} -> {:error, :empty_dump}
      {:error, _} = error -> error
    end
  end

  @doc "Newest-first nonempty regular dump files as `%{path, name, size, at}`."
  @spec list() :: [map()]
  def list do
    # This inventory also drives pruning. Never expand the library path as a glob.
    directory = dir()

    dumps =
      for "beatgrid-" <> _ = name <- filenames(directory),
          String.ends_with?(name, ".dump"),
          path = Path.join(directory, name),
          {:ok, %{type: :regular, size: size, mtime: mtime}} <- [File.lstat(path, time: :posix)],
          size > 0 do
        %{path: path, name: name, size: size, at: DateTime.from_unix!(mtime)}
      end

    Enum.sort_by(dumps, &{DateTime.to_unix(&1.at), &1.name}, :desc)
  end

  defp filenames(directory) do
    case File.ls(directory) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  @doc "The newest dump (nil when none exists yet)."
  @spec latest() :: map() | nil
  def latest, do: List.first(list())

  # A dump younger than this needs no catch-up.
  @catch_up_after_h 24

  @doc """
  Enqueues a dump when the newest one is older than a day (or none exists).
  The daily 05:00 cron assumes an always-on server — this app runs when the
  DJ does; the boot catch-up is what makes the backup real on his machine.
  """
  @spec catch_up() :: :ok
  def catch_up do
    case latest() do
      %{at: at} ->
        if DateTime.diff(DateTime.utc_now(), at, :hour) >= @catch_up_after_h,
          do: enqueue_catch_up(),
          else: :ok

      nil ->
        enqueue_catch_up()
    end
  end

  defp enqueue_catch_up do
    DbBackupWorker.enqueue()
    :ok
  end

  @doc "The manual restore command. PostgreSQL prompts for the password in the terminal."
  @spec restore_command(map()) :: String.t()
  def restore_command(%{path: path}) do
    cfg = repo_config()

    "pg_restore -W -h #{shell_arg(cfg[:hostname])} -p #{shell_arg(cfg[:port] || 5432)} " <>
      "-U #{shell_arg(cfg[:username])} -d #{shell_arg(cfg[:database])} --single-transaction --clean --if-exists #{shell_arg(path)}"
  end

  defp shell_arg(value), do: "'" <> String.replace(to_string(value), "'", "'\\''") <> "'"

  defp prune do
    list()
    |> Enum.drop(keep())
    |> Enum.each(&File.rm(&1.path))
  end

  defp dir, do: Path.join([Library.library_root(), "_Backups", "DB"])

  defp repo_config, do: Beatgrid.Repo.config()
end
