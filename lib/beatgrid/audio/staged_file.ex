defmodule Beatgrid.Audio.StagedFile do
  @moduledoc """
  One private staging directory per invocation, beside the destination.
  Creating it exclusively keeps stale names, concurrent writers and links out
  of cleanup. A successful rename stays on the destination filesystem.
  """

  @spec replace(Path.t(), (Path.t() -> :ok | {:error, term()})) ::
          :ok | {:error, term()}
  def replace(destination, write) do
    directory = Path.join(Path.dirname(destination), ".beatgrid-#{Uniq.UUID.uuid7()}")
    temporary = Path.join(directory, "output" <> Path.extname(destination))

    with :ok <- File.mkdir(directory) do
      try do
        with :ok <- File.chmod(directory, 0o700),
             :ok <- write.(temporary),
             :ok <- regular_output(temporary) do
          File.rename(temporary, destination)
        end
      after
        File.rm(temporary)
        File.rmdir(directory)
      end
    end
  end

  defp regular_output(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: size}} when size > 0 -> :ok
      _ -> {:error, :empty_output}
    end
  end
end
