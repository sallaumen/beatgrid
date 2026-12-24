defmodule Beatgrid.Library.Scanner do
  @moduledoc """
  Walks a directory tree and upserts a track per audio file (reading metadata +
  quality via `FileInfo`), deriving organization fields from each file's path.
  Optionally marks tracks whose files have disappeared as `:missing`.
  """
  require Logger

  alias Beatgrid.{Error, Library}
  alias Beatgrid.Library.{FileInfo, GenreFolders, Track, Tracks}

  @invalid_values ~w(string_data_right_truncation numeric_value_out_of_range
                     character_not_in_repertoire untranslatable_character invalid_text_representation)a

  @doc """
  Scans `root` for audio files and upserts a track per file.

  Options:
    * `:mark_missing` (default `false`) — mark present tracks whose files are no
      longer under `root` as `:missing`. Only meaningful for the canonical
      library root. A track whose exact bytes turned up under another path, moved or
      renamed outside the app, follows its file and keeps its markers and set seats.

  A file with invalid catalogue values is logged and listed in `failed`.
  A moved or deleted file is left for missing reconciliation. A replacement is
  probed again once. Storage and database errors interrupt missing reconciliation.
  """
  @spec scan(String.t(), keyword()) ::
          {:ok, %{scanned: non_neg_integer(), failed: [String.t()]}} | {:error, Error.t()}
  def scan(root, opts \\ []) do
    root = Path.expand(root)
    folder_index = genre_folder_index()

    with {:ok, files} <- FileInfo.library_audio_files(root),
         on_disk = if(opts[:mark_missing], do: MapSet.new(files, &Path.relative_to(&1, root))),
         {:ok, %{scanned: scanned, failed: failed}} <-
           scan_files(files, root, {folder_index, on_disk}),
         :ok <- reconcile(root, scanned, failed, opts) do
      {:ok, %{scanned: length(scanned), failed: Enum.reverse(failed)}}
    end
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      {:error,
       Error.new(:scan_database_failed, "Could not finish the catalogue scan", %{
         reason: Exception.message(error)
       })}
  end

  defp reconcile(root, scanned, failed, opts) do
    if opts[:mark_missing] do
      candidates = Tracks.present_paths_except(scanned ++ failed)
      mark_absent(root, candidates)
    else
      :ok
    end
  end

  defp mark_absent(_root, []), do: :ok

  defp mark_absent(root, candidates) do
    # Imports and moves take this same lock only while publishing their files.
    result =
      Library.transact_publication(fn ->
        with {:ok, missing} <- FileInfo.missing_library_paths(root, candidates),
             do: {:ok, Tracks.mark_missing(missing)}
      end)

    with {:ok, _count} <- result, do: :ok
  end

  defp scan_files(files, root, context) do
    Enum.reduce_while(files, {:ok, %{scanned: [], failed: []}}, fn path, {:ok, acc} ->
      case scan_file_safely(path, root, context) do
        {:ok, :gone} ->
          {:cont, {:ok, acc}}

        {:ok, track} ->
          {:cont, {:ok, %{acc | scanned: [track.rel_path | acc.scanned]}}}

        {:error, %Error{}} = error ->
          {:halt, error}

        {:error, reason} ->
          rel = Path.relative_to(path, root)
          Logger.warning("scan: #{rel} ficou de fora: #{inspect(reason)}")
          {:cont, {:ok, %{acc | failed: [rel | acc.failed]}}}
      end
    end)
  end

  # One unwritable row (a value too long for its column, a constraint) must not
  # stop the rest of the library from being scanned.
  defp scan_file_safely(path, root, context) do
    case scan_file(path, root, context) do
      {:error, %Ecto.Changeset{errors: errors}} -> {:error, errors}
      result -> result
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

  defp scan_file(abs, root, {folder_index, on_disk}) do
    rel_path = Path.relative_to(abs, root)
    top = rel_path |> Path.split() |> List.first()

    organization = %{
      rel_path: rel_path,
      source_playlist: top,
      genre_folder: Map.get(folder_index, top),
      status: status_for(top)
    }

    case read_and_publish(abs, organization, on_disk) do
      {:ok, :changed} -> retry_changed_file(abs, organization, on_disk)
      result -> result
    end
  end

  defp retry_changed_file(path, organization, on_disk) do
    case read_and_publish(path, organization, on_disk) do
      {:ok, :changed} ->
        {:error,
         Error.new(:scan_unavailable, "Recording changed during scan", %{
           path: path,
           reason: :changed
         })}

      result ->
        result
    end
  end

  defp read_and_publish(path, organization, on_disk) do
    FileInfo.with_scan_file(path, fn facts, version ->
      attrs =
        facts |> Map.merge(organization) |> Map.put(:last_scanned_at, DateTime.utc_now(:second))

      Library.transact_publication(fn -> publish_current(path, version, attrs, on_disk) end)
    end)
  end

  defp publish_current(path, version, attrs, on_disk) do
    with {:ok, :current} <- FileInfo.scan_version(path, version),
         {:ok, _followed} <- follow_moved(attrs, on_disk),
         do: Tracks.upsert_by_path(attrs, &Track.preserve_catalogue_fields/2)
  end

  defp follow_moved(%{rel_path: rel, content_sha256: sha}, %MapSet{} = on_disk)
       when is_binary(sha) do
    with nil <- Tracks.get_by_path(rel),
         [track] <- Enum.reject(Tracks.movable_copies(sha), &(&1.rel_path in on_disk)) do
      Tracks.update(track, %{rel_path: rel, filename: Path.basename(rel)})
    else
      # Known here, a new recording, or several lost copies and no way to tell which moved.
      _ -> {:ok, nil}
    end
  end

  defp follow_moved(_attrs, _on_disk), do: {:ok, nil}

  defp status_for("_Quarantine"), do: :quarantined
  defp status_for(_top), do: :present

  defp genre_folder_index do
    Map.new(GenreFolders.list_destinations(), fn folder -> {folder.dir_name, folder.key} end)
  end
end
