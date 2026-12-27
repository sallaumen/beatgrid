defmodule Beatgrid.Library do
  @moduledoc """
  The Library context — the librarian over the on-disk music collection.

  The filesystem under `library_root/0` is the source of truth; this context
  reflects and edits it. It owns library initialization and the file-moving
  primitives (relocate, quarantine) that back the organization workflow.
  """
  alias Beatgrid.{Audio, BoothQueue, Gold, Operations, Repo, Tagging}
  alias Beatgrid.Imports.PlaylistMatches

  alias Beatgrid.Library.{
    FileCopy,
    FileInfo,
    Filename,
    GenreFolders,
    MetadataAI,
    Normalize,
    Preparation,
    Track,
    Tracks
  }

  alias Beatgrid.Rescue.SameTake
  alias Beatgrid.YouTube.TitleParser

  @structural_dirs ["_Inbox", "_Quarantine"]

  @import_topic "import"

  @doc "Subscribe to import-progress events (`{:import_progress, payload}`)."
  @spec subscribe_import() :: :ok | {:error, term()}
  def subscribe_import, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @import_topic)

  @doc "Broadcast an import-progress event (contract: `Beatgrid.Events`)."
  @spec broadcast_import(Beatgrid.Events.import_progress()) :: :ok
  def broadcast_import(payload),
    do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @import_topic, {:import_progress, payload})

  @doc "Broadcast a background batch-move result on the same library topic (contract: `Beatgrid.Events`)."
  @spec broadcast_moved(Beatgrid.Events.move_result()) :: :ok
  def broadcast_moved(result),
    do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @import_topic, {:tracks_moved, result})

  @doc "The on-disk library root (the source of truth)."
  @spec library_root() :: String.t()
  def library_root, do: Application.fetch_env!(:beatgrid, :library_root)

  @doc """
  Creates the library root and its folders (one per genre folder, plus the
  structural `_Inbox` and `_Quarantine`). Idempotent. Returns the created paths.
  """
  @spec init_library(String.t()) :: {:ok, [String.t()]}
  def init_library(root \\ library_root()) do
    dir_names = Enum.map(GenreFolders.list_destinations(), & &1.dir_name) ++ @structural_dirs
    paths = Enum.map(dir_names, &Path.join(root, &1))

    File.mkdir_p!(root)
    Enum.each(paths, &File.mkdir_p!/1)

    {:ok, paths}
  end

  @doc """
  Commits a reviewed import: for each `{source_path, overrides}` item, copies the
  file into `_Inbox` (skipping content-hash duplicates) and creates a track with
  the reviewed artist/title overlaid onto the file's own tags. The original of a
  song whose file is gone or broken goes back to that song instead. Broadcasts
  `{:import_progress, …}` per item so the LiveView shows live progress.

  `items` is a list of string-keyed maps (Oban-arg shaped):
  `%{"source_path" => abs, "artist" => a, "title" => t}` — `artist`/`title` may be
  blank (then the file's tags stand). Returns `%{imported: n, skipped: m}`.
  """
  @spec import_files([map()], String.t(), keyword()) :: map()
  def import_files(items, batch_id, _opts \\ []) do
    total = length(items)
    initial = %{imported: 0, skipped: 0, failed: 0, failures: []}
    progress = %{batch_id: batch_id, status: :running, total: total, done: 0, imported: 0}
    broadcast_import(progress)

    summary =
      items
      |> Enum.with_index(1)
      |> Enum.reduce(initial, fn {item, done}, acc ->
        acc = item |> import_isolated() |> record_import(item, acc)
        broadcast_import(%{progress | done: done, imported: acc.imported})
        acc
      end)

    broadcast_import(Map.merge(%{progress | done: total, status: :done}, summary))
    summary
  end

  defp record_import({:ok, key}, _item, acc), do: Map.update!(acc, key, &(&1 + 1))

  defp record_import({:error, reason}, item, acc) do
    failure = %{file: Path.basename(item["source_path"]), reason: inspect(reason)}
    %{acc | failed: acc.failed + 1, failures: [failure | acc.failures]}
  end

  # One file the catalogue refuses must not cost the DJ the files after it.
  defp import_isolated(item) do
    import_reviewed(item)
  rescue
    error in [Postgrex.Error, Ecto.ConstraintError] -> {:error, Exception.message(error)}
  end

  defp import_reviewed(%{"source_path" => src} = item) do
    with {:ok, %{type: :regular}} <- File.stat(src),
         :ok <- File.mkdir_p(abs_path("_Inbox")) do
      stage = abs_path(Path.join("_Inbox", ".#{Uniq.UUID.uuid7()}.part"))

      try do
        # Probe and hash exactly the bytes we will publish, even if the source
        # changes during the copy. The original name supplies its extension.
        with :ok <- FileCopy.copy(src, stage) do
          info = FileInfo.read(stage, filename: Path.basename(src))
          commit_copy(stage, info, item)
        end
      after
        File.rm(stage)
      end
    else
      {:ok, _} -> {:error, :not_a_file}
      error -> error
    end
  end

  defp commit_copy(stage, info, item) do
    transact_publication(fn ->
      cond do
        is_nil(info.content_sha256) -> {:error, :unreadable}
        item["sha256"] && item["sha256"] != info.content_sha256 -> {:error, :source_changed}
        true -> place_copy(stage, info, item)
      end
    end)
  end

  defp place_copy(stage, info, item) do
    songs = Tracks.present_by_hash(info.content_sha256)

    cond do
      songs == [] -> publish_copy(stage, info, item)
      Enum.any?(songs, &holds?(&1, info.content_sha256)) -> {:ok, :skipped}
      shared_file?(hd(songs)) -> {:error, :shared_file}
      true -> bring_back(hd(songs), stage, info)
    end
  end

  # A broken file that is these very bytes gains nothing from another copy of them.
  defp holds?(song, sha),
    do: PlaylistMatches.audio_present?(song) or FileInfo.sha256(abs_path(song.rel_path)) == sha

  # Same recording, so names, marks and tempo stay. The volume and the verdict were the lost file's.
  defp bring_back(song, stage, info) do
    facts = %{
      written_sha256: info.content_sha256,
      file_size_bytes: info.file_size_bytes,
      last_scanned_at: DateTime.utc_now(:second)
    }

    with {:ok, track} <- Tracks.update(song, Map.merge(Track.unmeasured(), facts)),
         :ok <- Preparation.start(track),
         :ok <- File.mkdir_p(Path.dirname(abs_path(track.rel_path))),
         :ok <- replace_file(stage, track.rel_path) do
      {:ok, :imported}
    end
  end

  defp publish_copy(stage, info, item) do
    dest_rel =
      ensure_unique(Path.join("_Inbox", truthful_filename(info)), nil, info.content_sha256)

    attrs =
      info
      |> Map.merge(%{
        filename: Path.basename(dest_rel),
        rel_path: dest_rel,
        source_playlist: "import",
        status: :present,
        last_scanned_at: DateTime.utc_now(:second)
      })
      |> overlay_names(item)

    with {:ok, track} <- Tracks.upsert_by_path(attrs),
         :ok <- Preparation.start(track),
         :ok <- File.rename(stage, abs_path(dest_rel)) do
      {:ok, :imported}
    end
  end

  # A source with a lying extension (a .mpeg that is an mp3, an .mp4 that is an
  # .m4a) lands in the library under the extension its CONTENT earns. The bytes
  # are copied untouched — mp3-in-.mpeg IS an mp3 file and m4a IS an mp4
  # container, so renaming is normalization, not transcoding.
  defp truthful_filename(%{filename: filename} = info) do
    case FileInfo.corrective_ext(info) do
      nil -> filename
      ext -> Path.rootname(filename) <> ext
    end
  end

  # Overlay the reviewed artist/title onto the file's tags, ignoring blanks.
  defp overlay_names(attrs, item) do
    attrs
    |> maybe_put(:tag_artist, item["artist"])
    |> maybe_put(:tag_title, item["title"])
  end

  defp maybe_put(attrs, _key, value) when value in [nil, ""], do: attrs
  defp maybe_put(attrs, key, value), do: Map.put(attrs, key, value)

  @doc """
  Read-only enrich-before-import dry run: previews what an import of `source`
  (a folder or a single audio file) would create, WITHOUT touching disk or DB.

  Returns one row per candidate audio file with the proposed `artist`/`title`
  (heuristic from tags or the filename, optionally refined by the AI when
  `opts[:ai]` — the default), plus `duplicate: true` for files whose content
  hash already plays in the library. The user reviews/edits these before the
  real, copying import runs (`import_files/3`).

  Writes nothing — no `File.cp`/`File.write`, no `Repo`/`Tracks` mutation.
  """
  @spec preview_import(String.t(), keyword()) :: {:ok, [map()]} | {:error, :not_found}
  def preview_import(source, opts \\ []) do
    source = Path.expand(source)

    cond do
      File.dir?(source) -> {:ok, source |> FileInfo.importable_files() |> build_rows(opts)}
      File.regular?(source) and FileInfo.importable?(source) -> {:ok, build_rows([source], opts)}
      true -> {:error, :not_found}
    end
  end

  # Build a preview row per file (read-only), then optionally refine the
  # artist-less ones with one batched AI call (mirrors YouTube.refine_titles).
  # Finally flag fuzzy near-dups (same artist+title as a present track) — computed
  # after refinement so AI-filled names count too, and distinct from an exact
  # content-hash match, which is either a `duplicate` or a song getting its file back.
  defp build_rows(paths, opts) do
    songs = songs_by_hash()
    present_sigs = Tracks.present_signatures()

    paths
    |> Enum.map(&base_row(&1, songs))
    |> refine_rows(Keyword.get(opts, :ai, true))
    |> Enum.map(&flag_near_dup(&1, present_sigs, songs))
  end

  defp flag_near_dup(row, present_sigs, songs) do
    sig = Tracks.signature(Normalize.normalize(row.artist), Normalize.normalize(row.title))
    near? = not is_nil(sig) and sig in present_sigs and not is_map_key(songs, row.sha256)
    Map.put(row, :near_dup, near?)
  end

  defp base_row(path, songs) do
    info = FileInfo.read(path)
    sha = info[:content_sha256]
    %{artist: artist, title: title} = proposed_names(info)

    %{
      source_path: path,
      filename: info.filename,
      artist: artist,
      title: title,
      duration_ms: info[:duration_ms],
      format: info[:format],
      sha256: sha,
      duplicate: songs |> Map.get(sha, []) |> Enum.any?(&holds?(&1, sha))
    }
  end

  # Tags win; otherwise parse the filename (sans extension) with the heuristic.
  defp proposed_names(info) do
    case {info[:tag_artist], info[:tag_title]} do
      {artist, title} when is_binary(artist) and is_binary(title) ->
        %{artist: artist, title: title}

      {artist, _title} ->
        stem = Path.rootname(info.filename)
        parsed = TitleParser.parse(stem)
        %{artist: artist || parsed.artist, title: info[:tag_title] || parsed.title}
    end
  end

  # Only refine rows still missing a clean artist; one batched parse_titles call.
  defp refine_rows(rows, false), do: rows

  defp refine_rows(rows, true) do
    ambiguous = Enum.filter(rows, &is_nil(&1.artist))

    with [_ | _] <- ambiguous,
         {:ok, parsed} <- MetadataAI.parse_titles(Enum.map(ambiguous, &raw_title/1)) do
      overlay = ambiguous |> Enum.zip(parsed) |> Map.new(fn {row, p} -> {row.source_path, p} end)
      Enum.map(rows, &apply_overlay(&1, overlay[&1.source_path]))
    else
      _ -> rows
    end
  end

  defp apply_overlay(row, %{artist: a, title: t}), do: %{row | artist: a, title: t}
  defp apply_overlay(row, _none), do: row

  defp raw_title(row), do: row.title || Path.rootname(row.filename)

  @doc """
  Effective audio attrs for a track: the Soundcharts value, falling back to the
  locally-detected one (energy is Soundcharts-only). The track must have
  `:soundcharts_song` preloaded.
  """
  @spec effective(Track.t()) :: %{
          camelot: String.t() | nil,
          bpm: number() | nil,
          energy: float() | nil
        }
  def effective(%Track{} = track) do
    song = track.soundcharts_song

    %{
      camelot: track.camelot_manual || (song && song.camelot) || track.camelot_detected,
      bpm: track.bpm_manual || (song && song.tempo_bpm) || track.bpm_detected,
      energy: song && song.energy
    }
  end

  @doc "Estado efetivo de Ouro {bool, motivo} — fachada de UI sobre Beatgrid.Gold."
  defdelegate gold(track), to: Gold, as: :effective

  @doc "Alterna o override manual de Ouro: nil → oposto do efetivo; setado → volta a automático."
  @spec toggle_gold(Track.t()) :: {:ok, Track.t()} | {:error, Ecto.Changeset.t()}
  def toggle_gold(%Track{gold_manual: nil} = track) do
    {is_gold, _} = Gold.effective(track)
    Tracks.update(track, %{gold_manual: not is_gold})
  end

  def toggle_gold(%Track{} = track), do: Tracks.update(track, %{gold_manual: nil})

  @doc "Identity of the catalogue file shown in a permanent deletion prompt."
  @spec deletion_version(Track.t()) :: String.t()
  def deletion_version(%Track{} = track) do
    # Gain publishes a new file before a scan refreshes the indexed hash.
    identity =
      {track.id, track.rel_path, track.content_sha256, track.file_size_bytes, track.status,
       track.tag_artist, track.tag_title, track.gain_applied_at, track.gain_applied_db,
       track.filename, track.source_playlist, track.inserted_at, track.updated_at}

    :sha256
    |> :crypto.hash(:erlang.term_to_binary(identity))
    |> Base.url_encode64(padding: false)
  end

  @type deletion :: %{
          id: Ecto.UUID.t(),
          rel_path: String.t(),
          version: String.t(),
          token: String.t(),
          title: String.t() | nil,
          artist: String.t() | nil,
          file: :absent | {tuple(), String.t()},
          recognized?: boolean()
        }

  @doc """
  Pin the selected catalogue entry and disk bytes before displaying the warning. Bytes the app
  never saw are not `recognized?`, and the warning has to say so.
  """
  @spec prepare_deletion(Track.t(), term()) :: {:ok, deletion()} | {:error, term()}
  def prepare_deletion(%Track{} = track, version) do
    with :ok <- check_deletion(track, version),
         :ok <- check_deletion(Tracks.get(track.id), version),
         {:ok, file} <- deletion_file(track),
         {:ok, recognized?} <- recognize(track, file) do
      {:ok,
       %{
         id: track.id,
         rel_path: track.rel_path,
         title: track.tag_title,
         artist: track.tag_artist,
         version: version,
         token: Uniq.UUID.uuid7(),
         file: file,
         recognized?: recognized?
       }}
    end
  end

  defp check_deletion(nil, _version), do: {:error, :source_missing}

  defp check_deletion(track, version) do
    if deletion_version(track) == version, do: :ok, else: {:error, :source_changed}
  end

  @doc "Whether `sha` is the catalogued recording, or that recording as the app rewrote it."
  @spec known_bytes?(Track.t(), String.t() | nil) :: boolean()
  def known_bytes?(%Track{content_sha256: indexed, written_sha256: written} = track, sha) do
    is_binary(sha) and
      (sha in [indexed, written] or
         (is_binary(indexed) and is_nil(written) and Operations.wrote_unrecorded?(track.id)))
  end

  # Another program may have tagged this recording, or put another one in its place. The bytes
  # of another track, or another length, are never offered. The rest is for the DJ to hear.
  defp recognize(_track, :absent), do: {:ok, true}

  defp recognize(track, {_stamp, digest}) do
    cond do
      known_bytes?(track, digest) -> {:ok, true}
      Tracks.bytes_elsewhere?(track.id, digest) -> {:error, :different_take}
      keeps_length?(track) -> {:ok, false}
      true -> {:error, :different_take}
    end
  end

  defp keeps_length?(track) do
    case Audio.read_metadata(abs_path(track.rel_path)) do
      {:ok, %{duration_ms: ms}} -> SameTake.same_length?(track.duration_ms, ms)
      {:error, _unreadable} -> false
    end
  end

  defp deletion_file(track) do
    with {:ok, stamp} <- deletion_stamp(track), do: deletion_identity(track, stamp)
  end

  defp deletion_identity(_track, :absent) do
    with :ok <- FileInfo.check_library_root(library_root()), do: {:ok, :absent}
  end

  defp deletion_identity(track, stamp) do
    with digest when is_binary(digest) <- FileInfo.sha256(abs_path(track.rel_path)),
         {:ok, ^stamp} <- deletion_stamp(track) do
      {:ok, {stamp, digest}}
    else
      _ -> {:error, :source_changed}
    end
  end

  # lstat on the leaf alone follows links in every preceding directory.
  # Repeat the walk before and after hashing and immediately before removal.
  defp deletion_stamp(track) do
    parts = String.split(track.rel_path, "/")

    if Enum.any?(parts, &(&1 in ["", ".", ".."])),
      do: {:error, :outside_root},
      else: deletion_stamp(library_root(), parts)
  end

  defp deletion_stamp(path, remaining) do
    case FileInfo.entry(library_root(), path) do
      {:ok, %{type: :directory}} when remaining != [] ->
        [part | rest] = remaining
        deletion_stamp(Path.join(path, part), rest)

      {:ok, %{type: :regular} = stat} when remaining == [] ->
        {:ok,
         {stat.major_device, stat.minor_device, stat.inode, stat.size, stat.mtime, stat.ctime}}

      {:ok, %{type: :symlink}} ->
        {:error, :outside_root}

      {:error, :enoent} ->
        {:ok, :absent}

      _ ->
        {:error, :unreadable}
    end
  end

  @doc "Delete only the revision and disk identity retained by the caller on the server."
  @spec hard_delete(Track.t(), term()) :: {:ok, Track.t()} | {:error, term()}
  def hard_delete(%Track{id: id} = track, %{id: id, version: version, file: file}) do
    with :ok <- check_deletion(track, version) do
      BoothQueue.record_leaves(track, fn -> delete_confirmed(track, version, file) end)
    end
  end

  def hard_delete(%Track{}, _invalid), do: {:error, :source_changed}

  @doc "Immediate removal for callers without a separate prompt, of bytes the app knows."
  @spec hard_delete(Track.t()) :: {:ok, Track.t()} | {:error, term()}
  def hard_delete(%Track{} = track) do
    case prepare_deletion(track, deletion_version(track)) do
      {:ok, %{recognized?: false}} -> {:error, :source_changed}
      {:ok, prompt} -> hard_delete(track, prompt)
      {:error, _reason} = error -> error
    end
  end

  defp delete_confirmed(track, version, file) do
    Repo.transact(fn -> delete_locked(track, version, file) end)
  end

  defp delete_locked(track, version, file) do
    with {:ok, current} <- lock_source(track),
         :ok <- check_deletion(current, version),
         {:ok, ^file} <- deletion_file(current),
         {:ok, deleted} <- Tracks.delete(current),
         :ok <- remove_file(current, file) do
      {:ok, deleted}
    else
      {:ok, _changed} -> {:error, :source_changed}
      {:error, _} = error -> error
    end
  end

  # Recheck after the database work. A missing file permits catalogue cleanup
  # only, never an unlink if a file has appeared in the meantime.
  defp remove_file(track, file) do
    path = abs_path(track.rel_path)
    keep = file == :absent or shared_file?(track)
    stamp = if file == :absent, do: :absent, else: elem(file, 0)

    with {:ok, ^stamp} <- deletion_stamp(track),
         :ok <- if(keep, do: :ok, else: File.rm(path)) do
      :ok
    else
      {:ok, _changed} -> {:error, :source_changed}
      {:error, :enoent} -> {:error, :source_changed}
      {:error, _} = error -> error
    end
  end

  @doc """
  Moves a track directly into the genre folder `folder_key`: relocates the file,
  records an undoable `:move` operation (with the ORIGINAL `rel_path` as `from`, so
  the undo can put it back) and writes the genre ID3 tag. Returns the moved track
  and the operation's `batch_id`. Rejects an unknown folder (`:unknown_folder`) and
  a no-op move into the track's current folder (`:already_there`).
  """
  @spec move_to_folder(Track.t(), String.t()) ::
          {:ok, Track.t(), Ecto.UUID.t()} | {:error, term()}
  def move_to_folder(%Track{} = track, folder_key) do
    move_in_batch(track, folder_key, Uniq.UUID.uuid7())
  end

  @doc """
  Moves several tracks (by id) into `folder_key` under one shared `batch_id` (so a
  single "Desfazer" reverts the whole batch). Tracks that can't move — missing id,
  unknown folder, already in the folder, or a relocate error — count as `failed`.
  Returns `%{moved, failed, batch_id}`.
  """
  @spec move_many([Ecto.UUID.t()], String.t()) :: %{
          moved: non_neg_integer(),
          failed: non_neg_integer(),
          batch_id: Ecto.UUID.t()
        }
  def move_many(track_ids, folder_key) do
    batch_id = Uniq.UUID.uuid7()

    results =
      Enum.map(track_ids, fn id ->
        case Tracks.get(id) do
          %Track{} = t -> move_one_in_batch(t, folder_key, batch_id)
          _ -> :failed
        end
      end)

    %{
      moved: Enum.count(results, &(&1 == :moved)),
      failed: Enum.count(results, &(&1 == :failed)),
      batch_id: batch_id
    }
  end

  defp move_one_in_batch(track, folder_key, batch_id) do
    case move_in_batch(track, folder_key, batch_id) do
      {:ok, _moved, _batch_id} -> :moved
      {:error, _} -> :failed
    end
  end

  defp move_in_batch(%Track{} = track, folder_key, batch_id) do
    with {:ok, dir} <- GenreFolders.destination_dir(folder_key),
         {:ok, {moved, move, previous_genre}} <-
           transact_publication(fn -> publish_manual_move(track, folder_key, dir, batch_id) end) do
      tag_current_move(moved, move, previous_genre)
      {:ok, moved, batch_id}
    end
  end

  defp tag_current_move(moved, move, previous_genre) do
    Operations.transact_current_move(moved, move, fn current ->
      if current.tag_genre == previous_genre,
        do: write_genre_tag(current, previous_genre, move.batch_id),
        else: {:error, :tag_changed}
    end)
  end

  defp publish_manual_move(track, folder_key, dir, batch_id) do
    with {:ok, current} <- lock_source(track),
         :ok <- ensure_in_library(current),
         :ok <- ensure_not_already_there(current, folder_key),
         :ok <- check_source(abs_path(current.rel_path)),
         {:ok, move} <-
           Operations.record(%{
             track_id: current.id,
             kind: :move,
             from: current.rel_path,
             to: folder_key,
             batch_id: batch_id
           }),
         {:ok, moved} <-
           move_file(current, Path.join(dir, current.filename), %{genre_folder: folder_key}) do
      {:ok, {moved, move, current.tag_genre}}
    end
  end

  # The genre tag write joins the move's batch, so "Desfazer" restores the old tag too.
  defp write_genre_tag(moved, previous_genre, batch_id) do
    with {:ok, tagged} <- Tagging.write_genre(moved) do
      Operations.record(%{
        track_id: moved.id,
        kind: :tag,
        from: previous_genre,
        to: tagged.tag_genre,
        batch_id: batch_id,
        suggestion_id: nil
      })
    end
  end

  # A quarantined track leaves through Resgate, which also gives it its status back.
  defp ensure_in_library(%Track{status: :quarantined}), do: {:error, :quarantined}
  defp ensure_in_library(_track), do: :ok

  defp ensure_not_already_there(%Track{genre_folder: key}, key), do: {:error, :already_there}
  defp ensure_not_already_there(_track, _folder_key), do: :ok

  @doc """
  Moves a track's file to `dest_rel` (relative to the library root) and updates
  the row's `rel_path` and `genre_folder`. Never overwrites an existing file —
  a colliding destination gets a unique " (N)" suffix.
  """
  @spec relocate(Track.t(), String.t(), String.t() | nil) :: {:ok, Track.t()} | {:error, term()}
  def relocate(track, dest_rel, genre_folder) do
    do_move(track, dest_rel, %{genre_folder: genre_folder})
  end

  @doc """
  Sends a track back to the folder of `from_rel`, the path a move took it from, under
  the name it has now. Only a number the move added on a collision goes away again.
  """
  @spec return_to_folder(Track.t(), String.t()) :: {:ok, Track.t()} | {:error, term()}
  def return_to_folder(track, from_rel) do
    old = Path.basename(from_rel)
    name = if Filename.same_name?(track.filename, old), do: old, else: track.filename
    relocate(track, replace_filename(from_rel, name), genre_folder_for_rel(from_rel))
  end

  @doc """
  Renames a track's file in place (same directory) to `new_filename`, updating
  the row's `filename` and `rel_path`. Never overwrites — a colliding name gets
  a unique " (N)" suffix. `new_filename` must be a bare filename: any path
  component (slashes, "..", absolute paths) is rejected so a rename can never
  escape the track's directory.
  """
  @spec rename(Track.t(), String.t()) :: {:ok, Track.t()} | {:error, term()}
  def rename(track, new_filename) do
    with {:ok, safe} <- safe_filename(new_filename) do
      dest_rel = replace_filename(track.rel_path, safe)
      do_move(track, dest_rel, %{})
    end
  end

  @doc "Applies a reviewed name, resolving generated collisions under the publication lock."
  @spec rename_reviewed(Track.t(), String.t() | {String.t(), String.t(), pos_integer()}) ::
          {:ok, Track.t()} | {:error, term()}
  def rename_reviewed(track, target) do
    with_source(track, fn current ->
      with :ok <- ensure_in_library(current),
           {:ok, rel} <- reviewed_path(current, target),
           do: move_to_path(current, rel, %{})
    end)
  end

  @doc """
  What a proposal's card tells the DJ after a rename or move that can still work once
  something changes, or nil when trying again cannot help.
  """
  @spec retry_hint(term()) :: String.t() | nil
  def retry_hint({:error, %Beatgrid.Error{code: :filename_too_long}}),
    do: "O nome não cabe nesta pasta. Edite a sugestão com um nome mais curto."

  def retry_hint({:error, :invalid_filename}),
    do: "O nome do arquivo não pode ter barra. Edite a sugestão."

  def retry_hint({:error, :source_missing}),
    do: "O arquivo não está na pasta onde deveria. Confira em Resgate e aplique de novo."

  def retry_hint({:error, :quarantined}),
    do: "A faixa está na quarentena. Restaure em Resgate e aplique de novo."

  def retry_hint({:error, reason}) when is_atom(reason) do
    if :file.format_error(reason) != ~c"unknown POSIX error",
      do: "O disco recusou a mudança (#{reason}). Aplique de novo."
  end

  def retry_hint(_permanent), do: nil

  defp reviewed_path(track, {artist, title, version}) do
    available_credit_path(
      artist,
      title,
      Path.extname(track.filename),
      Path.dirname(track.rel_path),
      track.rel_path,
      version
    )
  end

  defp reviewed_path(track, name) do
    with {:ok, safe} <- safe_filename(name) do
      requested = replace_filename(track.rel_path, safe)
      rel = free_path(requested, track.rel_path)
      with :ok <- Filename.check_path(rel), do: {:ok, rel}
    end
  end

  # A rename target must be a bare filename. `Path.basename/1` collapses any
  # directory part to the last segment; if that differs from the input the user
  # typed a path (or "..", or a leading "/") — reject it rather than silently
  # moving the file somewhere else.
  defp safe_filename(name) do
    trimmed = String.trim(name)

    if trimmed in ["", ".", ".."] or Path.basename(trimmed) != trimmed,
      do: {:error, :invalid_filename},
      else: {:ok, trimmed}
  end

  @doc "Moves a track into `_Quarantine` and flags its status. Never deletes."
  @spec quarantine(Track.t()) :: {:ok, Track.t()} | {:error, term()}
  def quarantine(%Track{status: :quarantined}), do: {:error, :already_quarantined}

  def quarantine(track),
    do: BoothQueue.record_leaves(track, fn -> with_source(track, &quarantine_locked(&1, nil)) end)

  @doc "Quarantines a track the DJ chose and records its folder, so Resgate can send it back."
  @spec quarantine_by_hand(Track.t(), Ecto.UUID.t()) :: {:ok, Track.t()} | {:error, term()}
  def quarantine_by_hand(%Track{status: :quarantined}, _batch), do: {:error, :already_quarantined}

  def quarantine_by_hand(track, batch_id),
    do: BoothQueue.record_leaves(track, fn -> set_aside_by_hand(track, batch_id) end)

  defp set_aside_by_hand(track, batch_id) do
    with_source(track, fn %{rel_path: from} = current ->
      # Moving the file comes last: nothing after it may roll the catalogue back.
      to = ensure_unique(Path.join("_Quarantine", current.filename))

      operation = %{
        track_id: current.id,
        kind: :quarantine,
        from: from,
        to: to,
        batch_id: batch_id,
        suggestion_id: nil
      }

      with {:ok, _} <- Operations.record(operation), do: quarantine_locked(current, nil)
    end)
  end

  @doc "Keep a confirmed video's replacement on the quarantined row, never in either audio file."
  @spec quarantine_duplicate(Track.t(), Ecto.UUID.t(), Track.t()) ::
          {:ok, Track.t()} | {:error, term()}
  def quarantine_duplicate(track, group_id, keeper) do
    with_source(track, fn current ->
      reference = replacement(current, group_id, keeper)
      quarantine_locked(current, reference)
    end)
  end

  defp replacement(%{source_playlist: "youtube"}, group_id, %{content_sha256: sha, id: id})
       when is_binary(sha) and sha != "",
       do: %{"group" => group_id, "id" => id, "sha" => sha}

  defp replacement(_, _, _), do: nil

  defp quarantine_locked(track, reference) do
    attrs = with_replacement(%{status: :quarantined, genre_folder: nil}, track, reference)

    if shared_file?(track),
      do: {:error, :shared_file},
      else: move_file(track, Path.join("_Quarantine", track.filename), attrs)
  end

  defp with_replacement(attrs, track, nil) do
    tags = track.raw_tags || %{}

    if Map.has_key?(tags, "dedup_replacement"),
      do: Map.put(attrs, :raw_tags, Map.delete(tags, "dedup_replacement")),
      else: attrs
  end

  defp with_replacement(attrs, track, reference),
    do: Map.put(attrs, :raw_tags, Map.put(track.raw_tags || %{}, "dedup_replacement", reference))

  @doc """
  Restores a quarantined track back to `dest_rel` (its original path): moves the
  file out of `_Quarantine`, flips the status back to `:present` and recomputes
  the genre folder from the destination path. The inverse of `quarantine/1`.
  """
  @spec restore_from_quarantine(Track.t(), String.t()) :: {:ok, Track.t()} | {:error, term()}
  def restore_from_quarantine(track, dest_rel) do
    attrs = %{status: :present, genre_folder: genre_folder_for_rel(dest_rel)}

    with_source(track, fn current ->
      move_file(current, dest_rel, with_replacement(attrs, current, nil))
    end)
  end

  @doc "Genre-folder key whose `dir_name` is the top segment of `rel`, or nil."
  @spec genre_folder_for_rel(String.t()) :: String.t() | nil
  def genre_folder_for_rel(rel) do
    top = rel |> Path.split() |> List.first()
    Enum.find_value(GenreFolders.list_destinations(), fn f -> if f.dir_name == top, do: f.key end)
  end

  defp do_move(track, dest_rel, extra_attrs) do
    with_source(track, fn current ->
      with :ok <- ensure_in_library(current), do: move_file(current, dest_rel, extra_attrs)
    end)
  end

  defp with_source(track, action) do
    transact_publication(fn ->
      with {:ok, current} <- lock_source(track),
           :ok <- check_source(abs_path(current.rel_path)),
           do: action.(current)
    end)
  end

  defp move_file(%Track{rel_path: rel} = track, rel, extra_attrs),
    do: Tracks.update(track, extra_attrs)

  defp move_file(track, dest_rel, extra_attrs),
    do: move_to_path(track, free_path(dest_rel, track.rel_path), extra_attrs)

  defp move_to_path(%Track{rel_path: rel} = track, rel, extra_attrs),
    do: Tracks.update(track, extra_attrs)

  defp move_to_path(track, rel, extra_attrs) do
    dest = abs_path(rel)
    attrs = Map.merge(extra_attrs, %{rel_path: rel, filename: Path.basename(rel)})

    with :ok <- check_within_root(dest),
         {:ok, moved} <- Tracks.update(track, attrs),
         :ok <- File.mkdir_p(Path.dirname(dest)),
         :ok <- File.rename(abs_path(track.rel_path), dest) do
      {:ok, moved}
    end
  end

  @doc """
  Serializes publication of library files with their catalogue changes. Prepare the
  bytes first, then select the final name and publish under this transaction.
  """
  @spec transact_publication((-> {:ok, result} | {:error, reason})) ::
          {:ok, result} | {:error, reason}
        when result: term(), reason: term()
  def transact_publication(publish) do
    Repo.transact(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(918253107)")
      publish.()
    end)
  end

  @doc """
  Moves a finished file onto `rel`. Whatever was there goes to `_Quarantine`
  first, because the library never deletes audio on its own. Call it last, inside
  `transact_publication/1`.
  """
  @spec replace_file(Path.t(), String.t()) :: :ok | {:error, File.posix()}
  def replace_file(source, rel) do
    with :ok <- set_aside(rel), do: File.rename(source, abs_path(rel))
  end

  defp set_aside(rel) do
    if File.exists?(abs_path(rel)) do
      aside = ensure_unique(Path.join("_Quarantine", Path.basename(rel)))

      with :ok <- File.mkdir_p(abs_path("_Quarantine")),
           do: File.rename(abs_path(rel), abs_path(aside))
    else
      :ok
    end
  end

  defp lock_source(track) do
    case Tracks.lock_at_path(track.id, track.rel_path) do
      nil -> {:error, :source_missing}
      current -> {:ok, current}
    end
  end

  defp check_source(src), do: if(File.exists?(src), do: :ok, else: {:error, :source_missing})

  # Never move a file outside the managed library root, even if a caller hands us
  # a crafted destination. Compares fully-expanded paths with a trailing-separator
  # guard so a sibling dir sharing the root's prefix (".../lib-evil") can't pass.
  defp check_within_root(dest) do
    root = Path.expand(library_root())
    expanded = Path.expand(dest)

    if expanded == root or String.starts_with?(expanded, root <> "/"),
      do: :ok,
      else: {:error, :outside_root}
  end

  defp abs_path(rel), do: Path.join(library_root(), rel)

  @doc "Returns the first path free both on disk and in the catalogue."
  @spec unique_rel_path(String.t()) :: String.t()
  def unique_rel_path(rel), do: ensure_unique(rel)

  defp free_path(rel, owned),
    do: if(own_path?(rel, owned), do: rel, else: ensure_unique(rel, owned))

  # macOS sees "xote.mp3" and "Xote.mp3" as one file, so a track's new spelling is not a
  # collision with itself.
  defp own_path?(rel, rel), do: true
  defp own_path?(_rel, nil), do: false

  defp own_path?(rel, owned) do
    fold(rel) == fold(owned) and file_id(rel) == file_id(owned) and not reserved_path?(rel, owned)
  end

  defp fold(rel), do: rel |> String.normalize(:nfc) |> String.downcase()

  defp file_id(rel) do
    with {:ok, stat} <- File.stat(abs_path(rel)), do: {stat.major_device, stat.inode}
  end

  # Entries written before the other spelling was reserved can still name one file.
  defp shared_file?(%{id: id, rel_path: rel}) do
    File.exists?(abs_path(rel)) and
      Enum.any?(Tracks.list_at_path(rel), &(&1.id != id and file_id(&1.rel_path) == file_id(rel)))
  end

  defp ensure_unique(rel, owned \\ nil, restore_sha \\ nil) do
    if File.exists?(abs_path(rel)) or reserved_path?(rel, owned, restore_sha),
      do: ensure_unique(bump(rel), owned, restore_sha),
      else: rel
  end

  @doc "Fits the artist and title around each collision number, accepting the recording's own path."
  @spec available_credit_path(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          pos_integer()
        ) ::
          {:ok, String.t()} | {:error, Beatgrid.Error.t()}
  def available_credit_path(artist, title, ext, dir, owned \\ nil, version \\ 1) do
    with {:ok, name} <- Filename.canonical(artist, title, ext, dir, version) do
      rel = if dir == ".", do: name, else: Path.join(dir, name)

      if not own_path?(rel, owned) and (File.exists?(abs_path(rel)) or reserved_path?(rel, owned)),
        do: available_credit_path(artist, title, ext, dir, owned, version + 1),
        else: {:ok, rel}
    end
  end

  # Taken by any entry but the track's own, even one whose file is gone.
  defp reserved_path?(rel, owned, restore_sha \\ nil) do
    Enum.any?(Tracks.list_at_path(rel), fn
      %{rel_path: ^owned} ->
        false

      %{rel_path: ^rel, status: :missing, content_sha256: sha} ->
        is_nil(sha) or sha != restore_sha

      _other ->
        true
    end)
  end

  defp bump(rel) do
    {stem, number, ext} = Filename.split_number(Path.basename(rel))
    replace_filename(rel, "#{stem} (#{number + 1})#{ext}")
  end

  defp replace_filename(rel, name) do
    case Path.dirname(rel) do
      "." -> name
      dir -> Path.join(dir, name)
    end
  end

  defp songs_by_hash do
    Tracks.list_by(status: :present)
    |> Enum.filter(& &1.content_sha256)
    |> Enum.group_by(& &1.content_sha256)
  end
end
