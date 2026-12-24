defmodule Beatgrid.Audio.IntegrityCheckerCli do
  @moduledoc """
  Integrity-checker adapter backed by ffmpeg: decodes the whole file to null
  output with `-xerror`, so the first broken frame fails the run with a real
  message instead of being papered over. A track decodes at many times real
  time, so even long files answer in a couple of seconds.
  """
  @behaviour Beatgrid.Audio.IntegrityChecker

  alias Beatgrid.Cli

  @default_timeout_ms 60_000

  @impl Beatgrid.Audio.IntegrityChecker
  def check(path) do
    if File.regular?(path) do
      decode(path)
    else
      {:error, :enoent}
    end
  end

  defp decode(path) do
    # A broken cover picture is not a broken song.
    args = ~w(-v error -nostdin -xerror -i) ++ [path] ++ ~w(-map 0:a:0 -f null -)

    case Cli.command(config()[:ffmpeg] || "ffmpeg", args, timeout(), stderr_to_stdout: true) do
      {:ok, {_output, 0}} -> :ok
      {:ok, {output, _code}} -> {:error, {:corrupt, String.slice(output, 0, 200)}}
      # ffmpeg never judged the file: none of these may read as a corrupt verdict.
      {:error, :timeout} -> {:error, {:unchecked, :timeout}}
      {:error, {:exit, :enoent}} -> {:error, {:unchecked, :tool_missing}}
      {:error, {:exit, reason}} -> {:error, {:unchecked, inspect(reason)}}
    end
  end

  defp timeout, do: config()[:timeout_ms] || @default_timeout_ms

  defp config, do: Application.get_env(:beatgrid, __MODULE__, [])
end
