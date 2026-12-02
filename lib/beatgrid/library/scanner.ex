defmodule Beatgrid.Library.Scanner do
  @moduledoc """
  Walks a directory tree and upserts a track per audio file (reading metadata +
  quality via `FileInfo`), deriving organization fields from each file's path.
  Optionally marks tracks whose files have disappeared as `:missing`.
  """
  require Logger

  alias Beatgrid.Error
  alias Beatgrid.Library.{FileInfo, GenreFolders, Tracks}

  @invalid_values ~w(string_data_right_truncation numeric_value_out_of_range
                     character_not_in_repertoire untranslatable_character invalid_text_representation)a

  @doc """
  Scans `root` for audio files and upserts a track per file.

  Options:
    * `:mark_missing` (default `false`) — mark present tracks whose files are no
      longer under `root` as `:missing`. Only meaningful for the canonical
      library root.

  A file with invalid catalogue values is logged and listed in `failed`.
  Database availability errors interrupt the scan before it marks missing tracks.
  """
  @spec scan(String.t(), keyword()) ::
          {:ok, %{scanned: non_neg_integer(), failed: [String.t()]}} | {:error, Error.t()}
  def scan(root, opts \\ []) do
    root = Path.expand(root)
    folder_index = genre_folder_index()

    with {:ok, files} <- FileInfo.library_audio_files(root) do
      %{scanned: scanned, failed: failed} = scan_files(files, root, folder_index)

      if Keyword.get(opts, :mark_missing, false),
        do: Tracks.mark_missing_except(scanned ++ failed)

      {:ok, %{scanned: length(scanned), failed: Enum.reverse(failed)}}
    end
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error,
       Error.new(:scan_database_failed, "Could not finish the catalogue scan", %{
         reason: Exception.message(error)
       })}
  end

  defp scan_files(files, root, folder_index) do
    Enum.reduce(files, %{scanned: [], failed: []}, fn path, acc ->
      case scan_file_safely(path, root, folder_index) do
        {:ok, track} ->
          %{acc | scanned: [track.rel_path | acc.scanned]}

        {:error, reason} ->
          rel = Path.relative_to(path, root)
          Logger.warning("scan: #{rel} ficou de fora: #{inspect(reason)}")
          %{acc | failed: [rel | acc.failed]}
      end
    end)
  end

  # One unwritable row (a value too long for its column, a constraint) must not
  # stop the rest of the library from being scanned.
  defp scan_file_safely(path, root, folder_index) do
    case scan_file(path, root, folder_index) do
      {:ok, track} -> {:ok, track}
      {:error, %Ecto.Changeset{errors: errors}} -> {:error, errors}
    end
  rescue
    error in Ecto.ConstraintError ->
      {:error, Exception.message(error)}

    error in Postgrex.Error ->
      case error.postgres do
        %{code: code} when code in @invalid_values -> {:error, Exception.message(error)}
        _ -> reraise error, __STACKTRACE__
      end
  end

  defp scan_file(abs, root, folder_index) do
    rel_path = Path.relative_to(abs, root)
    top = rel_path |> Path.split() |> List.first()

    attrs =
      Map.merge(FileInfo.read(abs), %{
        rel_path: rel_path,
        source_playlist: top,
        genre_folder: Map.get(folder_index, top),
        status: status_for(top),
        last_scanned_at: DateTime.truncate(DateTime.utc_now(), :second)
      })

    case Tracks.get_by_path(rel_path) do
      nil -> Tracks.upsert_by_path(attrs)
      track -> Tracks.update(track, preserve_catalogue_fields(attrs, track))
    end
  end

  @editable_tags %{
    "artist" => :tag_artist,
    "title" => :tag_title,
    "album" => :tag_album,
    "genre" => :tag_genre,
    "year" => :tag_year
  }

  defp preserve_catalogue_fields(attrs, track) do
    edited = Map.take(@editable_tags, track.manual_fields || [])

    attrs
    |> Map.put(:source_playlist, track.source_playlist || attrs.source_playlist)
    |> preserve_import(track)
    |> Map.drop(Map.values(edited))
  end

  # Reviewed credits, playlist membership and mix cut ranges live in the catalogue.
  defp preserve_import(attrs, %{source_playlist: source} = previous)
       when source in ["youtube", "import", "recorte"] do
    provenance =
      Map.filter(previous.raw_tags || %{}, fn {key, _} ->
        String.starts_with?(key, ["youtube_", "recorte_"])
      end)

    Map.merge(attrs, %{
      tag_title: previous.tag_title || attrs[:tag_title],
      tag_artist: previous.tag_artist || attrs[:tag_artist],
      raw_tags: Map.merge(attrs[:raw_tags] || previous.raw_tags || %{}, provenance)
    })
  end

  defp preserve_import(attrs, _), do: attrs

  defp status_for("_Quarantine"), do: :quarantined
  defp status_for(_top), do: :present

  defp genre_folder_index do
    Map.new(GenreFolders.list_destinations(), fn folder -> {folder.dir_name, folder.key} end)
  end
end
