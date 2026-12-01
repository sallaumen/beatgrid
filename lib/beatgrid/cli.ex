defmodule Beatgrid.Cli do
  @moduledoc """
  The only way Beatgrid starts an external program. `command/4` and
  `reduce_command/6` take an explicit executable and argv, close stdin, and hand
  the program to a one-shot port owner that verifies its own Unix process group.
  On the absolute deadline or when the caller goes away, the whole group is
  killed, so no descendant outlives the Oban job or LiveView that asked for it.
  """

  @type cmd_result :: {binary(), non_neg_integer()}
  @type command_error :: {:error, :timeout | {:exit, term()}}

  @doc "Runs an explicit executable/argv with closed stdin and captures its output."
  @spec command(String.t(), [String.t()], pos_integer(), keyword()) ::
          {:ok, cmd_result()} | command_error()
  def command(executable, args, timeout_ms, opts \\ []) do
    case reduce_command(
           executable,
           args,
           timeout_ms,
           [],
           fn chunk, acc -> [chunk | acc] end,
           opts
         ) do
      {:ok, {chunks, status}} -> {:ok, {IO.iodata_to_binary(Enum.reverse(chunks)), status}}
      {:error, _reason} = error -> error
    end
  end

  @doc "Consumes binary output chunks in the caller while a port owner enforces the command lifetime."
  @spec reduce_command(
          String.t(),
          [String.t()],
          pos_integer(),
          acc,
          (binary(), acc -> acc),
          keyword()
        ) ::
          {:ok, {acc, non_neg_integer()}} | command_error()
        when acc: term()
  defdelegate reduce_command(executable, args, timeout_ms, acc, reducer, opts \\ []),
    to: Beatgrid.Cli.Command,
    as: :reduce

  @doc "Prefer the Beatgrid-local yt-dlp installation, then the system executable."
  @spec yt_dlp() :: String.t()
  def yt_dlp do
    private_bin =
      Path.join([:filename.basedir(:user_data, "beatgrid"), "yt-dlp", "bin", "yt-dlp"])

    System.find_executable(private_bin) || "yt-dlp"
  end
end
