defmodule Beatgrid.Library.FileInfo do
  @moduledoc """
  Reads file-level + audio-metadata + quality attributes for one audio file,
  without any path-derived organization fields. Shared by the scanner and the
  importer (each adds its own `rel_path`, `source_playlist`, etc.).
  """
  alias Beatgrid.{Audio, Error}
  alias Beatgrid.Library.{Quality, Track}

  @excluded_library_dirs ~w(_Backups _Mixes)
  @audio_exts ~w(.mp3 .m4a .flac .wav .aac .ogg)

  # Containers downloaders hand out that often carry pure audio (a .mpeg that IS
  # an mp3, an .mp4 with only an aac stream). They qualify as import candidates
  # only when a probe confirms an audio stream — never by extension alone.
  @container_exts ~w(.mp4 .mpeg .mpg .mov .webm .m4v .mkv)

  @doc "Lists playable tracks and quarantine entries, excluding backups and the mix cache."
  @spec library_audio_files(String.t()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def library_audio_files(root) do
    Enum.reduce_while(walk(root, @excluded_library_dirs), {:ok, []}, fn
      {:ok, path}, {:ok, paths} ->
        {:cont, {:ok, if(audio?(path), do: [path | paths], else: paths)}}

      {:error, _} = error, _ ->
        {:halt, error}
    end)
  end

  @doc "Returns absent catalogue paths or a storage error when their absence cannot be confirmed."
  @spec missing_library_paths(String.t(), [String.t()]) ::
          {:ok, [String.t()]} | {:error, Error.t()}
  def missing_library_paths(root, candidates) do
    missing =
      Enum.reduce_while(candidates, {:ok, []}, fn rel, {:ok, paths} ->
        case current_library_file(root, rel) do
          :present -> {:cont, {:ok, paths}}
          :absent -> {:cont, {:ok, [rel | paths]}}
          {:error, _} = error -> {:halt, error}
        end
      end)

    with {:ok, paths} <- missing, :ok <- check_library_root(root), do: {:ok, paths}
  end

  defp current_library_file(root, rel) do
    if library_audio_path?(rel) do
      path = Path.join(root, rel)

      case File.stat(path) do
        {:ok, %{type: :regular}} -> :present
        {:ok, _other} -> :absent
        {:error, reason} when reason in [:enoent, :enotdir] -> :absent
        {:error, reason} -> listing_error(path, reason)
      end
    else
      :absent
    end
  end

  defp library_audio_path?(rel) do
    [top | _] = parts = String.split(rel, "/")

    audio?(rel) and top not in @excluded_library_dirs and
      Enum.all?(parts, &(&1 not in ["", ".", ".."]))
  end

  @doc "Stats an entry without following links. Only the library folder itself may be one."
  @spec entry(String.t(), String.t()) :: {:ok, File.Stat.t()} | {:error, File.posix()}
  def entry(root, root), do: File.stat(root, time: :posix)
  def entry(_root, path), do: File.lstat(path, time: :posix)

  @doc "ENOENT for individual paths is inconclusive if the root also disappeared."
  @spec check_library_root(String.t()) :: :ok | {:error, Error.t()}
  def check_library_root(root) do
    case File.stat(root) do
      {:ok, %{type: :directory, access: mode}} when mode in [:read, :read_write] -> :ok
      {:ok, %{type: :directory}} -> listing_error(root, :eacces)
      {:ok, _other} -> listing_error(root, :enotdir)
      {:error, reason} -> listing_error(root, reason)
    end
  end

  @doc """
  Lists import candidates under `root`: audio files by extension, plus container
  files (`.mp4`, `.mpeg`, …) whose probe finds an audio stream. The scanner keeps
  using audio extensions for the managed library.
  """
  @spec importable_files(String.t()) :: [String.t()]
  def importable_files(root), do: for({:ok, path} <- walk(root), importable?(path), do: path)

  @doc """
  Cheap extension-only screen: could this file be importable? Used by listings
  that must not shell out per entry; `importable?/1` adds the probe.
  """
  @spec candidate?(String.t()) :: boolean()
  def candidate?(path), do: audio?(path) or container?(path)

  @spec importable?(String.t()) :: boolean()
  def importable?(path), do: audio?(path) or (container?(path) and probed_audio?(path))

  @spec audio?(String.t()) :: boolean()
  def audio?(path), do: String.downcase(Path.extname(path)) in @audio_exts

  defp container?(path), do: String.downcase(Path.extname(path)) in @container_exts

  defp probed_audio?(path), do: match?({:ok, _metadata}, Audio.read_metadata(path))

  @doc "Attributes for one file: identity, audio properties, tags, and quality issues."
  @spec read(String.t(), keyword()) :: map()
  def read(abs, opts \\ []) do
    filename = opts[:filename] || Path.basename(abs)
    metadata = Audio.read_metadata(abs)

    attributes(filename, metadata, file_size(abs), sha256(abs))
  end

  @doc "What `read/2` learns about the audio itself, without names or tags."
  @spec audio_facts(String.t()) :: map()
  def audio_facts(abs) do
    abs
    |> read()
    |> Map.take(~w(content_sha256 file_size_bytes format bitrate_kbps sample_rate_hz channels
                   duration_ms quality_issues)a)
  end

  @doc "Keeps the scanned file open until its metadata and digest have been accepted or discarded."
  @spec with_scan_file(Path.t(), (map(), File.Stat.t() -> result)) ::
          result | {:ok, :gone} | {:error, Error.t()}
        when result: term()
  def with_scan_file(path, publish) do
    case File.open(path, [:raw, :read, :binary, :read_ahead], &scan_open_file(&1, path, publish)) do
      {:ok, result} -> result
      {:error, reason} -> scan_path_error(path, reason)
    end
  end

  defp scan_open_file(file, path, publish) do
    with {:ok, record} <- :file.read_file_info(file, time: :posix),
         %File.Stat{type: :regular} = stat <- File.Stat.from_record(record),
         metadata = Audio.read_metadata(path),
         {:ok, digest} <- digest_file(file) do
      publish.(attributes(Path.basename(path), metadata, stat.size, digest), stat)
    else
      %File.Stat{} -> {:ok, :gone}
      {:error, reason} -> listing_error(path, reason)
    end
  end

  @doc "Checks the pathname against the original still-open file immediately before publication."
  @spec scan_version(Path.t(), File.Stat.t()) ::
          {:ok, :current | :changed | :gone} | {:error, Error.t()}
  def scan_version(path, observed) do
    case File.stat(path, time: :posix) do
      {:ok, %{type: :regular} = current} ->
        if signature(current) == signature(observed), do: {:ok, :current}, else: {:ok, :changed}

      {:ok, _other} ->
        {:ok, :gone}

      {:error, reason} ->
        scan_path_error(path, reason)
    end
  end

  # The open descriptor prevents inode reuse while ffprobe and the digest run.
  defp signature(stat), do: {stat.major_device, stat.inode, stat.size, stat.mtime, stat.ctime}

  defp scan_path_error(_path, reason) when reason in [:enoent, :enotdir, :eisdir],
    do: {:ok, :gone}

  defp scan_path_error(path, reason), do: listing_error(path, reason)

  defp attributes(filename, metadata, size, digest) do
    %{
      filename: filename,
      format: format_from_ext(filename),
      file_size_bytes: size,
      content_sha256: digest,
      quality_issues: Quality.detect(metadata)
    }
    |> merge_metadata(metadata)
    |> resolve_format(metadata)
  end

  @doc """
  The extension the file SHOULD have for its (probed) format — `nil` when the
  current one already tells the truth or the format is unknown. The importer
  uses this so a `.mpeg` that is an mp3 lands in the library as `.mp3`.
  """
  @spec corrective_ext(map()) :: String.t() | nil
  def corrective_ext(%{filename: filename, format: format}) do
    ext = canonical_ext(format)
    if ext && String.downcase(Path.extname(filename)) != ext, do: ext, else: nil
  end

  defp canonical_ext(:mp3), do: ".mp3"
  defp canonical_ext(:m4a), do: ".m4a"
  defp canonical_ext(:flac), do: ".flac"
  defp canonical_ext(:wav), do: ".wav"
  defp canonical_ext(:aac), do: ".aac"
  defp canonical_ext(:ogg), do: ".ogg"
  defp canonical_ext(:other), do: nil

  # A container extension says nothing about the audio inside; the probed
  # `format_name` does ("mp3", "mov,mp4,m4a,3gp,3g2,mj2", …).
  defp resolve_format(%{format: :other} = attrs, {:ok, %{format_name: name}})
       when is_binary(name),
       do: %{attrs | format: format_from_name(name)}

  defp resolve_format(attrs, _metadata), do: attrs

  # ffprobe's `format_name` is a comma-joined demuxer list — first marker wins.
  @format_markers [
    {"mp3", :mp3},
    {"mp4", :m4a},
    {"m4a", :m4a},
    {"mov", :m4a},
    {"flac", :flac},
    {"ogg", :ogg},
    {"wav", :wav},
    {"aac", :aac},
    {"adts", :aac}
  ]

  defp format_from_name(name) do
    Enum.find_value(@format_markers, :other, fn {marker, format} ->
      name =~ marker && format
    end)
  end

  defp walk(dir, excluded \\ []) do
    case File.ls(dir) do
      {:ok, entries} ->
        (entries -- excluded)
        |> Stream.reject(&hidden?/1)
        |> Stream.flat_map(&classify(Path.join(dir, &1)))

      {:error, reason} ->
        [listing_error(dir, reason)]
    end
  end

  # Unfinished work of this app (`.UUID.part`, `.tagging-*`) and what macOS leaves
  # on external drives (`._Song.mp3`, `.Trashes`) keep an audio extension.
  defp hidden?(name), do: String.starts_with?(name, ".")

  defp classify(path) do
    case File.stat(path) do
      {:ok, %{type: :directory}} -> walk(path)
      {:ok, %{type: :regular}} -> [{:ok, path}]
      {:ok, _other} -> []
      {:error, :enoent} -> missing_entry(path)
      {:error, reason} -> [listing_error(path, reason)]
    end
  end

  # A dangling link isn't an audio file. A listed entry that disappeared,
  # however, means the scan did not get a complete view of this directory.
  defp missing_entry(path) do
    case File.lstat(path) do
      {:ok, %{type: :symlink}} -> []
      _ -> [listing_error(path, :enoent)]
    end
  end

  defp listing_error(path, reason) do
    {:error,
     Error.new(:scan_unavailable, "Cannot read library entry", %{path: path, reason: reason})}
  end

  defp merge_metadata(attrs, {:ok, m}) do
    Map.merge(attrs, %{
      bitrate_kbps: m.bitrate_kbps,
      sample_rate_hz: m.sample_rate_hz,
      channels: m.channels,
      duration_ms: m.duration_ms,
      tag_title: clip(m.title),
      tag_artist: clip(m.artist),
      tag_album: clip(m.album),
      tag_album_artist: clip(m.album_artist),
      tag_year: m.year,
      tag_track_no: m.track_no,
      tag_isrc: clip(m.isrc),
      tag_genre: clip(m.genre),
      tag_comment: m.comment,
      raw_tags: m.raw_tags
    })
  end

  defp merge_metadata(attrs, {:error, _reason}), do: attrs

  # PostgreSQL counts Unicode codepoints in varchar columns.
  defp clip(text) when is_binary(text) do
    limit = Track.tag_max_length()

    if byte_size(text) <= limit do
      text
    else
      text |> Stream.unfold(&String.next_codepoint/1) |> Enum.take(limit) |> IO.iodata_to_binary()
    end
  end

  defp clip(other), do: other

  defp format_from_ext(path) do
    case String.downcase(Path.extname(path)) do
      ".mp3" -> :mp3
      ".m4a" -> :m4a
      ".flac" -> :flac
      ".wav" -> :wav
      ".aac" -> :aac
      ".ogg" -> :ogg
      _ -> :other
    end
  end

  defp file_size(abs) do
    case File.stat(abs) do
      {:ok, %{size: size}} -> size
      {:error, _reason} -> nil
    end
  end

  @doc "Streams the file content digest, returning nil when the audio cannot be read."
  @spec sha256(Path.t()) :: String.t() | nil
  def sha256(abs) do
    case File.open(abs, [:raw, :read, :binary, :read_ahead], &digest_file/1) do
      {:ok, {:ok, digest}} -> digest
      _ -> nil
    end
  end

  defp digest_file(file), do: digest_chunks(file, :crypto.hash_init(:sha256))

  defp digest_chunks(file, hash) do
    case :file.read(file, 65_536) do
      {:ok, bytes} -> digest_chunks(file, :crypto.hash_update(hash, bytes))
      :eof -> {:ok, Base.encode16(:crypto.hash_final(hash), case: :lower)}
      {:error, _} = error -> error
    end
  end
end
