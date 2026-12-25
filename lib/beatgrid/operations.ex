defmodule Beatgrid.Operations do
  @moduledoc """
  The unified, persistent log of disk mutations (rename / move / tag) applied
  through the review surface. Every apply records an operation; `undo_batch/1`
  reverts an entire apply-batch by delegating to the owning context's `undo/1`,
  which keeps the suggestion status consistent with what the UI shows. This log
  is what the "Desfazer" action targets, and it survives the toast.
  """
  alias Beatgrid.Library
  alias Beatgrid.Library.{NameSync, Track, Tracks}
  alias Beatgrid.Loudness
  alias Beatgrid.Operations.{Operation, OperationQuery}
  alias Beatgrid.Organization
  alias Beatgrid.Repo
  alias Beatgrid.Tagging

  @spec record(map()) :: {:ok, Operation.t()} | {:error, Ecto.Changeset.t()}
  def record(attrs), do: %Operation{} |> Operation.changeset(attrs) |> Repo.insert()

  @operations_topic "operations"

  @doc "Subscribe to batch undo outcomes (`{:batch_undone, _}`, `{:batch_undo_failed, _}`)."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @operations_topic)

  @doc "Broadcast an undo-batch result from the background worker (contract: `Beatgrid.Events`)."
  @spec broadcast_undone(Beatgrid.Events.undo_result()) :: :ok
  def broadcast_undone(result),
    do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @operations_topic, {:batch_undone, result})

  @doc "Broadcast that the undo job gave up, so no screen keeps waiting for its result."
  @spec broadcast_undo_failed(Beatgrid.Events.undo_failure()) :: :ok
  def broadcast_undo_failed(failure),
    do:
      Phoenix.PubSub.broadcast(Beatgrid.PubSub, @operations_topic, {:batch_undo_failed, failure})

  @spec list_by(keyword()) :: [Operation.t()]
  def list_by(opts \\ []), do: OperationQuery.list_by(opts)

  @spec count(keyword()) :: non_neg_integer()
  def count(opts \\ []), do: OperationQuery.count(opts)

  defdelegate recent_batches(opts \\ []), to: OperationQuery

  @doc "Latest applied operation of `kind` per track, for many tracks in one query."
  @spec latest_applied_by_track([Ecto.UUID.t()], atom()) :: %{Ecto.UUID.t() => Operation.t()}
  defdelegate latest_applied_by_track(track_ids, kind), to: OperationQuery

  defdelegate current_gains(track_ids), to: OperationQuery

  @doc "Whether the app wrote or put back the track's genre tag after this operation."
  @spec tagged_since?(Operation.t()) :: boolean()
  defdelegate tagged_since?(operation), to: OperationQuery

  @doc "Whether a copy took the place of the track's file after this operation, even if undone."
  @spec adopted_since?(Operation.t()) :: boolean()
  defdelegate adopted_since?(operation), to: OperationQuery

  @doc "Whether the app rewrote this track's file before it began to record what it writes."
  @spec wrote_unrecorded?(Ecto.UUID.t()) :: boolean()
  defdelegate wrote_unrecorded?(track_id), to: OperationQuery

  @doc "The last adoption, including a failed or superseded one. Never fall back to an older copy."
  @spec latest_adoption(Ecto.UUID.t()) :: Operation.t() | nil
  def latest_adoption(track_id) do
    list_by(track_id: track_id, kind: :adopt, limit: 1)
    |> List.first()
  end

  @doc "Retire the return path when restoring an older recording under the track lock."
  @spec supersede_adoption(Operation.t()) :: :ok | {:error, Ecto.Changeset.t()}
  def supersede_adoption(%Operation{kind: :gain} = gain) do
    with %Operation{status: :applied} = op <- latest_adoption(gain.track_id),
         true <- adopted_since?(gain) do
      changes = Operation.changeset(op, %{status: :failed, error: "recording_replaced"})
      with {:ok, _} <- Repo.update(changes), do: :ok
    else
      _ -> :ok
    end
  end

  @doc "Latest quarantine moves that still have an applied operation to undo."
  @spec current_quarantines([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => Operation.t()}
  defdelegate current_quarantines(track_ids), to: OperationQuery

  @doc "Batch id of the most recent applied gain operation, if any backup can be restored."
  @spec latest_gain_batch_id() :: Ecto.UUID.t() | nil
  def latest_gain_batch_id do
    case OperationQuery.newest_gain_backup() do
      nil ->
        nil

      operation ->
        if gain_backup_on_disk(operation), do: operation.batch_id, else: find_gain_batch()
    end
  end

  defp find_gain_batch do
    {:ok, operation} =
      Repo.transact(fn ->
        {:ok, Enum.find(OperationQuery.stream_gain_backups(), &gain_backup_on_disk/1)}
      end)

    operation && operation.batch_id
  end

  @type gain_batch :: %{
          key: Ecto.UUID.t(),
          batch_ids: [Ecto.UUID.t()],
          at: DateTime.t(),
          since: DateTime.t(),
          count: pos_integer(),
          applied: non_neg_integer(),
          min_db: float() | nil,
          max_db: float() | nil
        }

  @doc """
  Gain batches, newest first. Neighbouring one-track batches (each import
  levels its own track) come back as a single row holding all their ids.
  """
  @spec gain_batches() :: [gain_batch()]
  def gain_batches do
    history = OperationQuery.gain_history()
    batches = Enum.group_by(history, & &1.batch_id)

    history
    |> Enum.uniq_by(& &1.batch_id)
    |> Enum.map(fn op -> gain_batch([op.batch_id], Map.fetch!(batches, op.batch_id)) end)
    |> Enum.chunk_while(nil, &chunk_singles/2, &{:cont, &1, nil})
    |> Enum.reject(&is_nil/1)
  end

  defp gain_batch(batch_ids, ops) do
    gains = for %{from: from} <- ops, gain = parse_gain(from), do: gain
    stamps = Enum.map(ops, & &1.inserted_at)

    %{
      key: hd(batch_ids),
      batch_ids: batch_ids,
      at: Enum.max(stamps, DateTime),
      since: Enum.min(stamps, DateTime),
      count: length(ops),
      applied: Enum.count(ops, &(&1.status == :applied)),
      min_db: Enum.min(gains, fn -> nil end),
      max_db: Enum.max(gains, fn -> nil end)
    }
  end

  defp parse_gain(text) do
    case Float.parse(text || "") do
      {gain, ""} -> gain
      _invalid -> nil
    end
  end

  # Rows arrive newest first, so the row being extended is always the newer one.
  defp chunk_singles(%{count: 1} = batch, %{batch_ids: ids} = singles)
       when length(ids) == singles.count do
    {:cont,
     %{
       singles
       | batch_ids: ids ++ batch.batch_ids,
         since: batch.since,
         count: singles.count + 1,
         applied: singles.applied + batch.applied,
         min_db: min_gain(singles.min_db, batch.min_db),
         max_db: max_gain(singles.max_db, batch.max_db)
     }}
  end

  defp chunk_singles(batch, nil), do: {:cont, batch}
  defp chunk_singles(batch, previous), do: {:cont, previous, batch}

  defp min_gain(a, b), do: [a, b] |> Enum.reject(&is_nil/1) |> Enum.min(fn -> nil end)
  defp max_gain(a, b), do: [a, b] |> Enum.reject(&is_nil/1) |> Enum.max(fn -> nil end)

  @type gain_entry :: %{
          operation: Operation.t(),
          gain_db: float() | nil,
          current?: boolean(),
          backup?: boolean()
        }

  @doc """
  The gain operations of the given batches with their tracks. `current?` says the
  track still carries that gain; `backup?` reads the disk for its original.
  """
  @spec gain_entries([Ecto.UUID.t()]) :: [gain_entry()]
  def gain_entries(batch_ids) do
    ops = list_by(batch_ids: batch_ids, kind: :gain, preload: [:track])
    current = current_gains(Enum.map(ops, & &1.track_id))

    for op <- ops do
      %{
        operation: op,
        gain_db: parse_gain(op.from),
        current?: match?(%{id: id} when id == op.id, current[op.track_id]),
        backup?: gain_backup_on_disk(op) != nil
      }
    end
  end

  @doc "Latest applied gain operation for a track, including its recorded backup path."
  @spec latest_gain_operation(Ecto.UUID.t()) :: Operation.t() | nil
  def latest_gain_operation(track_id) do
    [track_id] |> current_gains() |> Map.get(track_id)
  end

  @doc "Latest applied gain backup for a track, if its file is still available."
  @spec latest_gain_backup(Ecto.UUID.t()) :: String.t() | nil
  def latest_gain_backup(track_id),
    do: track_id |> latest_gain_operation() |> gain_backup_on_disk()

  @doc "Returns the backup path of an applied gain operation while its file exists."
  @spec gain_backup_on_disk(Operation.t() | nil) :: String.t() | nil
  def gain_backup_on_disk(%Operation{kind: :gain, status: :applied, to: rel})
      when is_binary(rel) do
    Loudness.available_backup_path(rel)
  end

  def gain_backup_on_disk(_operation), do: nil

  @doc "Runs a manual move or tag update while its track occupies the expected path and revision."
  @spec transact_current_move(
          Track.t(),
          Operation.t(),
          (Track.t() -> {:ok, term()} | {:error, term()})
        ) :: {:ok, term()} | {:error, term()}
  def transact_current_move(track, move, write) do
    # The tag adapter has its own deadline. Only the track row is locked during
    # its stream copy; the library-wide publication lock is for short renames.
    Repo.transact(
      fn ->
        with %{status: :present} = current <- Tracks.lock_at_path(track.id, track.rel_path),
             true <- at_move?(current, move, OperationQuery.latest_move_since(move)) do
          write.(current)
        else
          _changed -> {:error, :move_changed}
        end
      end,
      timeout: :infinity
    )
  end

  defp at_move?(track, %{id: id, status: :applied, to: folder}, {id, :applied}),
    do: track.genre_folder == folder and Library.genre_folder_for_rel(track.rel_path) == folder

  # A job can stop after returning the file but before restoring its tag.
  defp at_move?(track, %{status: :undone, from: from}, nil),
    do: Path.dirname(track.rel_path) == Path.dirname(from)

  defp at_move?(_track, _move, _version), do: false

  @doc "Reverts ONE applied operation (same dispatch as `undo_batch/1`)."
  @spec undo_operation(Operation.t()) :: :undone | :failed
  def undo_operation(%Operation{kind: :tag, suggestion_id: nil} = tag) do
    moves = list_by(track_id: tag.track_id, batch_id: tag.batch_id, kind: :move)
    undo_tag(tag, Enum.find(moves, &manual_move?/1), :single)
  end

  def undo_operation(operation), do: undo_one(operation)

  @doc """
  Reverts the applied operations in a batch, settling manual moves before their
  companion tags. The owning context also reverts its suggestion. One failure
  does not abort the rest. Returns the undone/failed counts.
  """
  @spec undo_batch(Ecto.UUID.t()) ::
          {:ok, %{undone: non_neg_integer(), failed: non_neg_integer()}}
  def undo_batch(batch_id) do
    operations = list_by(batch_id: batch_id)
    moves = Enum.filter(operations, &(&1.status == :applied and manual_move?(&1)))
    paths = Enum.map(moves, &undo_operation/1)

    # The forward tag can finish while we wait for the path's track lock. A
    # restarted batch may also find a completed move with a still-pending tag.
    current = if moves == [], do: operations, else: list_by(batch_id: batch_id)
    parents = for move <- current, manual_move?(move), into: %{}, do: {move.track_id, move}

    remaining =
      for op <- current, op.status == :applied, not manual_move?(op) do
        case op do
          %{kind: :tag, suggestion_id: nil} -> undo_tag(op, parents[op.track_id], :batch)
          _ -> undo_one(op)
        end
      end

    results = paths ++ remaining
    undone = Enum.count(results, &(&1 == :undone))
    {:ok, %{undone: undone, failed: length(results) - undone}}
  end

  defp manual_move?(%{kind: :move, suggestion_id: nil}), do: true
  defp manual_move?(_operation), do: false

  defp undo_tag(tag, nil, _scope), do: undo_one(tag)
  defp undo_tag(_tag, %{status: :applied}, :batch), do: :failed

  defp undo_tag(tag, move, _scope),
    do: on_move_track(move, &restore_move_tag(&1, tag)) |> undo_result()

  defp undo_one(%Operation{kind: :rename, suggestion_id: sid} = op),
    do: do_undo(op, NameSync.get(sid), &NameSync.undo/1)

  defp undo_one(%Operation{kind: :move, suggestion_id: nil, status: :applied} = move) do
    Library.transact_publication(fn -> on_move_track(move, &restore_move_path(&1, move)) end)
    |> undo_result()
  end

  defp undo_one(%Operation{kind: :move, suggestion_id: nil}), do: :failed

  defp undo_one(%Operation{kind: :move, suggestion_id: sid} = op),
    do: do_undo(op, Organization.get(sid), &Organization.undo/1)

  defp undo_one(%Operation{kind: :tag, from: from} = op) do
    case Tracks.get(op.track_id) do
      nil ->
        mark_failed(op, :track_not_found)

      %{tag_genre: genre} when genre != op.to ->
        mark_failed(op, :tag_changed)

      track ->
        do_undo(
          op,
          track,
          &Tagging.holding(&1, fn current -> Tagging.restore_genre(current, from) end)
        )
    end
  end

  # Old audit cards could record the same path twice. Undoing that no-op
  # changes only its history, leaving the actual move available for restoration.
  defp undo_one(%Operation{kind: :quarantine, from: path, to: path} = op) when is_binary(path),
    do: mark_undone(op)

  # A quarantine is reverted by moving the file back out of `_Quarantine` to its
  # original path (`op.from`) and flipping the track back to `:present`.
  defp undo_one(%Operation{kind: :quarantine} = op) do
    case Tracks.get(op.track_id) do
      nil ->
        mark_failed(op, :track_not_found)

      %{status: :quarantined} = track ->
        if current_quarantine?(op, track),
          do: do_undo(op, track, &Library.restore_from_quarantine(&1, op.from)),
          else: mark_failed(op, :quarantine_changed)

      %{status: :present, rel_path: path} when path == op.from ->
        mark_undone(op)

      _ ->
        mark_failed(op, :track_not_quarantined)
    end
  end

  # An adoption (`Beatgrid.Rescue.adopt/3`) is reverted by moving the adopted
  # file back where it was found; the track is a ghost again.
  defp undo_one(%Operation{kind: :adopt, status: :applied} = op) do
    case Tracks.get(op.track_id) do
      %Track{rel_path: path} = track when path == op.to ->
        do_undo(op, track, &Beatgrid.Rescue.release_adopted(&1, op))

      _gone_or_moved ->
        mark_failed(op, :track_changed)
    end
  end

  defp undo_one(%Operation{kind: :adopt}), do: :failed

  defp undo_one(%Operation{kind: :gain, id: id, from: gain_string} = op) do
    with {_gain, ""} <- Float.parse(gain_string || ""),
         %{} = track <- Tracks.get(op.track_id) do
      case latest_gain_operation(track.id) do
        %Operation{id: ^id} = current -> undo_current_gain(track, current)
        _stale_gain -> :failed
      end
    else
      nil -> mark_failed(op, :track_not_found)
      _invalid_gain -> mark_failed(op, :invalid_gain)
    end
  end

  defp restore_move_path(track, move) do
    with {:ok, _} <- update_undone(move), do: Library.return_to_folder(track, move.from)
  end

  defp on_move_track(move, write) do
    case Tracks.get(move.track_id) do
      nil -> {:error, :track_not_found}
      track -> transact_current_move(track, move, write)
    end
  end

  defp undo_result({:ok, :failed}), do: :failed
  defp undo_result({:ok, _restored}), do: :undone
  defp undo_result({:error, _changed}), do: :failed

  defp restore_move_tag(current, tag) do
    case OperationQuery.get(tag.id) do
      %{status: :applied, to: genre} when genre == current.tag_genre ->
        {:ok, do_undo(tag, current, &Tagging.restore_genre(&1, tag.from))}

      %{status: :applied} ->
        {:ok, mark_failed(tag, :tag_changed)}

      %{status: :undone} ->
        {:ok, :undone}

      _failed ->
        {:ok, :failed}
    end
  end

  defp undo_current_gain(track, op) do
    case Loudness.restore_gain_backup(track, op, fn -> update_undone(op) end) do
      {:ok, _track} -> :undone
      {:error, :gain_changed} -> :failed
      {:error, _reason} = error -> mark_failed(op, error)
    end
  end

  defp current_quarantine?(op, track) do
    latest = current_quarantines([track.id])[track.id]

    # Older Dedup rows stored only the fixed quarantine directory; keep those
    # recoverable only as the latest operation with an actual quarantine path.
    destination_matches? =
      track.rel_path == op.to or
        (op.to == "_Quarantine" and Path.dirname(track.rel_path) == "_Quarantine")

    latest && latest.id == op.id && destination_matches?
  end

  defp do_undo(op, nil, _undo), do: mark_failed(op, :suggestion_not_found)

  defp do_undo(op, suggestion, undo) do
    case undo.(suggestion) do
      {:ok, _} -> mark_undone(op)
      error -> mark_failed(op, error)
    end
  end

  defp mark_undone(op) do
    {:ok, _} = update_undone(op)
    :undone
  end

  defp update_undone(op),
    do: op |> Operation.changeset(%{status: :undone, error: nil}) |> Repo.update()

  # A failed restoration hasn't reverted the operation. Keep it applied so the DJ
  # can try again when the file is back. Only what no longer exists is final.
  defp mark_failed(%Operation{kind: kind} = op, error)
       when kind in [:gain, :quarantine, :adopt] or
              error not in [:track_not_found, :suggestion_not_found] do
    {:ok, _} = op |> Operation.changeset(%{error: inspect(error)}) |> Repo.update()
    :failed
  end

  defp mark_failed(op, error) do
    {:ok, _} =
      op |> Operation.changeset(%{status: :failed, error: inspect(error)}) |> Repo.update()

    :failed
  end
end
