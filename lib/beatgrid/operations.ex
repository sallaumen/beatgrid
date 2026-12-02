defmodule Beatgrid.Operations do
  @moduledoc """
  The unified, persistent log of disk mutations (rename / move / tag) applied
  through the review surface. Every apply records an operation; `undo_batch/1`
  reverts an entire apply-batch by delegating to the owning context's `undo/1`,
  which keeps the suggestion status consistent with what the UI shows. This log
  is what the "Desfazer" action targets, and it survives the toast.
  """
  alias Beatgrid.Library
  alias Beatgrid.Library.{NameSync, Tracks}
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

  @doc "Reverts ONE applied operation (same dispatch as `undo_batch/1`)."
  @spec undo_operation(Operation.t()) :: :undone | :failed
  def undo_operation(%Operation{} = operation), do: undo_one(operation)

  @doc """
  Reverts every still-applied operation in a batch, newest first, delegating to
  the owning context so the suggestion is flipped back to `:undone` too. One
  failure does not abort the rest. Returns the undone/failed counts.
  """
  @spec undo_batch(Ecto.UUID.t()) ::
          {:ok, %{undone: non_neg_integer(), failed: non_neg_integer()}}
  def undo_batch(batch_id) do
    results =
      [batch_id: batch_id, status: :applied]
      |> OperationQuery.list_by()
      |> Enum.map(&undo_one/1)

    {:ok,
     %{
       undone: Enum.count(results, &(&1 == :undone)),
       failed: Enum.count(results, &(&1 == :failed))
     }}
  end

  defp undo_one(%Operation{kind: :rename, suggestion_id: sid} = op),
    do: do_undo(op, NameSync.get(sid), &NameSync.undo/1)

  # A manual move (no backing suggestion) is reverted by relocating the file back
  # to `op.from`, into whatever folder that path belongs to.
  defp undo_one(%Operation{kind: :move, suggestion_id: nil} = op) do
    case Tracks.get(op.track_id) do
      nil ->
        mark_failed(op, :track_not_found)

      track ->
        do_undo(op, track, fn t ->
          Library.relocate(t, op.from, Library.genre_folder_for_rel(op.from))
        end)
    end
  end

  defp undo_one(%Operation{kind: :move, suggestion_id: sid} = op),
    do: do_undo(op, Organization.get(sid), &Organization.undo/1)

  defp undo_one(%Operation{kind: :tag, from: from} = op) do
    case Tracks.get(op.track_id) do
      nil -> mark_failed(op, :track_not_found)
      track -> do_undo(op, track, &Tagging.restore_genre(&1, from))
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

  defp undo_one(%Operation{kind: :gain, id: id, from: gain_string} = op) do
    with {_gain, ""} <- Float.parse(gain_string || ""),
         %{} = track <- Tracks.get(op.track_id) do
      case latest_gain_operation(track.id) do
        %Operation{id: ^id} -> undo_current_gain(track, op)
        _stale_gain -> :failed
      end
    else
      nil -> mark_failed(op, :track_not_found)
      _invalid_gain -> mark_failed(op, :invalid_gain)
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

  # A failed restoration hasn't reverted the operation. Keep it applied so its
  # exact version remains eligible when the original becomes available again.
  defp mark_failed(%Operation{kind: kind} = op, error) when kind in [:gain, :quarantine] do
    {:ok, _} = op |> Operation.changeset(%{error: inspect(error)}) |> Repo.update()
    :failed
  end

  defp mark_failed(op, error) do
    {:ok, _} =
      op |> Operation.changeset(%{status: :failed, error: inspect(error)}) |> Repo.update()

    :failed
  end
end
