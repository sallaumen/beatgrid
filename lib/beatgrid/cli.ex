defmodule Beatgrid.Cli do
  @moduledoc """
  Bounded execution for CLI adapters: runs the command function in a task and
  stops that BEAM task after `timeout_ms`, so the caller (an Oban queue slot or
  a LiveView async) does not wait indefinitely. Command exceptions and exits
  are returned as data. The task stays linked to the caller so abandoning the
  operation also stops the task; this does not guarantee reaping OS descendants.
  Every adapter that shells out wraps its `System.cmd` call in `run/2`.
  """

  @type cmd_result :: {binary(), non_neg_integer()}

  @doc "Prefer the Beatgrid-local yt-dlp installation, then the system executable."
  @spec yt_dlp() :: String.t()
  def yt_dlp do
    private_bin =
      Path.join([:filename.basedir(:user_data, "beatgrid"), "yt-dlp", "bin", "yt-dlp"])

    System.find_executable(private_bin) || "yt-dlp"
  end

  @spec run((-> cmd_result), pos_integer()) ::
          {:ok, cmd_result} | {:error, :timeout} | {:error, {:exit, term()}}
  def run(fun, timeout_ms) do
    task = Task.async(fn -> execute(fun) end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, {:exit, reason}}
      nil -> {:error, :timeout}
    end
  end

  # Keep the link for caller cancellation, but contain recoverable failures inside
  # the task. A naked Task.async would propagate the exception before yield can
  # turn the task's result into an error.
  defp execute(fun) do
    {:ok, fun.()}
  rescue
    error -> {:error, {:exit, {error, __STACKTRACE__}}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
    :throw, reason -> {:error, {:exit, {{:nocatch, reason}, __STACKTRACE__}}}
  end
end
