defmodule Beatgrid.Loudness do
  @moduledoc """
  Loudness analysis — measures a track's integrated loudness (LUFS) + true peak via
  the `Audio.Loudness` port and stores them, plus the domain helpers around them: the
  configurable normalization target and the headroom-safe suggested gain. Offline and
  quota-free (`mix`/the Painel button backfill the library). Mirrors `Beatgrid.Analysis`.
  """
  alias Beatgrid.Audio.GainApplierCli
  alias Beatgrid.Library
  alias Beatgrid.Library.{FileCopy, FileInfo, Track, Tracks}
  alias Beatgrid.Loudness.Backups
  alias Beatgrid.Operations
  alias Beatgrid.Operations.Operation
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Repo
  alias Beatgrid.Settings
  alias Beatgrid.Tagging
  alias Beatgrid.Workers.{AnalyzeWorker, GainApplyWorker, LoudnessWorker}

  @adapter Application.compile_env(
             :beatgrid,
             [Beatgrid.Audio.Loudness, :adapter],
             Beatgrid.Audio.FfmpegLoudness
           )

  @gain_adapter Application.compile_env(
                  :beatgrid,
                  [Beatgrid.Audio.GainApplier, :adapter],
                  Beatgrid.Audio.GainApplierCli
                )

  # Normalization reference (LUFS) and the true-peak ceiling (dBTP) a suggested boost
  # must not exceed, so applying the gain can't clip. Backend-driven (config), shown
  # in the UI — never hardcoded in the front.
  @target_lufs Application.compile_env(:beatgrid, [__MODULE__, :target_lufs], -14.0)
  @gain_tolerance_db Application.compile_env(:beatgrid, [__MODULE__, :gain_tolerance_db], 1.0)
  @ceiling_dbtp -1.0

  @topic "loudness"

  @doc "The normalization target in LUFS (Settings at runtime; config default -14)."
  @spec target_lufs() :: float()
  def target_lufs, do: Settings.get(:target_lufs, @target_lufs)

  @doc "The smallest gain adjustment, in dB, at the precision used by gain_db/2."
  @spec minimum_gain_tolerance_db() :: float()
  def minimum_gain_tolerance_db, do: 0.1

  @doc "The minimum absolute gain worth applying, including for legacy zero-tolerance settings."
  @spec gain_tolerance_db() :: float()
  def gain_tolerance_db do
    max(Settings.get(:gain_tolerance_db, @gain_tolerance_db), minimum_gain_tolerance_db())
  end

  # Cap on the per-track history under `_Backups/Gain` (read at runtime so tests
  # and future Settings overrides apply without a recompile).
  @default_backup_keep_batches 2

  @doc "Recent gain backups per recording. The first original is always kept."
  @spec backup_keep_batches() :: pos_integer()
  def backup_keep_batches do
    Application.get_env(:beatgrid, __MODULE__, [])[:backup_keep_batches] ||
      @default_backup_keep_batches
  end

  @doc """
  Headroom-safe suggested gain (dB) to reach the target. A cut (negative) is always
  safe; a boost is capped so the resulting true peak stays under the ceiling. `nil`
  when unmeasured; if true peak is unknown, the boost is uncapped.
  """
  @spec gain_db(float() | nil, float() | nil) :: float() | nil
  def gain_db(lufs, true_peak), do: gain_db(lufs, true_peak, target_lufs())

  defp gain_db(nil, _true_peak, _target), do: nil
  defp gain_db(lufs, nil, target), do: Float.round(target - lufs, 1)

  defp gain_db(lufs, true_peak, target),
    do: Float.round(min(target - lufs, @ceiling_dbtp - true_peak), 1)

  @doc "The true-peak ceiling (dBTP) a boost may not cross."
  @spec ceiling_dbtp() :: float()
  def ceiling_dbtp, do: @ceiling_dbtp

  @type reach :: %{
          on_target: non_neg_integer(),
          above: non_neg_integer(),
          below_with_headroom: non_neg_integer(),
          below_unapplied: non_neg_integer(),
          at_ceiling: non_neg_integer(),
          queued: non_neg_integer()
        }

  @doc """
  Where the measured library sits against a target, for the Ajustes screen: a
  read-only census that never changes which tracks receive gain.

  Each measured present track lands in one of `on_target` (within the
  tolerance), `above` (louder), `below_with_headroom` (quieter, and a boost of
  at least the tolerance fits under the peak ceiling) or `at_ceiling` (quieter,
  but the peak leaves no such room). `below_unapplied` is the part of
  `below_with_headroom` whose file never received gain. `queued` is what
  `gain_pending_count/0` would be at this target and tolerance.
  """
  @spec target_reach(float(), float()) :: reach()
  def target_reach(target \\ target_lufs(), tolerance \\ gain_tolerance_db()),
    do: reach(Tracks.loudness_readings(), target, tolerance)

  defp reach(readings, target, tolerance) do
    empty = %{
      on_target: 0,
      above: 0,
      below_with_headroom: 0,
      below_unapplied: 0,
      at_ceiling: 0,
      queued: 0
    }

    Enum.reduce(readings, empty, fn reading, acc ->
      %{loudness_lufs: lufs, true_peak_dbtp: peak, gain_applied_at: applied_at} = reading
      applied? = applied_at != nil
      band = reach_band(target - lufs, peak, tolerance)
      queued? = not applied? and abs(gain_db(lufs, peak, target)) >= tolerance

      acc
      |> Map.update!(band, &(&1 + 1))
      |> bump(:below_unapplied, band == :below_with_headroom and not applied?)
      |> bump(:queued, queued?)
    end)
  end

  defp reach_band(diff, _peak, tolerance) when abs(diff) < tolerance, do: :on_target
  defp reach_band(diff, _peak, _tolerance) when diff < 0, do: :above
  defp reach_band(_diff, nil, _tolerance), do: :below_with_headroom

  defp reach_band(_diff, peak, tolerance) when @ceiling_dbtp - peak >= tolerance,
    do: :below_with_headroom

  defp reach_band(_diff, _peak, _tolerance), do: :at_ceiling

  defp bump(acc, key, true), do: Map.update!(acc, key, &(&1 + 1))
  defp bump(acc, _key, false), do: acc

  @doc "Returns true when a measured track is outside the gain tolerance band."
  @spec needs_gain?(%{
          :loudness_lufs => float() | nil,
          :true_peak_dbtp => float() | nil,
          optional(atom()) => term()
        }) :: boolean()
  def needs_gain?(%{loudness_lufs: lufs, true_peak_dbtp: peak}) do
    case gain_db(lufs, peak) do
      nil -> false
      gain -> abs(gain) >= gain_tolerance_db()
    end
  end

  @doc "Measured present tracks that have not yet had gain applied and are outside tolerance."
  @spec gain_pending() :: [Track.t()]
  def gain_pending do
    Enum.filter(Tracks.gain_candidates(:tracks), &needs_gain?/1)
  end

  @doc "Count of measured present tracks still eligible for gain application."
  @spec gain_pending_count() :: non_neg_integer()
  def gain_pending_count do
    Enum.count(Tracks.gain_candidates(:readings), &needs_gain?/1)
  end

  @type situation :: :at_limit | :stale | :no_useful_gain | :eligible

  @doc """
  Where a measured track stands against today's target. `:stale` was levelled for
  another target and would move again; `:at_limit` was levelled and sits at the
  target or at the peak ceiling; `:no_useful_gain` was never levelled and has less
  than the tolerance to gain; `:eligible` is what "Aplicar ganho" takes.
  """
  @spec gain_situation(map()) :: situation()
  def gain_situation(%{gain_applied_at: applied} = reading) do
    case {applied, needs_gain?(reading)} do
      {nil, true} -> :eligible
      {nil, false} -> :no_useful_gain
      {_applied, true} -> :stale
      {_applied, false} -> :at_limit
    end
  end

  @doc "Measured present tracks in one gain situation, in library path order."
  @spec tracks_in_situation(situation()) :: [map()]
  def tracks_in_situation(situation),
    do: Enum.filter(Tracks.loudness_readings(), &(gain_situation(&1) == situation))

  @histogram_bars 12

  @doc """
  How far the measured library sits from the target: one bar per dB of integrated
  loudness (the outer bars also hold what lies beyond them), the counts on, below
  and above the tolerance band, and how many tracks are in each gain situation.
  """
  @spec overview() :: map()
  def overview do
    target = target_lufs()
    tolerance = gain_tolerance_db()
    readings = Tracks.loudness_readings()
    levels = Enum.map(readings, & &1.loudness_lufs)
    top = ceil(target + tolerance)
    low = top - @histogram_bars
    bars = Enum.frequencies_by(levels, &(&1 |> floor() |> max(low) |> min(top - 1)))
    reach = reach(readings, target, tolerance)
    situations = Enum.group_by(readings, &gain_situation/1)
    stale = Map.get(situations, :stale, [])

    %{
      target: target,
      tolerance: tolerance,
      measured: length(levels),
      on_target: reach.on_target,
      below: reach.below_with_headroom + reach.at_ceiling,
      above: reach.above,
      lowest: Enum.min(levels, fn -> nil end),
      highest: Enum.max(levels, fn -> nil end),
      bars: for(db <- low..(top - 1), do: {db, Map.get(bars, db, 0)}),
      at_limit: length(Map.get(situations, :at_limit, [])),
      no_useful_gain: length(Map.get(situations, :no_useful_gain, [])),
      stale: length(stale),
      stale_up: Enum.count(stale, &(gain_db(&1.loudness_lufs, &1.true_peak_dbtp) > 0))
    }
  end

  @doc "Subscribe to live loudness-analysis progress ticks."
  @spec subscribe() :: :ok
  def subscribe, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @topic)

  @doc "Broadcast a progress tick so subscribers refresh their counts."
  @spec broadcast_tick() :: :ok
  def broadcast_tick, do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @topic, {:loudness_tick})

  @doc """
  Attempted-vs-total counts over present tracks (for the progress bar). Counts
  *attempted* (not just successfully measured) so a deterministically unmeasurable
  file — silence/corrupt — doesn't keep the bar below 100% forever.
  """
  @spec progress() :: %{measured: non_neg_integer(), total: non_neg_integer()}
  def progress do
    %{
      measured: Tracks.count(status: :present, playable: true, loudness_attempted: true),
      total: Tracks.count(status: :present, playable: true)
    }
  end

  @doc "Present tracks with a readable file whose loudness was never attempted."
  @spec pending() :: [Track.t()]
  def pending, do: Tracks.list_by(status: :present, playable: true, loudness_attempted: false)

  @doc "Enqueues a background loudness job for every not-yet-attempted present track."
  @spec enqueue_pending() :: {:ok, non_neg_integer()}
  def enqueue_pending do
    count =
      pending()
      |> Enum.reduce(0, fn track, acc ->
        case LoudnessWorker.enqueue(track.id) do
          {:ok, %Oban.Job{conflict?: false}} -> acc + 1
          _conflict_or_error -> acc
        end
      end)

    {:ok, count}
  end

  @doc "Enqueues a background gain-apply job for every eligible measured track."
  @spec enqueue_apply_pending() :: {:ok, non_neg_integer(), Ecto.UUID.t()}
  def enqueue_apply_pending, do: enqueue_apply(gain_pending())

  @doc """
  The same as `enqueue_apply_pending/0` for a chosen selection: of `track_ids`, only
  the measured tracks outside tolerance without gain applied get a job.
  """
  @spec enqueue_apply_for([Ecto.UUID.t()]) :: {:ok, non_neg_integer(), Ecto.UUID.t()}
  def enqueue_apply_for(track_ids) when is_list(track_ids) do
    chosen = MapSet.new(track_ids)
    gain_pending() |> Enum.filter(&MapSet.member?(chosen, &1.id)) |> enqueue_apply()
  end

  defp enqueue_apply(tracks) do
    batch_id = Uniq.UUID.uuid7()

    count =
      tracks
      |> Enum.reduce(0, fn track, acc ->
        case GainApplyWorker.enqueue(track.id, batch_id) do
          {:ok, %Oban.Job{conflict?: false}} -> acc + 1
          _conflict_or_error -> acc
        end
      end)

    {:ok, count, batch_id}
  end

  @doc """
  What the DJ should know before gain rewrites an MP3 on a computer without mp3gain,
  or nil when nothing is lost.
  """
  @spec mp3_loss_warning() :: String.t() | nil
  def mp3_loss_warning do
    if is_nil(GainApplierCli.mp3gain()) do
      "Este computador está sem o mp3gain. Cada MP3 é gravado de novo e perde um pouco de " <>
        "qualidade. Para ajustar sem perda, instale antes: #{install_mp3gain()}. " <>
        "O original fica guardado."
    end
  end

  defp install_mp3gain do
    case :os.type() do
      {:unix, :darwin} -> "no Terminal, brew install mp3gain"
      _other -> "no terminal, sudo apt install mp3gain"
    end
  end

  @doc """
  The file a player started with. Gain, or undoing it, can replace the track's file while it
  plays, and the next byte the browser asks for would be another moment of the new one.
  `size` is the size of the file it was given. Without a match the current file answers.
  """
  @spec playing_path(Track.t(), String.t() | nil) :: Path.t()
  def playing_path(track, size) when is_binary(size) do
    [&abs_path/1, &backup_path/1, &undone_path(&1, size)]
    |> Enum.find_value(abs_path(track), fn version ->
      path = version.(track)
      if path && file_size(path) == size, do: path
    end)
  end

  def playing_path(track, _size), do: abs_path(track)

  @doc "The size of a file as the audio URL names it, or nil when it cannot be read."
  @spec file_size(Path.t()) :: String.t() | nil
  def file_size(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, size: size}} -> Integer.to_string(size)
      _missing -> nil
    end
  end

  defp backup_path(track) do
    with rel when is_binary(rel) <- Operations.latest_gain_backup(track.id), do: library_path(rel)
  end

  defp undone_path(track, size), do: Path.join(undone_dir(), "#{track.id}-#{Path.basename(size)}")
  defp undone_dir, do: library_path("_Backups/.ganho-desfeito")
  defp library_path(rel), do: Path.join(Library.library_root(), rel)

  @doc "Most recent applied gain batch, if any backup can be restored."
  @spec latest_gain_batch() :: Ecto.UUID.t() | nil
  defdelegate latest_gain_batch, to: Operations, as: :latest_gain_batch_id

  @doc """
  Measures a track and stores its LUFS + true peak. Always stamps `loudness_attempted_at`
  so the track leaves the pending set: a successful measure stores the values; a
  deterministically unmeasurable file (silence/corrupt → `:no_loudness_data`) is marked
  attempted without a value (no point retrying); a transient error (missing file / ffmpeg
  unavailable) returns the error so the worker retries.
  """
  @spec measure_track(Track.t(), keyword()) :: {:ok, Track.t()} | {:error, term()}
  def measure_track(%Track{} = track, opts \\ []) do
    now = DateTime.truncate(DateTime.utc_now(), :second)
    origin = Keyword.get(opts, :origin, :library_file)

    case @adapter.measure(abs_path(track)) do
      {:ok, %{lufs: lufs, true_peak: true_peak}} ->
        Tracks.update(track, %{
          loudness_lufs: lufs,
          true_peak_dbtp: true_peak,
          loudness_attempted_at: now,
          loudness_measurement_origin: origin
        })

      {:error, :no_loudness_data} ->
        Tracks.update(track, %{
          loudness_lufs: nil,
          true_peak_dbtp: nil,
          loudness_attempted_at: now,
          loudness_measurement_origin: origin
        })

      other ->
        other
    end
  end

  @doc """
  Measures a snapshot of the current audio and applies the headroom-safe gain to
  a working copy. Publishes the measured result with its reversible operation
  while the track still occupies the same path with the same bytes.
  """
  @spec apply_gain(Track.t(), keyword()) :: {:ok, Track.t()} | {:error, term()}
  def apply_gain(track, opts \\ [])

  def apply_gain(%Track{status: status}, _opts) when status != :present,
    do: {:error, :track_unavailable}

  def apply_gain(%Track{} = track, opts) do
    batch_id = Keyword.get_lazy(opts, :batch_id, &Uniq.UUID.uuid7/0)
    attempt = Uniq.UUID.uuid7()
    scratch = Path.join([Library.library_root(), "_Backups", ".gain-" <> attempt])
    filename = Path.basename(track.rel_path)

    # Keep each attempt private, including its backup when the batch is retried.
    paths = %{
      original: Path.join([scratch, "original", filename]),
      stage: Path.join(scratch, filename),
      ready: Path.join(Path.dirname(abs_path(track)), ".#{attempt}.part"),
      backup_rel: Path.join(["_Backups", "Gain", track.id, batch_id, attempt, track.rel_path])
    }

    try do
      with {:ok, _safe_path} <- safe_library_path(track.rel_path),
           :ok <- File.mkdir_p(Path.dirname(paths.original)),
           :ok <- FileCopy.copy(abs_path(track), paths.original),
           {:ok, lufs, peak} <- measure_now(paths.original) do
        gain = gain_db(lufs, peak)
        now = DateTime.utc_now(:second)

        if abs(gain) < gain_tolerance_db() do
          reading = %{loudness_lufs: lufs, true_peak_dbtp: peak, loudness_attempted_at: now}

          with_current_source(track, paths.original, fn current, _sha ->
            keep_level(current, reading)
          end)
        else
          snapshot = %{
            track
            | loudness_lufs: lufs,
              true_peak_dbtp: peak,
              loudness_attempted_at: now
          }

          apply_measured_gain(snapshot, gain, batch_id, paths)
        end
      end
    after
      File.rm(paths.ready)
      File.rm_rf(scratch)
    end
  end

  # A repeated request finds the file already levelled: the gain it carries stands.
  defp keep_level(%Track{gain_applied_at: nil} = track, reading) do
    unchanged = %{gain_applied_db: 0.0, gain_applied_at: reading.loudness_attempted_at}
    Tracks.update(track, Map.merge(reading, unchanged))
  end

  defp keep_level(track, reading), do: Tracks.update(track, reading)

  defp measure_now(path) do
    case @adapter.measure(path) do
      {:ok, %{lufs: lufs, true_peak: peak}} -> {:ok, lufs, peak}
      {:error, :no_loudness_data} -> {:error, :loudness_not_measured}
      {:error, _reason} = error -> error
    end
  end

  defp apply_measured_gain(track, gain, batch_id, paths) do
    with :ok <- FileCopy.copy(paths.original, paths.stage),
         :ok <- @gain_adapter.apply(paths.stage, gain),
         {:ok, lufs, peak} <- measure_now(paths.stage),
         :ok <- check_boost(gain, peak),
         :ok <- prepare_publication(paths.stage, paths.ready),
         {:ok, updated} <- publish_gain(track, paths, gain, batch_id, {lufs, peak}) do
      Backups.prune(track, backup_keep_batches())
      {:ok, updated}
    end
  end

  # Plan boosts for -1 dBTP. The encoder may use some of this margin
  # (MP3Gain uses 1.5 dB steps). Only reject an overshoot of full scale.
  defp check_boost(gain, nil) when gain > 0, do: {:error, :loudness_not_measured}

  defp check_boost(gain, peak) when gain > 0 and peak > 0.0,
    do: {:error, :peak_above_ceiling}

  defp check_boost(_gain, _peak), do: :ok

  defp publish_gain(track, paths, gain, batch_id, {lufs, peak}) do
    attrs = %{
      loudness_lufs: lufs,
      true_peak_dbtp: peak,
      loudness_attempted_at: track.loudness_attempted_at,
      loudness_measurement_origin: :post_gain,
      gain_applied_db: gain,
      gain_applied_at: track.loudness_attempted_at
    }

    recording = FileInfo.sha256(paths.ready)
    attrs = Map.put(attrs, :written_sha256, recording)

    with_current_source(track, paths.original, fn current, source ->
      changes = Map.merge(original_snapshot_attrs(current, track), attrs)

      with true <- is_binary(recording) || {:error, :source_changed},
           {:ok, backup_path} <- safe_library_path(paths.backup_rel),
           {:ok, updated} <- Tracks.update(current, changes),
           {:ok, _op} <-
             record_gain_operation(current, gain, paths.backup_rel, batch_id, {source, recording}),
           :ok <- File.mkdir_p(Path.dirname(backup_path)),
           :ok <- File.rename(paths.original, backup_path),
           :ok <- File.rename(paths.ready, abs_path(track)) do
        {:ok, updated}
      end
    end)
  end

  # A move locks the same track row. Recheck the disk bytes as well, because
  # a tag editor or the DJ can change the file while the gain tool is running.
  defp with_current_source(track, original, publish) do
    digest = FileInfo.sha256(original)

    Repo.transact(fn ->
      with %Track{} = current <-
             Tracks.lock_at_path(track.id, track.rel_path) || {:error, :source_changed},
           true <- current.status == :present || {:error, :track_unavailable},
           true <-
             (is_binary(digest) and FileInfo.sha256(abs_path(track)) == digest) ||
               {:error, :source_changed} do
        publish.(current, digest)
      end
    end)
  end

  # The backups and the source may live on different volumes. Always publish
  # from the track's own directory, using an extension the scanner ignores.
  defp prepare_publication(stage, ready) do
    case File.rename(stage, ready) do
      {:error, :exdev} -> FileCopy.copy(stage, ready)
      result -> result
    end
  end

  @doc "Returns a gain backup's relative path when it points to restorable audio in the library."
  @spec available_backup_path(String.t()) :: String.t() | nil
  def available_backup_path(rel) do
    with {:ok, path} <- safe_library_path(rel), :ok <- non_empty_file(path) do
      rel
    else
      _error -> nil
    end
  end

  @doc false
  @spec restore_gain_backup(Track.t(), String.t()) :: {:ok, Track.t()} | {:error, term()}
  def restore_gain_backup(%Track{} = track, rel) when is_binary(rel) do
    case Operations.latest_gain_operation(track.id) do
      %Operation{to: ^rel} = op -> restore_gain_backup(track, op, fn -> {:ok, :restored} end)
      _other -> {:error, :gain_changed}
    end
  end

  @doc false
  @spec restore_gain_backup(Track.t(), Operation.t(), (-> {:ok, term()} | {:error, term()})) ::
          {:ok, Track.t()} | {:error, term()}
  def restore_gain_backup(%Track{} = track, %Operation{} = op, record_restore) do
    target = abs_path(track)
    # The genre writer needs the audio extension; the leading dot keeps scans away.
    stage =
      Path.join(Path.dirname(target), ".#{Uniq.UUID.uuid7()}.part#{Path.extname(target)}")

    try do
      with true <- track.status == :present || {:error, :track_unavailable},
           true <- is_binary(op.to) || {:error, :backup_not_found},
           {:ok, backup} <- safe_library_path(op.to),
           true <- File.regular?(backup) || {:error, :backup_not_found},
           :ok <- File.mkdir_p(Path.dirname(target)),
           :ok <- FileCopy.copy(backup, stage),
           :ok <- non_empty_file(stage),
           :ok <- verify_source(stage, op.source_sha256),
           :ok <- keep_genre(track, op, stage),
           {:ok, lufs, peak} <- restore_readings(stage) do
        attrs = %{
          loudness_lufs: lufs,
          true_peak_dbtp: peak,
          loudness_attempted_at: DateTime.utc_now(:second),
          loudness_measurement_origin: :restore_backup,
          written_sha256: FileInfo.sha256(stage),
          gain_applied_db: nil,
          gain_applied_at: nil
        }

        facts = if Operations.adopted_since?(op), do: FileInfo.audio_facts(stage)
        publish_restoration(track, op.id, {facts, attrs}, stage, record_restore)
      end
    after
      File.rm(stage)
    end
  end

  # A legacy backup has no digest. The existing file must go to quarantine
  # on that path, regardless of what the catalogue says about its gain.
  defp verify_source(_stage, nil), do: :ok

  defp verify_source(stage, sha) do
    if FileInfo.sha256(stage) == sha, do: :ok, else: {:error, :backup_changed}
  end

  # The backup predates any genre filed after the gain, and undoing the gain must
  # not undo that too. Without one the original goes back byte for byte.
  defp keep_genre(track, op, stage) do
    if Operations.tagged_since?(op), do: Tagging.write_file(stage, track.tag_genre), else: :ok
  end

  defp restore_readings(stage) do
    case measure_now(stage) do
      {:error, :loudness_not_measured} -> {:ok, nil, nil}
      result -> result
    end
  end

  # A queued restore can lose its place while copying or measuring. Gain writes
  # lock the same row before recording and publishing their candidate audio.
  defp publish_restoration(track, expected_id, {facts, attrs}, stage, record_restore) do
    Library.transact_publication(fn ->
      with %Track{} = current <-
             Tracks.lock_at_path(track.id, track.rel_path) || {:error, :source_changed},
           true <- current.status == :present || {:error, :track_unavailable},
           true <- current.tag_genre == track.tag_genre || {:error, :source_changed},
           %Operation{id: ^expected_id} = gain <- Operations.latest_gain_operation(current.id),
           true <- not is_nil(facts) or not Operations.adopted_since?(gain),
           :ok <- Operations.supersede_adoption(gain),
           {:ok, current} <- reread(current, facts),
           {:ok, updated} <- Tracks.update(current, Map.merge(attrs, new_verdict(current))),
           {:ok, _} <- record_restore.(),
           :ok <- swap_in(stage, current, gain.recording_sha256) do
        {:ok, updated}
      else
        {:error, _reason} = error -> error
        _other_gain -> {:error, :gain_changed}
      end
    end)
  end

  # A copy adopted after this gain left its own length, beats and markers on the row.
  defp reread(track, nil), do: {:ok, track}

  defp reread(track, facts) do
    with {:ok, _job} <- AnalyzeWorker.enqueue(track.id, prepare: true),
         do: Tracks.replace_recording(track, facts)
  end

  # "Does not play" was said of the file that just left.
  defp new_verdict(%Track{integrity_status: status}) when status in [:corrupt, :missing_file],
    do: %{integrity_status: :unchecked, integrity_error: nil, integrity_checked_at: nil}

  defp new_verdict(_track), do: %{}

  # Only the exact bytes produced by this gain are replaceable. A later
  # scan can describe an entirely different file at this path.
  defp swap_in(stage, track, sha) do
    levelled =
      track.gain_applied_db not in [nil, 0.0] and
        track.integrity_status not in [:corrupt, :missing_file]

    if levelled, do: keep_for_players(track)

    if levelled and is_binary(sha) and FileInfo.sha256(abs_path(track)) == sha do
      File.rename(stage, abs_path(track))
    else
      Library.replace_file(stage, track.rel_path)
    end
  end

  # A second name for the levelled copy while something plays; `playing_path/2` finds it.
  # Best effort: a disk without hard links only loses this.
  defp keep_for_players(track) do
    current = abs_path(track)
    size = file_size(current)

    if QuietMode.active?() do
      File.mkdir_p(undone_dir())
      if size, do: File.ln(current, undone_path(track, size))
    else
      File.rm_rf(undone_dir())
    end
  end

  defp original_snapshot_attrs(%Track{original_loudness_lufs: lufs}, _track) when is_number(lufs),
    do: %{}

  defp original_snapshot_attrs(_current, track) do
    %{
      original_loudness_lufs: track.loudness_lufs,
      original_true_peak_dbtp: track.true_peak_dbtp,
      original_loudness_measured_at: track.loudness_attempted_at
    }
  end

  defp non_empty_file(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, size: size}} when size > 0 -> :ok
      _ -> {:error, :empty_backup}
    end
  end

  defp safe_library_path(rel_path) do
    root = Path.expand(Library.library_root())
    path = Path.expand(Path.join(root, rel_path))

    if String.starts_with?(path, root <> "/"),
      do: {:ok, path},
      else: {:error, :invalid_backup_path}
  end

  defp record_gain_operation(track, gain, backup_rel_path, batch_id, {source, recording}) do
    Operations.record(%{
      track_id: track.id,
      kind: :gain,
      from: to_string(gain),
      to: backup_rel_path,
      source_sha256: source,
      recording_sha256: recording,
      batch_id: batch_id
    })
  end

  defp abs_path(track), do: Path.join(Library.library_root(), track.rel_path)
end
