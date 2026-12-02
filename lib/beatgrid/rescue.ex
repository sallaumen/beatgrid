defmodule Beatgrid.Rescue do
  @moduledoc """
  The library's emergency room. Finds tracks that can no longer PLAY — files
  deleted outside the app (the scan never ran, so they still read `present`)
  and files that stopped decoding (the old in-place gain writer could
  half-write on a brutal kill) — and restores them from the pre-gain backups
  under `_Backups/Gain`, or brings a dedup-quarantined copy back.

  A restore re-measures loudness and resets the applied gain, so the Painel's
  apply-gain flow picks the track up naturally afterwards.
  """

  alias Beatgrid.Audio.IntegrityChecker
  alias Beatgrid.Library
  alias Beatgrid.Library.{Track, Tracks}
  alias Beatgrid.Loudness
  alias Beatgrid.Operations
  alias Beatgrid.Operations.Operation
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Rescue.RescueQuery
  alias Beatgrid.Workers.{IntegrityCheckWorker, RestoreBackupsWorker}

  @adapter Application.compile_env(
             :beatgrid,
             [Beatgrid.Audio.IntegrityChecker, :adapter],
             Beatgrid.Audio.IntegrityCheckerCli
           )

  @topic "rescue"

  @doc "Subscribe to census updates (`{:integrity_checked, track_id}`, `{:backups_restored, result}`)."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @topic)

  @doc """
  Checks one track's playability and persists the verdict. When the checker
  could not judge the file (timeout, ffmpeg missing) nothing is stored and the
  `{:error, {:unchecked, reason}}` comes back as is. Background census checks
  yield their decode to playback before persisting or announcing a verdict.
  """
  @spec check(Track.t(), keyword()) ::
          {:ok, Track.t()}
          | {:error, Ecto.Changeset.t() | IntegrityChecker.unchecked() | :playback_active}
  def check(%Track{} = track, opts \\ []) do
    decode = fn -> @adapter.check(Path.join(Library.library_root(), track.rel_path)) end
    result = if opts[:background], do: QuietMode.run_analysis(decode), else: decode.()

    case result do
      {:error, :playback_active} = interrupted ->
        interrupted

      {:error, {:unchecked, _reason}} = unchecked ->
        unchecked

      verdict ->
        with {:ok, updated} <- Tracks.update(track, integrity_attrs(verdict)) do
          broadcast({:integrity_checked, updated.id})
          {:ok, updated}
        end
    end
  end

  @doc "Enqueues an integrity check for every present track; `{:ok, count}`."
  @spec enqueue_check_all() :: {:ok, non_neg_integer()}
  def enqueue_check_all do
    count =
      [status: :present]
      |> Tracks.list_by()
      |> Enum.reduce(0, fn track, acc ->
        case IntegrityCheckWorker.enqueue(track.id) do
          {:ok, %Oban.Job{conflict?: false}} -> acc + 1
          _conflict_or_error -> acc
        end
      end)

    {:ok, count}
  end

  @doc "Present-track census by integrity status."
  @spec progress() :: %{atom() => non_neg_integer()}
  defdelegate progress, to: RescueQuery, as: :integrity_counts

  @doc "Damaged present tracks with their restorable backup (nil = none on disk)."
  @spec damaged() :: [%{track: Track.t(), backup_rel: String.t() | nil}]
  def damaged do
    tracks = RescueQuery.damaged()
    gains = Operations.latest_applied_by_track(Enum.map(tracks, & &1.id), :gain)

    for track <- tracks do
      %{track: track, backup_rel: backup_on_disk(gains[track.id])}
    end
  end

  @doc "Quarantined tracks with the original path a restore would return them to."
  @spec quarantined() :: [%{track: Track.t(), restore_rel: String.t() | nil}]
  def quarantined do
    root = Library.library_root()
    tracks = Tracks.list_by(status: :quarantined)
    origins = Operations.current_quarantines(Enum.map(tracks, & &1.id))

    for track <- tracks do
      %{
        track: track,
        restore_rel: with(%Operation{from: from} <- origins[track.id], do: from),
        # A ghost: the DB row survived but the file left _Quarantine (deleted
        # by hand or by dump retention) — restoring is impossible; the screen
        # must say so instead of offering a button that fails.
        file?: File.exists?(Path.join(root, track.rel_path))
      }
    end
  end

  @doc """
  Restores a damaged track's audio from its latest gain backup, then re-checks
  integrity so the census reflects the rescue immediately.
  """
  @spec restore_from_backup(Track.t()) :: {:ok, Track.t()} | {:error, term()}
  def restore_from_backup(%Track{} = track) do
    case available_backup(track) do
      nil ->
        {:error, :no_backup}

      backup_rel ->
        with {:ok, restored} <- Loudness.restore_gain_backup(track, backup_rel) do
          recheck(restored)
        end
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
  integrity check still reports a missing or corrupt file.
  """
  @spec restore_from_backups([Ecto.UUID.t()]) :: Beatgrid.Events.restore_result()
  def restore_from_backups(track_ids) do
    results =
      for id <- track_ids,
          %Track{status: :present, integrity_status: status} = track <- [Tracks.get(id)],
          status in [:missing_file, :corrupt] do
        restore_from_backup(track)
      end

    %{
      restored: Enum.count(results, &match?({:ok, _}, &1)),
      failed: Enum.count(results, &(not match?({:ok, _}, &1)))
    }
  end

  @doc "Broadcast a restore-all result from the background worker (contract: `Beatgrid.Events`)."
  @spec broadcast_restored(Beatgrid.Events.restore_result()) :: :ok
  def broadcast_restored(result), do: broadcast({:backups_restored, result})

  @doc "Brings a quarantined copy back to its original path and `:present`."
  @spec restore_from_quarantine(Track.t()) :: {:ok, Track.t()} | {:error, term()}
  def restore_from_quarantine(%Track{} = track) do
    case Operations.current_quarantines([track.id])[track.id] do
      nil ->
        {:error, :no_quarantine_origin}

      operation ->
        case Operations.undo_operation(operation) do
          :undone -> {:ok, Tracks.get(track.id)}
          :failed -> {:error, :restore_failed}
        end
    end
  end

  # The audio is back either way: an unjudged re-check must not read as a
  # failed restore, so the census catches up through the worker instead.
  defp recheck(restored) do
    case check(restored) do
      {:error, {:unchecked, _reason}} ->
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

      {:error, :enoent} ->
        Map.put(base, :integrity_status, :missing_file)

      {:error, {:corrupt, message}} ->
        %{base | integrity_error: message}
        |> Map.put(:integrity_status, :corrupt)
    end
  end

  defp available_backup(track),
    do: backup_on_disk(Operations.latest_gain_operation(track.id))

  defp backup_on_disk(%Operation{to: rel}) when is_binary(rel) do
    if File.regular?(Path.join(Library.library_root(), rel)), do: rel
  end

  defp backup_on_disk(_none), do: nil

  defp broadcast(message),
    do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @topic, message)
end
