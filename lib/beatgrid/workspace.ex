defmodule Beatgrid.Workspace do
  @moduledoc """
  A private folder that lives as long as one external run.

  A program such as yt-dlp names its own files, writes the final name while it is
  still converting, and accepts whatever already has that name on its next run.
  Each attempt therefore gets an empty folder and the caller moves the finished
  file out of it. The folder is removed when `fun` returns, and also when the
  calling process is killed, which skips `after`.
  """

  @doc "Runs `fun` with a fresh folder at `dir`, which is removed afterwards."
  @spec within(Path.t(), (Path.t() -> result)) :: result | {:error, File.posix()}
        when result: term()
  def within(dir, fun) do
    with :ok <- File.mkdir_p(dir) do
      caller = self()
      cleaner = spawn(fn -> remove_on_exit(caller, dir) end)

      try do
        fun.(dir)
      after
        File.rm_rf(dir)
        send(cleaner, :closed)
      end
    end
  end

  @doc "A hidden name inside `parent`, on its volume so the result can be renamed into place."
  @spec path(Path.t()) :: Path.t()
  def path(parent), do: Path.join(parent, ".#{Uniq.UUID.uuid7()}.part")

  defp remove_on_exit(caller, dir) do
    ref = Process.monitor(caller)

    receive do
      {:DOWN, ^ref, :process, ^caller, _reason} -> File.rm_rf(dir)
      :closed -> :ok
    end
  end
end
