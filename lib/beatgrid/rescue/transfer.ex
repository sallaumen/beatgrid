defmodule Beatgrid.Rescue.Transfer do
  @moduledoc """
  Publishes a rescue move without replacing an existing file.
  Both adoption and undo run this last under the publication lock.
  """

  alias Beatgrid.Library
  alias Beatgrid.Library.FileInfo

  @doc "Rejects a path that leaves the library or passes through a redirected folder."
  @spec check_parents(String.t()) :: :ok | {:error, :unsafe_folder}
  def check_parents(rel) do
    parts = String.split(rel, "/")

    if Path.type(rel) == :relative and Enum.all?(parts, &(&1 not in ["", ".", ".."])) do
      directories(Library.library_root(), parts)
    else
      {:error, :unsafe_folder}
    end
  end

  defp directories(dir, parts) do
    case {File.lstat(dir), parts} do
      {{:ok, %{type: :directory}}, [_file]} -> :ok
      {{:ok, %{type: :directory}}, [part | rest]} -> directories(Path.join(dir, part), rest)
      {{:error, :enoent}, _} -> :ok
      _ -> {:error, :unsafe_folder}
    end
  end

  @doc "Claims a vacant name atomically. Unsupported hard links fail closed."
  @spec move(String.t(), String.t(), File.Stat.t() | nil) :: :ok | {:error, term()}
  def move(from, to, version) do
    src = Path.join(Library.library_root(), from)
    dest = Path.join(Library.library_root(), to)

    with :ok <- check_parents(to),
         :ok <- File.mkdir_p(Path.dirname(dest)),
         :ok <- check_parents(to),
         :ok <- check_parents(from),
         {:ok, %{type: :regular} = stat} <- File.lstat(src, time: :posix),
         true <- is_nil(version) or FileInfo.scan_version(src, version) == {:ok, :current},
         :ok <- File.ln(src, dest) do
      release_source(src, dest, stat, from, to)
    else
      {:error, :eexist} -> {:error, :path_occupied}
      {:error, _reason} = error -> error
      _ -> {:error, :copy_changed}
    end
  end

  # A link changes ctime. Check both names against the original device and
  # inode before releasing either. If uncertain, leave both for inspection.
  defp release_source(src, dest, stat, from, to) do
    with :ok <- check_parents(to),
         :ok <- check_parents(from),
         true <- linked?(dest, stat),
         true <- linked?(src, stat),
         :ok <- File.rm(src) do
      :ok
    else
      _ -> {:error, :transfer_incomplete}
    end
  end

  defp linked?(path, stat) do
    case File.lstat(path, time: :posix) do
      {:ok, %{type: :regular, links: links} = file} when links > 1 ->
        file.major_device == stat.major_device and file.minor_device == stat.minor_device and
          file.inode == stat.inode and file.size == stat.size and file.mtime == stat.mtime

      _ ->
        false
    end
  end
end
