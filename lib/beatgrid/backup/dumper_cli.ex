defmodule Beatgrid.Backup.DumperCli do
  @moduledoc """
  `pg_dump`-backed dumper (custom format `-Fc`: compressed, restorable with
  `pg_restore --clean`). The password travels via PGPASSWORD, never argv.
  """
  @behaviour Beatgrid.Backup.Dumper

  alias Beatgrid.Cli

  @timeout_ms 120_000

  @impl Beatgrid.Backup.Dumper
  def dump(cfg, dest) do
    args = [
      "-Fc",
      "-h",
      to_string(cfg[:hostname]),
      "-p",
      to_string(cfg[:port] || 5432),
      "-U",
      to_string(cfg[:username]),
      "-f",
      dest,
      to_string(cfg[:database])
    ]

    env = [{"PGPASSWORD", to_string(cfg[:password])}]

    case Cli.command("pg_dump", args, @timeout_ms, env: env, stderr_to_stdout: true) do
      {:ok, {_out, 0}} -> validate(dest)
      {:ok, {out, code}} -> {:error, {:pg_dump_exit, code, String.slice(out, 0, 300)}}
      {:error, reason} -> {:error, reason}
    end
  end

  # Read the full custom archive without connecting to a database. Listing
  # the table of contents alone does not read the compressed table data.
  defp validate(path) do
    args = ["--exit-on-error", "--file=/dev/null", path]

    case Cli.command("pg_restore", args, @timeout_ms, stderr_to_stdout: true) do
      {:ok, {_out, 0}} -> :ok
      {:ok, {out, code}} -> {:error, {:invalid_archive, code, String.slice(out, 0, 300)}}
      {:error, _} = error -> error
    end
  end
end
