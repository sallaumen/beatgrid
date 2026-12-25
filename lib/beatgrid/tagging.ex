defmodule Beatgrid.Tagging do
  @moduledoc """
  Writes the genre folder's display name into a track's ID3 genre tag (through the
  `Tagging.Writer` port) and mirrors it onto `track.tag_genre`. Called when a
  classification is applied so Serato and Finder show the curated genre. The real
  adapter is `Beatgrid.Tagging.Ffmpeg`; tests use `Beatgrid.Tagging.Mock`.
  """
  alias Beatgrid.Library
  alias Beatgrid.Library.{FileInfo, GenreFolders, Track, Tracks}
  alias Beatgrid.Repo

  @adapter Application.compile_env(
             :beatgrid,
             [Beatgrid.Tagging.Writer, :adapter],
             Beatgrid.Tagging.Ffmpeg
           )

  @doc """
  Writes the track's genre tag from its `genre_folder`. Returns the updated track,
  or an error (`:no_genre_folder`, `{:unknown_genre_folder, key}`, or the writer's
  own error) without changing the row when the write fails.
  """
  @spec write_genre(Track.t()) :: {:ok, Track.t()} | {:error, term()}
  def write_genre(%Track{genre_folder: nil}), do: {:error, :no_genre_folder}

  def write_genre(%Track{genre_folder: key} = track) do
    with %{display_name: genre} <- GenreFolders.get_by_key(key),
         :ok <- @adapter.write_genre(abs_path(track), genre) do
      record_genre(track, genre)
    else
      nil -> {:error, {:unknown_genre_folder, key}}
      {:error, _} = error -> error
    end
  end

  @doc """
  Writes an explicit genre value back onto a track's file (used to reverse a tag
  operation). A `nil` previous genre clears the tag.
  """
  @spec restore_genre(Track.t(), String.t() | nil) :: {:ok, Track.t()} | {:error, term()}
  def restore_genre(track, genre) do
    with :ok <- write_file(abs_path(track), genre), do: record_genre(track, genre)
  end

  @doc """
  Holds the track's row while `write` changes its file. Gain, moves and repairs publish
  the file under the same lock.
  """
  @spec holding(Track.t(), (Track.t() -> {:ok, Track.t()} | {:error, term()})) ::
          {:ok, Track.t()} | {:error, term()}
  def holding(track, write) do
    Repo.transact(
      fn ->
        case Tracks.lock_at_path(track.id, track.rel_path) do
          nil -> {:error, :source_changed}
          current -> write.(current)
        end
      end,
      timeout: :infinity
    )
  end

  defp record_genre(track, genre) do
    written = FileInfo.sha256(abs_path(track))
    Tracks.update(track, %{tag_genre: genre, written_sha256: written})
  end

  @doc "Writes a genre into a file no track owns yet, such as a copy about to be published."
  @spec write_file(Path.t(), String.t() | nil) :: :ok | {:error, term()}
  def write_file(path, genre), do: @adapter.write_genre(path, genre || "")

  defp abs_path(track), do: Path.join(Library.library_root(), track.rel_path)
end
