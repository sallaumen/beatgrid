defmodule Beatgrid.Library.FileCopy do
  @moduledoc """
  Copies whole audio files in the calling process. `File.cp/2` gives the copy to the VM's only
  file server, and every other path lookup waits behind it, such as the booth loading a record.
  """

  @doc """
  Copies `source` onto `dest`, a path nothing may occupy yet, with the same permissions.
  A copy that fails leaves nothing there.
  """
  @spec copy(Path.t(), Path.t()) :: :ok | {:error, File.posix()}
  def copy(source, dest) do
    with {:ok, input} <- File.open(source, [:read, :raw, :binary]) do
      try do
        copy_into(dest, input, source)
      after
        File.close(input)
      end
    end
  end

  defp copy_into(dest, input, source) do
    with {:ok, output} <- File.open(dest, [:write, :exclusive, :raw, :binary]) do
      copied = :file.copy(input, output)

      with :ok <- File.close(output),
           {:ok, _bytes} <- copied,
           {:ok, %{mode: mode}} <- File.stat(source),
           :ok <- File.chmod(dest, Bitwise.band(mode, 0o777)) do
        :ok
      else
        {:error, _reason} = error ->
          File.rm(dest)
          error
      end
    end
  end
end
