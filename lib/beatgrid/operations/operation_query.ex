defmodule Beatgrid.Operations.OperationQuery do
  @moduledoc "All reads for `Beatgrid.Operations.Operation`."

  import Ecto.Query

  alias Beatgrid.Operations.Operation
  alias Beatgrid.Organization.MoveSuggestion
  alias Beatgrid.Repo

  @type list_opt ::
          {:batch_id, Ecto.UUID.t()}
          | {:batch_ids, [Ecto.UUID.t()]}
          | {:ids, [Ecto.UUID.t()]}
          | {:track_id, Ecto.UUID.t()}
          | {:status, atom()}
          | {:kind, atom()}
          | {:limit, pos_integer()}
          | {:preload, list()}
          | {:order_by, term()}

  # Writers for one track hold its row lock. Only legacy operations need
  # the timestamp and UUID fallback, and they precede all ordered writes.
  @newest [desc_nulls_last: :recorded_order, desc: :inserted_at, desc: :id]

  # What "Aplicar no disco" writes. Gain lives in the Painel with its own undo.
  @review_kinds ~w(rename move tag quarantine)a

  @spec get(Ecto.UUID.t()) :: Operation.t() | nil
  def get(id), do: Repo.get(Operation, id)

  @spec list_by([list_opt()]) :: [Operation.t()]
  def list_by(opts \\ []) do
    opts
    |> Keyword.put_new(:order_by, @newest)
    |> Enum.reduce(Operation, &reduce_opt/2)
    |> Repo.all()
  end

  @doc """
  The most recent disk-writing batches, newest first, with what a review screen
  needs to offer an undo: what the batch changed, how many of those changes would
  still come back (`left`) and whether the AI filed it with nobody asking. Gain
  batches are excluded — the Painel owns those and restores them from its own backups.
  """
  @spec recent_batches(keyword()) :: [
          %{
            batch_id: Ecto.UUID.t(),
            count: non_neg_integer(),
            kinds: %{atom() => pos_integer()},
            left: non_neg_integer(),
            at: DateTime.t(),
            undoable?: boolean(),
            by_ai?: boolean()
          }
        ]
  def recent_batches(opts \\ []) do
    limit = Keyword.get(opts, :limit, 5)

    Operation
    |> where([o], o.kind in ^@review_kinds)
    # An automatic filing keeps the batch of the run that suggested it. "Aplicar" opens its own.
    |> join(:left, [o], s in MoveSuggestion,
      on: s.id == o.suggestion_id and s.batch_id == o.batch_id
    )
    |> group_by([o], o.batch_id)
    |> select([o, s], %{
      batch_id: o.batch_id,
      count: count(o.id),
      at: max(o.inserted_at),
      left: filter(count(o.id), o.status == :applied),
      by_ai?: count(s.id) > 0,
      rename: filter(count(o.id), o.kind == :rename),
      move: filter(count(o.id), o.kind == :move),
      tag: filter(count(o.id), o.kind == :tag),
      quarantine: filter(count(o.id), o.kind == :quarantine)
    })
    |> order_by([o],
      desc_nulls_last: max(o.recorded_order),
      desc: max(o.inserted_at),
      desc: o.batch_id
    )
    |> limit(^limit)
    |> Repo.all()
    |> Enum.map(fn row ->
      {kinds, batch} = Map.split(row, @review_kinds)

      Map.merge(batch, %{
        kinds: Map.reject(kinds, fn {_kind, count} -> count == 0 end),
        undoable?: batch.left > 0
      })
    end)
  end

  @doc """
  The latest applied operation of `kind` for each of the given tracks, in one
  query (the per-track `list_by(track_id: …, limit: 1)` without the N+1).
  """
  @spec latest_applied_by_track([Ecto.UUID.t()], atom()) :: %{Ecto.UUID.t() => Operation.t()}
  def latest_applied_by_track(track_ids, kind) do
    Operation
    |> where([o], o.kind == ^kind and o.status == :applied)
    |> latest_by_track(track_ids)
  end

  @doc "The current gain per track, if its latest outstanding operation is still applied."
  @spec current_gains([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => Operation.t()}
  def current_gains(track_ids) do
    outstanding_gains()
    |> latest_by_track(track_ids)
    |> Map.filter(fn {_track, op} -> op.status == :applied end)
  end

  @doc "Every gain operation, newest first, with only what a batch summary needs."
  @spec gain_history() :: [Operation.t()]
  def gain_history do
    from(o in Operation,
      where: o.kind == :gain,
      order_by: ^@newest,
      select: struct(o, [:id, :batch_id, :from, :status, :inserted_at])
    )
    |> Repo.all()
  end

  @doc "The newest gain still reflected in the operation history."
  @spec newest_gain_backup() :: Operation.t() | nil
  def newest_gain_backup do
    outstanding_gains()
    |> order_by(^@newest)
    |> limit(1)
    |> select([o], struct(o, [:kind, :status, :batch_id, :to]))
    |> Repo.one()
  end

  @doc "Streams current gain backups newest first; consume inside a transaction."
  @spec stream_gain_backups() :: Enumerable.t()
  def stream_gain_backups do
    current =
      outstanding_gains()
      |> newest_per_track()
      |> select(
        [o],
        struct(o, [:id, :track_id, :recorded_order, :inserted_at, :kind, :status, :batch_id, :to])
      )

    from(o in subquery(current),
      where: o.status == :applied and not is_nil(o.to),
      order_by: ^@newest,
      select: struct(o, [:kind, :status, :batch_id, :to])
    )
    |> Repo.stream(max_rows: 32)
  end

  # An older backup is eligible again only after every later gain was undone.
  # A failed undo in a historical row also blocks stepping past that version.
  # A missing file can be rescued while its catalogue entry is still present.
  defp outstanding_gains do
    from(o in Operation,
      join: track in assoc(o, :track),
      where: track.status == :present and o.kind == :gain and o.status != :undone
    )
  end

  @doc "The latest outstanding move at or after this operation, including a failed undo."
  @spec latest_move_since(Operation.t()) :: {Ecto.UUID.t(), atom()} | nil
  def latest_move_since(move) do
    from(o in Operation,
      where: o.track_id == ^move.track_id and o.kind == :move and o.status != :undone,
      where: ^at_or_after(move),
      order_by: ^@newest,
      select: {o.id, o.status},
      limit: 1
    )
    |> Repo.one()
  end

  @doc "Whether the app wrote or put back the track's genre tag after this operation."
  @spec tagged_since?(Operation.t()) :: boolean()
  def tagged_since?(%Operation{track_id: track_id, inserted_at: at}) do
    Repo.exists?(
      from o in Operation,
        where: o.track_id == ^track_id and o.kind == :tag,
        where: o.updated_at >= ^at
    )
  end

  @doc """
  Whether the app rewrote this track's file before it began to record what it writes. Those
  gains and genre tags left no hash, so a difference from the catalogue proves nothing.
  """
  @spec wrote_unrecorded?(Ecto.UUID.t()) :: boolean()
  def wrote_unrecorded?(track_id) do
    from(o in Operation,
      where: o.track_id == ^track_id and o.kind in [:gain, :tag, :adopt],
      order_by: ^@newest,
      limit: 1,
      select: o.kind
    )
    |> Repo.one()
    |> Kernel.in([:gain, :tag])
  end

  @doc "Whether a copy took the place of the track's file after this operation, even if undone."
  @spec adopted_since?(Operation.t()) :: boolean()
  def adopted_since?(%Operation{} = op) do
    Repo.exists?(
      from o in Operation,
        where: o.track_id == ^op.track_id and o.kind == :adopt and o.id != ^op.id,
        where: ^at_or_after(op)
    )
  end

  defp at_or_after(%Operation{recorded_order: n}) when is_integer(n),
    do: dynamic([o], o.recorded_order >= ^n)

  # Include ambiguous legacy ties rather than keeping stale recording metadata.
  defp at_or_after(%Operation{inserted_at: at}),
    do: dynamic([o], not is_nil(o.recorded_order) or o.inserted_at >= ^at)

  @doc "The latest actual quarantine move per track, when still applied."
  @spec current_quarantines([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => Operation.t()}
  def current_quarantines(track_ids) do
    Operation
    |> where([o], o.kind == :quarantine and o.from != o.to)
    |> latest_by_track(track_ids)
    |> Map.filter(fn {_id, op} -> op.status == :applied end)
  end

  defp latest_by_track(_query, []), do: %{}

  defp latest_by_track(query, track_ids) do
    query
    |> where([o], o.track_id in ^track_ids)
    |> newest_per_track()
    |> Repo.all()
    |> Map.new(&{&1.track_id, &1})
  end

  defp newest_per_track(query) do
    query
    |> distinct([o], o.track_id)
    |> order_by([o], asc: o.track_id)
    |> order_by(^@newest)
  end

  @spec count([list_opt()]) :: non_neg_integer()
  def count(opts \\ []) do
    opts
    |> Enum.reduce(Operation, &reduce_opt/2)
    |> Repo.aggregate(:count, :id)
  end

  defp reduce_opt({:batch_id, batch_id}, q), do: where(q, [o], o.batch_id == ^batch_id)
  defp reduce_opt({:batch_ids, ids}, q), do: where(q, [o], o.batch_id in ^ids)
  defp reduce_opt({:ids, ids}, q), do: where(q, [o], o.id in ^ids)
  defp reduce_opt({:track_id, track_id}, q), do: where(q, [o], o.track_id == ^track_id)
  defp reduce_opt({:status, status}, q), do: where(q, [o], o.status == ^status)
  defp reduce_opt({:kind, kind}, q), do: where(q, [o], o.kind == ^kind)
  defp reduce_opt({:limit, n}, q), do: limit(q, ^n)
  defp reduce_opt({:preload, preloads}, q), do: preload(q, ^preloads)
  defp reduce_opt({:order_by, order}, q), do: order_by(q, ^order)

  defp reduce_opt({opt, value}, _q),
    do: raise(Beatgrid.Query.FilterError, field: opt, value: value)
end
