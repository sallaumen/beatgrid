defmodule Beatgrid.Rescue do
  @moduledoc """
  The library's emergency room. Finds tracks that can no longer PLAY — files
  deleted outside the app (the scan never ran, so they still read `present`)
  and files that stopped decoding (the old in-place gain writer could
  half-write on a brutal kill) — and restores them from the pre-gain backups
  under `_Backups/Gain`, or brings a dedup-quarantined copy back.

  A restore or an adopted copy resets the applied gain and gets its loudness
  measured again, so the Painel's apply-gain flow picks the track up naturally
  afterwards. An adopted copy can be another cut of the song, so its length,
  beats, tempo, lyrics and automatic markers are read again too.
  """

  alias Beatgrid.Audio.IntegrityChecker
  alias Beatgrid.Library
  alias Beatgrid.Library.{FileInfo, GenreFolders, Health, Marker, Track, Tracks}
  alias Beatgrid.Loudness
  alias Beatgrid.Operations
  alias Beatgrid.Operations.Operation
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Rescue.{RescueQuery, SameTake, Transfer}
  alias Beatgrid.Sets

  alias Beatgrid.Workers.{
    AnalyzeWorker,
    IntegrityCheckWorker,
    LoudnessWorker,
    RestoreBackupsWorker
  }

  @adapter Application.compile_env(
             :beatgrid,
             [Beatgrid.Audio.IntegrityChecker, :adapter],
             Beatgrid.Audio.IntegrityCheckerCli
           )

  @topic "rescue"

  # Read from the audio: which recording it was, and what decides whether another copy keeps
  # the DJ's marks in time.
  @readings [
    :content_sha256,
    :duration_ms,
    :beat_times_ms,
    :bpm_detected,
    :camelot_detected,
    :analyzed_at
  ]

  @doc "Subscribe to census updates (`{:integrity_checked, track_id}`, `{:backups_restored, result}`)."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @topic)

  @doc """
  Checks one track's playability and persists the verdict. When the checker
  could not judge the file (timeout, ffmpeg missing), or the whole library folder
  is out of reach, nothing is stored and `{:error, {:unchecked, reason}}` comes back.
  """
  @spec check(Track.t()) ::
          {:ok, Track.t()}
          | {:error, :recording_changed | Ecto.Changeset.t() | IntegrityChecker.unchecked()}
  def check(%Track{} = track) do
    case judge(track) do
      {:error, {:unchecked, _reason}} = unchecked ->
        unchecked

      verdict ->
        reading = verdict |> integrity_attrs() |> clear_scan(track)

        with {:ok, updated} <- Tracks.update_reading(track, reading) do
          broadcast({:integrity_checked, updated.id})
          # The receipt of a swap lives only in the caller's copy.
          {:ok, %{updated | adoption_id: track.adoption_id}}
        end
    end
  end

  # The last scan could not read this file, and it plays now: somebody repaired it outside the
  # app. Its bytes stay unknown and the length known stays, as both guard a deletion.
  defp clear_scan(%{integrity_status: :ok} = reading, track) do
    with true <- :corrupt in track.quality_issues,
         %{quality_issues: now} = facts <- FileInfo.audio_facts(abs_path(track.rel_path)),
         false <- :corrupt in now do
      Map.merge(
        %{
          quality_issues: List.delete(track.quality_issues, :corrupt),
          duration_ms: track.duration_ms || facts[:duration_ms]
        },
        reading
      )
    else
      _nothing_to_clear -> reading
    end
  end

  defp clear_scan(reading, _track), do: reading

  defp judge(track) do
    with {:error, :enoent} = missing <- @adapter.check(abs_path(track.rel_path)) do
      case FileInfo.check_library_root(Library.library_root()) do
        :ok -> missing
        {:error, _unreadable} -> {:error, {:unchecked, :library_unavailable}}
      end
    end
  end

  @doc """
  Takes in a file another program changed, such as new tags from Serato, so the app can delete
  it or repair with it again. It must decode to the end and keep the length the catalogue
  knows: a file of another length may be another recording, and stays refused.

  The tags here stay as they are, and `content_sha256` still names the bytes first catalogued,
  which is how importing the original again finds this track.
  """
  @spec reread(Track.t()) :: {:ok, Track.t()} | {:error, term()}
  def reread(%Track{} = track) do
    path = abs_path(track.rel_path)

    with :ok <- Transfer.check_parents(track.rel_path),
         {:ok, %{type: :regular}} <- File.lstat(path),
         {:ok, %Track{} = read} <- FileInfo.with_scan_file(path, &take_in(track, path, &1, &2)) do
      broadcast({:integrity_checked, read.id})
      {:ok, read}
    else
      {:error, :enoent} -> {:error, :source_missing}
      {:ok, :gone} -> {:error, :source_missing}
      {:ok, _link_or_changed} -> {:error, :copy_changed}
      {:error, _reason} = error -> error
    end
  end

  defp take_in(track, path, attrs, version) do
    with true <- own_bytes?(track, attrs.content_sha256) || {:error, :different_take},
         {:ok, %{} = facts} <- decode_unchanged(path, attrs, version),
         true <- same_recording_length?(track, attrs, facts) || {:error, :different_take},
         do: Library.transact_publication(fn -> publish_reading(track, path, facts, version) end)
  end

  defp own_bytes?(track, sha),
    do: Library.known_bytes?(track, sha) or not Tracks.bytes_elsewhere?(track.id, sha)

  defp publish_reading(track, path, facts, version) do
    with %Track{status: status} = current when status in [:present, :quarantined] <-
           Tracks.lock_at_path(track.id, track.rel_path),
         {:ok, :current} <- FileInfo.scan_version(path, version) do
      sha = facts.content_sha256
      known = %{content_sha256: current.content_sha256 || sha, written_sha256: sha}

      with {:ok, stale} <- remeasure_beats(current, sha),
           do: Tracks.update(current, facts |> Map.merge(known) |> Map.merge(stale))
    else
      _changed -> {:error, :copy_changed}
    end
  end

  # Nothing proves that the audio is the one these beats came from, and a repair trusts them
  # to tell two takes apart.
  defp remeasure_beats(track, sha) do
    if Library.known_bytes?(track, sha) do
      {:ok, %{}}
    else
      with {:ok, _job} <- AnalyzeWorker.enqueue(track.id), do: {:ok, %{beat_times_ms: nil}}
    end
  end

  # The catalogue may hold what the header says or, after a check, what was decoded.
  defp same_recording_length?(%{duration_ms: nil}, _attrs, _facts), do: true

  defp same_recording_length?(%{duration_ms: known}, attrs, facts) do
    SameTake.same_length?(known, facts.duration_ms) or
      SameTake.same_length?(known, attrs[:duration_ms])
  end

  @doc "Enqueues an integrity check for every present track; `{:ok, count}`."
  @spec enqueue_check_all() :: {:ok, non_neg_integer()}
  def enqueue_check_all do
    [status: :present] |> Tracks.list_by() |> Enum.map(& &1.id) |> enqueue_checks()
  end

  @doc "Enqueues an integrity check for the given tracks; `{:ok, count}`."
  @spec enqueue_checks([Ecto.UUID.t()]) :: {:ok, non_neg_integer()}
  def enqueue_checks(ids) when is_list(ids) do
    count =
      Enum.reduce(ids, 0, fn id, acc ->
        case IntegrityCheckWorker.enqueue(id) do
          {:ok, %Oban.Job{conflict?: false}} -> acc + 1
          _conflict_or_error -> acc
        end
      end)

    {:ok, count}
  end

  @doc "Present-track census by integrity status."
  @spec progress() :: %{atom() => non_neg_integer()}
  defdelegate progress, to: RescueQuery, as: :integrity_counts

  @typedoc "A copy on disk. Present copies carry a timing verdict and any reason to refuse."
  @type candidate :: %{
          optional(:take) => SameTake.verdict(),
          optional(:blocked) =>
            :in_set | :different_take | :format_mismatch | :unverified_copy | :late_mark | nil,
          source: :quarantine | :folder | :library,
          rel: String.t(),
          track: Track.t() | nil,
          size: non_neg_integer()
        }

  @typedoc "Whether a quarantined copy should come back, most urgent first."
  @type verdict :: :fixes | :only | :unknown | :duplicate

  @doc """
  Damaged present tracks with their restorable backup (nil = none on disk) and
  the other copies found on disk that could take a missing file's place.
  """
  @spec damaged() :: [
          %{track: Track.t(), backup_rel: String.t() | nil, candidates: [candidate()]}
        ]
  def damaged do
    tracks = RescueQuery.damaged()
    gains = Operations.current_gains(Enum.map(tracks, & &1.id))
    copies = find_copies(tracks)

    for track <- tracks do
      %{
        track: track,
        backup_rel: Operations.gain_backup_on_disk(gains[track.id]),
        candidates: candidates(track, copies)
      }
    end
  end

  @doc "Present-library census facts for the page header."
  defdelegate seats(id), to: RescueQuery
  defdelegate last_checked_at, to: RescueQuery
  defdelegate checked_since(started_at), to: RescueQuery

  @doc """
  The copies that could take a ghost's place: quarantined rows of the same
  recording (same artist and title, or quarantined from the ghost's own path),
  present copies with the same credits and a timing verdict, and loose files
  beside it whose name is the ghost's plus a suffix, such as
  a Syncthing `.sync-conflict-*` or a ` (2)`. A track whose file is on disk has none.
  """
  @spec candidates(Track.t()) :: [candidate()]
  def candidates(%Track{} = track), do: candidates(track, find_copies([track]))

  defp find_copies(tracks) do
    present = tracks |> RescueQuery.twins() |> Enum.reject(&Health.blocking_problem/1)

    %{
      quarantine: quarantined_copies(),
      library: Enum.group_by(present, & &1.norm_title),
      assigned: RescueQuery.assigned_ids(Enum.map(present, & &1.id))
    }
  end

  defp candidates(%Track{status: :present} = track, copies) do
    if vacant(abs_path(track.rel_path)) == :ok do
      rows =
        for %{track: copy, restore_rel: origin, file?: true} <- copies.quarantine,
            origin == track.rel_path or same_recording?(copy, track) do
          %{source: :quarantine, rel: copy.rel_path, track: copy, size: file_size(copy.rel_path)}
        end

      present =
        for copy <- Map.get(copies.library, track.norm_title, []),
            copy.id != track.id and same_recording?(copy, track),
            {:ok, %{type: :regular, size: size}} <- [File.lstat(abs_path(copy.rel_path))] do
          take = SameTake.compare(track, copy)

          %{
            source: :library,
            rel: copy.rel_path,
            track: copy,
            size: size,
            take: take,
            blocked: blocked(track, copy, take, copies.assigned)
          }
        end

      rows ++ present ++ loose_files(track, Enum.map(rows, & &1.rel))
    else
      []
    end
  end

  defp candidates(_track, _copies), do: []

  defp blocked(ghost, copy, take, assigned) do
    cond do
      not same_format?(ghost, copy) -> :format_mismatch
      not match?({:same, _}, take) -> :different_take
      late_mark?(ghost, copy.duration_ms) -> :late_mark
      copy.id in assigned -> :in_set
      copy.content_sha256 in [nil, ""] -> :unverified_copy
      true -> nil
    end
  end

  defp late_mark?(ghost, duration) do
    Enum.any?(ghost.cue_points || [], fn cue ->
      is_integer(cue["ms"]) and cue["ms"] >= duration and
        (not Marker.auto?(cue) or not is_nil(Marker.vocal_label(cue)))
    end)
  end

  defp same_format?(ghost, copy) do
    ghost.format == copy.format and ghost.format != :other and
      String.downcase(Path.extname(ghost.rel_path)) ==
        String.downcase(Path.extname(copy.rel_path))
  end

  defp same_recording?(%Track{norm_title: title, norm_artist: artist}, other),
    do: title not in [nil, ""] and title == other.norm_title and artist == other.norm_artist

  # `File.ls` and a prefix test, not a wildcard: track names carry brackets and braces.
  defp loose_files(track, taken) do
    ext = Path.extname(track.rel_path)
    base = Path.basename(track.rel_path, ext)

    for dir <- Enum.uniq([Path.dirname(track.rel_path), "_Quarantine"]),
        {:ok, names} <- [File.ls(abs_path(dir))],
        name <- Enum.sort(names),
        String.starts_with?(name, base) and Path.extname(name) == ext,
        String.starts_with?(String.replace_prefix(name, base, ""), [".", " ("]),
        rel = Path.join(dir, name),
        rel != track.rel_path and rel not in taken,
        File.regular?(abs_path(rel)),
        is_nil(Tracks.get_by_path(rel)) do
      %{source: :folder, rel: rel, track: nil, size: file_size(rel)}
    end
  end

  @doc """
  Puts a candidate copy in a ghost's place: the file moves to the ghost's path
  and the ghost's row (notes, manual markers and tempo, set seats) stays, without
  what was measured on the lost file. A quarantined twin's set seats move to the
  ghost and its row waits as `:missing`, holding its path. Nothing is deleted from
  disk, and the recorded `:adopt` operation moves the file back to its row.
  """
  @spec adopt(Track.t(), :quarantine | :folder | :library, String.t()) ::
          {:ok, Track.t()} | {:error, term()}
  def adopt(%Track{} = ghost, source, ref) do
    chosen = fn
      %{source: :library, track: copy} -> source == :library and copy.id == ref
      c -> c.source == source and ref in [c.rel, c.track && c.track.id]
    end

    with :ok <- quiet_for_swap(),
         %{} = candidate <- Enum.find(candidates(ghost), chosen) || {:error, :no_candidate},
         do: ghost |> adopt_copy(candidate) |> read_changed(candidate.track)
  end

  # The DJ chose the copy as it was listed, so this swap is refused. The copy is read as it is
  # now, and choosing it again is for these bytes.
  defp read_changed({:error, :copy_changed}, %Track{id: id}) do
    with %Track{} = copy <- Tracks.get(id) || {:error, :source_missing},
         {:ok, _read} <- reread(copy),
         do: {:error, :copy_changed}
  end

  defp read_changed(result, _copy), do: result

  @doc "Binds the locked copy to the row, path and bytes the DJ compared."
  @spec adopt_compared(Track.t(), Track.t()) :: {:ok, Track.t()} | {:error, term()}
  def adopt_compared(%Track{} = ghost, %Track{} = compared) do
    %{id: id, rel_path: rel, content_sha256: content, written_sha256: written} = compared

    # Never resolve this ID again into a new candidate after the preview.
    # retire_copy rechecks this exact snapshot and the measured bytes under lock.
    with :ok <- quiet_for_swap(),
         %Track{
           status: :present,
           rel_path: ^rel,
           content_sha256: ^content,
           written_sha256: ^written
         } = copy <- Tracks.get(id) do
      ghost |> adopt_copy(%{source: :library, rel: rel, track: copy}) |> read_changed(copy)
    else
      {:error, _} = error -> error
      _ -> {:error, :copy_changed}
    end
  end

  defp adopt_copy(_ghost, %{blocked: reason}) when not is_nil(reason), do: {:error, reason}

  defp adopt_copy(ghost, %{source: :library} = candidate) do
    path = abs_path(candidate.rel)

    with :ok <- Transfer.check_parents(candidate.rel),
         :ok <- Transfer.check_parents(ghost.rel_path),
         {:ok, %{type: :regular}} <- File.lstat(path),
         {:ok, %Track{} = adopted} <- scan_and_publish(ghost, candidate, path) do
      broadcast({:integrity_checked, adopted.id})
      {:ok, adopted}
    else
      {:ok, :gone} -> {:error, :source_missing}
      {:ok, _} -> {:error, :copy_changed}
      {:error, _reason} = error -> error
    end
  end

  defp adopt_copy(ghost, candidate) do
    with :ok <- Transfer.check_parents(candidate.rel),
         {:ok, %{type: :regular} = version} <- File.lstat(abs_path(candidate.rel), time: :posix),
         %{content_sha256: sha} = facts when is_binary(sha) <-
           FileInfo.audio_facts(abs_path(candidate.rel)),
         {:ok, adopted} <- publish_adoption(ghost, Map.put(candidate, :version, version), facts) do
      recheck(adopted)
    else
      {:error, _reason} = error -> error
      _ -> {:error, :copy_changed}
    end
  end

  # Hold the scanned descriptor through decoding and publication.
  defp scan_and_publish(ghost, candidate, path) do
    FileInfo.with_scan_file(path, fn attrs, version ->
      with true <-
             Library.known_bytes?(candidate.track, attrs.content_sha256) ||
               {:error, :copy_changed},
           {:ok, %{} = facts} <- decode_unchanged(path, attrs, version),
           do: publish_adoption(ghost, Map.put(candidate, :version, version), facts)
    end)
  end

  # Check the name on both sides of the slow decoder, then verify bytes too: an
  # in-place edit can keep the inode, size and second-precision timestamps.
  defp decode_unchanged(path, attrs, version) do
    with {:ok, :current} <- FileInfo.scan_version(path, version),
         {:ok, verdict} <- decoded_facts(path, Map.get(attrs, :duration_ms)),
         {:ok, :current} <- FileInfo.scan_version(path, version),
         true <- attrs.content_sha256 == FileInfo.sha256(path) || {:error, :copy_changed} do
      {:ok,
       attrs
       |> Map.take(~w(content_sha256 file_size_bytes format bitrate_kbps sample_rate_hz
                     channels duration_ms quality_issues)a)
       |> Map.merge(verdict)}
    end
  end

  defp decoded_facts(path, header) do
    case @adapter.check(path) do
      {:error, :enoent} ->
        {:error, :source_missing}

      {:error, {:corrupt, _}} ->
        {:error, :copy_corrupt}

      {:error, {:unchecked, _}} ->
        {:error, :unverified_copy}

      verdict ->
        duration = SameTake.duration_ms(header, verdict)
        {:ok, Map.put(integrity_attrs(:ok), :duration_ms, duration)}
    end
  end

  # The transfer comes last: every catalogue failure rolls back before a file moves.
  defp publish_adoption(ghost, candidate, facts) do
    Library.transact_publication(fn ->
      with %Track{status: :present} = current <- Tracks.lock_at_path(ghost.id, ghost.rel_path),
           :ok <- vacant(abs_path(current.rel_path)),
           {:ok, _} <- retire_copy(candidate, current, facts),
           {:ok, adopted} <- Tracks.replace_recording(current, facts),
           {:ok, _job} <- LoudnessWorker.enqueue(current.id),
           {:ok, _job} <- AnalyzeWorker.enqueue(current.id, prepare: true),
           {:ok, receipt} <-
             Operations.record(%{
               track_id: current.id,
               kind: :adopt,
               recording_sha256: facts.content_sha256,
               replaced: Map.take(current, @readings),
               from: candidate.rel,
               to: current.rel_path,
               batch_id: Uniq.UUID.uuid7()
             }),
           :ok <- transfer(candidate.rel, current.rel_path, Map.get(candidate, :version)) do
        {:ok, %{adopted | adoption_id: receipt.id}}
      else
        {:error, _reason} = error -> error
        _gone -> {:error, :source_missing}
      end
    end)
  end

  # Unlike a quarantined twin, a playable library copy may have its own seats.
  # We cannot restore them without a snapshot, so never move or merge them here.
  defp retire_copy(%{source: :library, track: twin}, ghost, facts) do
    with %Track{status: :present} = copy <- Tracks.lock_at_path(twin.id, twin.rel_path),
         true <- same_recording?(ghost, copy) and is_nil(Health.blocking_problem(copy)),
         true <- copy.content_sha256 == twin.content_sha256 and verified_copy?(copy, facts),
         heard = %{copy | duration_ms: Map.get(facts, :duration_ms)},
         take = SameTake.compare(ghost, heard),
         nil <- blocked(ghost, heard, take, RescueQuery.assigned_ids([copy.id])) do
      Tracks.update(copy, %{status: :missing})
    else
      reason
      when reason in [:different_take, :format_mismatch, :in_set, :unverified_copy, :late_mark] ->
        {:error, reason}

      _ ->
        {:error, :copy_changed}
    end
  end

  defp retire_copy(%{track: nil}, _ghost, _facts), do: {:ok, 0}

  defp retire_copy(%{track: twin}, ghost, facts) do
    with %Track{status: :quarantined} = locked <- Tracks.lock_at_path(twin.id, twin.rel_path),
         true <- locked.content_sha256 == twin.content_sha256,
         true <-
           is_nil(locked.content_sha256) or Library.known_bytes?(locked, facts.content_sha256),
         {:ok, seats} <- Sets.adopt_memberships(locked.id, ghost.id),
         {:ok, _row} <-
           Tracks.update(locked, %{status: :missing, content_sha256: facts.content_sha256}) do
      {:ok, seats}
    else
      {:error, _reason} = error -> error
      _ -> {:error, :copy_changed}
    end
  end

  # Until the copy is decoded once, its length here is what the header declares, and writing
  # gain or genre into it may shift that. A larger difference voids the timing compared.
  defp verified_copy?(copy, facts) do
    copy.format == facts.format and Library.known_bytes?(copy, facts.content_sha256) and
      SameTake.same_length?(copy.duration_ms, Map.get(facts, :duration_ms))
  end

  defp quiet_for_swap, do: if(QuietMode.sounding?(), do: {:error, :sounding}, else: :ok)

  defp vacant(path) do
    case File.lstat(path) do
      {:error, :enoent} -> :ok
      _ -> {:error, :path_occupied}
    end
  end

  defp transfer(from, to, version) do
    with :ok <- quiet_for_swap(), do: Transfer.move(from, to, version)
  end

  defp return_twin(rel, current) do
    case Tracks.get_by_path(rel) do
      %Track{status: :missing} = twin -> restore_twin(twin, current)
      nil -> {:ok, nil}
      _ -> {:error, :path_changed}
    end
  end

  defp restore_twin(twin, current) do
    sha = current.content_sha256

    case Tracks.lock_at_path(twin.id, twin.rel_path) do
      %Track{status: :missing} = locked ->
        status =
          if String.starts_with?(locked.rel_path, "_Quarantine/"),
            do: :quarantined,
            else: :present

        if Library.known_bytes?(locked, sha),
          do: Tracks.update(locked, %{status: status}),
          else: {:error, :copy_changed}

      _ ->
        {:error, :copy_changed}
    end
  end

  # The last scan may predate a replacement made outside the app.
  defp check_adopted_file(%Track{content_sha256: sha, rel_path: rel}, original) do
    if is_binary(original) and original == sha and original == FileInfo.sha256(abs_path(rel)),
      do: :ok,
      else: {:error, :copy_changed}
  end

  @doc "Undoes an adoption. A receipt can only undo the exact operation that issued it."
  @spec undo_adoption(Track.t()) :: {:ok, Track.t()} | {:error, :no_adoption | :undo_failed}
  def undo_adoption(%Track{id: id, adoption_id: receipt}) do
    case Operations.latest_adoption(id) do
      %Operation{id: other} when is_binary(receipt) and receipt != other ->
        {:error, :undo_failed}

      %Operation{status: :applied} = operation ->
        if Operations.undo_operation(operation) == :undone,
          do: {:ok, Tracks.get(id)},
          else: {:error, :undo_failed}

      %Operation{status: :failed} ->
        {:error, :undo_failed}

      _ ->
        {:error, :no_adoption}
    end
  end

  @doc """
  Undoes an adoption: the file goes back to where it was found (`dest_rel`), to its
  own library or quarantine row if it had one, and the track is a ghost again. Refuses to
  overwrite anything at `dest_rel`.
  """
  @spec release_adopted(Track.t(), Operation.t()) :: {:ok, Track.t()} | {:error, term()}
  def release_adopted(%Track{} = track, %Operation{from: dest_rel, id: id}) do
    missing = integrity_attrs({:error, :enoent})

    Library.transact_publication(fn ->
      with %Track{status: :present} = current <- Tracks.lock_at_path(track.id, track.rel_path),
           %Operation{
             id: ^id,
             from: ^dest_rel,
             to: target,
             status: :applied,
             recording_sha256: original
           } = receipt
           when target == current.rel_path <- Operations.latest_adoption(current.id),
           :ok <- quiet_for_swap(),
           :ok <- Transfer.check_parents(track.rel_path),
           :ok <- Transfer.check_parents(dest_rel),
           :ok <- vacant(abs_path(dest_rel)),
           {:ok, %{type: :regular} = version} <-
             File.lstat(abs_path(track.rel_path), time: :posix),
           :ok <- check_adopted_file(current, original),
           {:ok, _copy} <- return_twin(dest_rel, current),
           {:ok, ghost} <-
             Tracks.replace_recording(current, Map.merge(missing, readings(receipt))),
           :ok <- transfer(track.rel_path, dest_rel, version) do
        broadcast({:integrity_checked, ghost.id})
        {:ok, ghost}
      else
        {:error, _reason} = error -> error
        _missing_or_occupied -> {:error, :path_changed}
      end
    end)
  end

  # The file these came from is gone, so nothing can measure them again.
  defp readings(%Operation{replaced: %{} = saved}),
    do: Map.new(@readings, &{&1, saved[Atom.to_string(&1)]})

  defp readings(_recorded_before), do: %{}

  @doc """
  Quarantined tracks with the original path a restore would return them to, the
  playing library track of the same recording (`twin`), the ghost this copy
  would repair (`fixes`) and the resulting `verdict`, most urgent first.
  """
  @spec quarantined() :: [
          %{
            track: Track.t(),
            restore_rel: String.t() | nil,
            file?: boolean(),
            twin: Track.t() | nil,
            fixes: Track.t() | nil,
            verdict: verdict()
          }
        ]
  def quarantined do
    copies = quarantined_copies()
    twins = RescueQuery.twins(Enum.map(copies, & &1.track))

    copies
    |> Enum.map(&triage(&1, twins))
    |> Enum.sort_by(
      &Enum.find_index([:fixes, :only, :unknown, :duplicate], fn v -> v == &1.verdict end)
    )
  end

  defp triage(%{track: track, restore_rel: origin} = copy, twins) do
    {ghosts, playing} =
      twins |> Enum.filter(&same_recording?(track, &1)) |> Enum.split_with(&ghost?/1)

    fixes = ghost_at(origin) || List.first(ghosts)
    twin = List.first(playing)

    verdict =
      cond do
        fixes -> :fixes
        twin -> :duplicate
        is_nil(origin) -> :unknown
        true -> :only
      end

    Map.merge(copy, %{twin: twin, fixes: fixes, verdict: verdict})
  end

  defp quarantined_copies do
    tracks = Tracks.list_by(status: :quarantined)
    origins = Operations.current_quarantines(Enum.map(tracks, & &1.id))

    for track <- tracks do
      %{
        track: track,
        restore_rel: with(%Operation{from: from} <- origins[track.id], do: from),
        # A ghost: the DB row survived but the file left _Quarantine (deleted
        # by hand or by dump retention) — restoring is impossible; the screen
        # must say so instead of offering a button that fails.
        file?: File.exists?(abs_path(track.rel_path))
      }
    end
  end

  # The present row at `rel` whose file is gone: restoring a copy there must
  # repair that row, not land beside it as "(2)".
  defp ghost_at(nil), do: nil

  defp ghost_at(rel) do
    case Tracks.get_by_path(rel) do
      %Track{status: :present} = track -> if ghost?(track), do: track
      _none_or_not_present -> nil
    end
  end

  defp ghost?(%Track{rel_path: rel}), do: not File.exists?(abs_path(rel))

  defp abs_path(rel), do: Path.join(Library.library_root(), rel)

  defp file_size(rel) do
    case File.stat(abs_path(rel)) do
      {:ok, %File.Stat{size: size}} -> size
      {:error, _reason} -> 0
    end
  end

  @doc """
  Restores a damaged track's audio from its latest gain backup, then re-checks
  integrity so the census reflects the rescue immediately.

  The stored verdict can be old, so the file on disk is checked first: a healthy
  one stays (`:file_healthy`), and a damaged one is not traded for a backup that is
  damaged too (`:backup_corrupt`). With no file at all, a damaged backup still
  comes back, marked corrupt. What the checker cannot judge does not block the
  DJ's request: the replaced file waits in `_Quarantine`.
  """
  @spec restore_from_backup(Track.t()) ::
          {:ok, Track.t()}
          | {:error, :no_backup | :file_healthy | :backup_corrupt | term()}
  def restore_from_backup(%Track{} = track) do
    with rel when is_binary(rel) <- Operations.latest_gain_backup(track.id),
         :ok <- still_damaged(track),
         :ok <- improves(rel, track),
         {:ok, restored} <- Loudness.restore_gain_backup(track, rel) do
      recheck(restored)
    else
      nil -> {:error, :no_backup}
      {:error, _reason} = error -> error
    end
  end

  defp still_damaged(track) do
    case check(track) do
      {:ok, %Track{integrity_status: :ok}} -> {:error, :file_healthy}
      {:error, :recording_changed} = changed -> changed
      _damaged_or_unjudged -> :ok
    end
  end

  defp improves(backup_rel, track) do
    with {:error, {:corrupt, _message}} <- @adapter.check(abs_path(backup_rel)),
         true <- File.exists?(abs_path(track.rel_path)) do
      {:error, :backup_corrupt}
    else
      _playable_unjudged_or_no_file -> :ok
    end
  end

  @doc """
  Queues the restore of every damaged track that has a backup. `{:ok, count}`
  is how many tracks the job will restore (0 = nothing queued);
  `{:error, :already_running}` when a restore is still in flight.
  """
  @spec enqueue_restore_all() ::
          {:ok, non_neg_integer()} | {:error, :already_running | term()}
  def enqueue_restore_all do
    case for(%{track: track, backup_rel: rel} <- damaged(), is_binary(rel), do: track.id) do
      [] ->
        {:ok, 0}

      ids ->
        case RestoreBackupsWorker.enqueue(ids) do
          {:ok, %Oban.Job{conflict?: true}} -> {:error, :already_running}
          {:ok, _job} -> {:ok, length(ids)}
          {:error, _reason} = error -> error
        end
    end
  end

  @doc """
  Restores the given tracks from their backups and counts what happened. A
  track is restored only while it is still present in the library and its
  integrity check still reports a missing or corrupt file. One that healed in the
  meantime counts as neither, and one whose backup is damaged counts as failed.
  """
  @spec restore_from_backups([Ecto.UUID.t()]) :: Beatgrid.Events.restore_result()
  def restore_from_backups(track_ids) do
    results =
      for id <- track_ids,
          %Track{status: :present, integrity_status: status} = track <- [Tracks.get(id)],
          status in [:missing_file, :corrupt],
          result = restore_from_backup(track),
          result != {:error, :file_healthy},
          do: result

    playable = Enum.count(results, &match?({:ok, %{integrity_status: s}} when s != :corrupt, &1))
    %{restored: playable, failed: length(results) - playable}
  end

  @doc "Broadcast a restore-all result from the background worker (contract: `Beatgrid.Events`)."
  @spec broadcast_restored(Beatgrid.Events.restore_result()) :: :ok
  def broadcast_restored(result), do: broadcast({:backups_restored, result})

  @doc """
  Brings a quarantined copy back to its original path and `:present`. When that
  path belongs to a ghost (a present row whose file is gone) the copy repairs
  the ghost instead of landing beside it under another name.
  """
  @spec restore_from_quarantine(Track.t()) :: {:ok, Track.t()} | {:error, term()}
  def restore_from_quarantine(%Track{} = track) do
    case Operations.current_quarantines([track.id])[track.id] do
      nil ->
        {:error, :no_quarantine_origin}

      operation ->
        case ghost_at(operation.from) do
          %Track{} = ghost -> adopt(ghost, :quarantine, track.id)
          nil -> undo_quarantine(operation, track)
        end
    end
  end

  defp undo_quarantine(operation, track) do
    case Operations.undo_operation(operation) do
      :undone -> {:ok, Tracks.get(track.id)}
      :failed -> {:error, :restore_failed}
    end
  end

  @doc "The library folders a copy without a recorded origin can be restored to."
  @spec destinations() :: [String.t()]
  def destinations,
    do: Enum.uniq(Enum.map(GenreFolders.list_destinations(), & &1.dir_name) ++ ["_Inbox"])

  @doc "Brings a quarantined copy back into `folder`, one of `destinations/0`."
  @spec restore_from_quarantine(Track.t(), String.t()) :: {:ok, Track.t()} | {:error, term()}
  def restore_from_quarantine(%Track{status: :quarantined} = track, folder) do
    if folder in destinations(),
      do:
        Library.restore_from_quarantine(track, Path.join(folder, Path.basename(track.rel_path))),
      else: {:error, :unknown_folder}
  end

  @doc """
  What a restore would do, before anything moves: where the copy goes (`to`),
  the name it really gets (`final`), the track holding the path when they differ
  (`occupied_by`) and the ghost it would repair (`fixes`).
  """
  @spec preview_restore(Track.t(), String.t() | nil) ::
          {:ok,
           %{
             from: String.t(),
             to: String.t(),
             final: String.t(),
             occupied_by: Track.t() | nil,
             fixes: Track.t() | nil
           }}
          | {:error, :no_quarantine_origin | :unknown_folder}
  def preview_restore(%Track{} = track, folder \\ nil) do
    origin =
      with %Operation{from: from} <- Operations.current_quarantines([track.id])[track.id],
           do: from

    cond do
      is_binary(folder) and folder not in destinations() ->
        {:error, :unknown_folder}

      is_binary(folder) ->
        {:ok, preview(track, Path.join(folder, Path.basename(track.rel_path)), nil)}

      is_nil(origin) ->
        {:error, :no_quarantine_origin}

      true ->
        {:ok, preview(track, origin, ghost_at(origin))}
    end
  end

  defp preview(track, to, %Track{} = ghost),
    do: %{from: track.rel_path, to: to, final: to, occupied_by: nil, fixes: ghost}

  defp preview(track, to, nil) do
    final = Library.unique_rel_path(to)
    occupant = if final != to, do: Tracks.get_by_path(to)
    %{from: track.rel_path, to: to, final: final, occupied_by: occupant, fixes: nil}
  end

  @doc """
  Restores each quarantined copy to its origin, or to `folder` when it has
  none. One failure does not stop the rest; every failure keeps its reason.
  """
  @spec restore_many([Ecto.UUID.t()], String.t() | nil) :: %{
          restored: [Track.t()],
          failed: [{Ecto.UUID.t(), term()}]
        }
  def restore_many(track_ids, folder \\ nil) do
    results =
      for id <- track_ids do
        with %Track{} = track <- Tracks.get(id) || {:error, :track_not_found},
             {:error, :no_quarantine_origin} when is_binary(folder) <-
               restore_from_quarantine(track) do
          restore_from_quarantine(track, folder)
        end
        |> case do
          {:ok, track} -> {:ok, track}
          {:error, reason} -> {:error, {id, reason}}
        end
      end

    %{
      restored: for({:ok, track} <- results, do: track),
      failed: for({:error, failure} <- results, do: failure)
    }
  end

  @doc "Sends a restored track back to quarantine, remembering where it was."
  @spec requarantine(Track.t()) :: {:ok, Track.t()} | {:error, term()}
  def requarantine(%Track{} = track) do
    with {:ok, moved} <- Library.quarantine(track),
         {:ok, _op} <-
           Operations.record(%{
             track_id: track.id,
             kind: :quarantine,
             from: track.rel_path,
             to: moved.rel_path,
             batch_id: Uniq.UUID.uuid7()
           }),
         do: {:ok, moved}
  end

  # The audio is back either way: an unjudged re-check must not read as a
  # failed restore, so the census catches up through the worker instead.
  # Not judged, or swapped again while it was: the file is in place either way.
  defp recheck(restored) do
    case check(restored) do
      {:error, reason} when not is_struct(reason) ->
        IntegrityCheckWorker.enqueue(restored.id)
        {:ok, restored}

      result ->
        result
    end
  end

  defp integrity_attrs(verdict) do
    now = DateTime.truncate(DateTime.utc_now(), :second)
    base = %{integrity_checked_at: now, integrity_error: nil}

    case verdict do
      :ok ->
        Map.put(base, :integrity_status, :ok)

      {:ok, duration_ms} ->
        Map.merge(base, %{integrity_status: :ok, duration_ms: duration_ms})

      {:error, :enoent} ->
        Map.put(base, :integrity_status, :missing_file)

      {:error, {:corrupt, message}} ->
        %{base | integrity_error: message}
        |> Map.put(:integrity_status, :corrupt)
    end
  end

  defp broadcast(message),
    do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @topic, message)
end
