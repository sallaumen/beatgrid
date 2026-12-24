defmodule Beatgrid.Workers.EnrichWorker do
  @moduledoc """
  Enriches downloaded tracks against Soundcharts in the background, broadcasting
  `{:enrich_progress, …}` per item so the LiveView shows live progress. Runs on
  the `:soundcharts` queue (concurrency 1) so it serializes the quota-spending with
  the other Soundcharts workers. Three scopes:

    * `"track"`  — one track, enqueued by the per-track "Atualizar metadados" button.
    * `"pending"` — every downloaded-but-unfiled track, enqueued by the dashboard.
    * `"rare"`   — faixas que o Soundcharts não achou; enriquecimento sem chamada de API:
                   análise local (BPM + tom) + classificação via IA.

  Soundcharts is button-triggered: this worker is only ever *enqueued by a UI
  click*, never auto. Budget exhaustion returns `:ok` (so Oban doesn't retry
  pointlessly) and carries `budget_exhausted: true` on the final broadcast. A crash
  on one track is logged and the batch goes on; any other crash propagates and Oban
  retries up to 3×.
  """
  # `unique` so a double-click (or a Lifeline-rescued retry while one is still in
  # flight) can't stack duplicate jobs: at most one in-flight job per scope+id
  # (the "pending" batch shares scope only; per-track jobs key on the track id).
  # No time limit: a job can wait out a whole set while the queue is paused.
  require Logger

  use Oban.Worker,
    queue: :soundcharts,
    max_attempts: 3,
    unique: [period: :infinity, keys: [:scope, :id], states: :incomplete]

  alias Beatgrid.Library.Tracks
  alias Beatgrid.Review
  alias Beatgrid.YouTube

  @doc "Enqueues an enrich for a scope (`\"track\"` needs `id:`); stamps a batch id when absent."
  @spec enqueue(String.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(scope, opts \\ []) do
    %{"scope" => scope, "batch_id" => opts[:batch_id] || Uniq.UUID.uuid7()}
    |> put_id(opts[:id])
    |> new(job_opts(scope))
    |> Oban.insert()
  end

  # A running "pending" batch listed its tracks when it started, so a request made during it
  # needs one more run. A waiting batch has not listed anything yet and covers the request.
  defp job_opts("pending"),
    do: [unique: [states: [:available, :scheduled, :retryable, :suspended]]]

  defp job_opts(_scope), do: []

  defp put_id(args, nil), do: args
  defp put_id(args, id), do: Map.put(args, "id", id)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"scope" => "track", "id" => id, "batch_id" => bid}}) do
    Logger.metadata(batch_id: bid, track_id: id)

    YouTube.broadcast_enrich(%{
      batch_id: bid,
      scope: "track",
      id: id,
      status: :running,
      done: 0,
      total: 1
    })

    {done, resolved, budget} = enrich_ids([id], bid, "track", id)

    YouTube.broadcast_enrich(%{
      batch_id: bid,
      scope: "track",
      id: id,
      status: :done,
      done: done,
      total: 1,
      resolved: resolved,
      budget_exhausted: budget
    })

    :ok
  end

  def perform(%Oban.Job{args: %{"scope" => "rare", "batch_id" => bid}}) do
    Logger.metadata(batch_id: bid)

    ids = YouTube.rare_unfiled_ids()
    total = length(ids)

    YouTube.broadcast_enrich(%{
      batch_id: bid,
      scope: "rare",
      id: nil,
      status: :running,
      done: 0,
      total: total
    })

    # Per-AI-batch ticks — a 98-track run takes minutes and a bar stuck at 0%
    # reads as broken.
    {:ok, counts} =
      YouTube.enrich_fallback(ids, fn done, _total ->
        YouTube.broadcast_enrich(%{
          batch_id: bid,
          scope: "rare",
          id: nil,
          status: :running,
          done: done,
          total: total
        })
      end)

    YouTube.broadcast_enrich(
      Map.merge(counts, %{
        batch_id: bid,
        scope: "rare",
        id: nil,
        status: :done,
        done: total,
        total: total,
        resolved: 0,
        budget_exhausted: false
      })
    )

    :ok
  end

  def perform(%Oban.Job{args: %{"scope" => "pending", "batch_id" => bid}}) do
    Logger.metadata(batch_id: bid)

    ids = YouTube.pending_ids()
    total = length(ids)

    YouTube.broadcast_enrich(%{
      batch_id: bid,
      scope: "pending",
      id: nil,
      status: :running,
      done: 0,
      total: total
    })

    # Batch AI title-refinement (no quota) before the per-track resolution loop —
    # reports per-batch progress so the bar moves instead of sitting at 0.
    YouTube.refine_titles(ids, fn refined, refine_total ->
      YouTube.broadcast_enrich(%{
        batch_id: bid,
        scope: "pending",
        id: nil,
        status: :refining,
        done: refined,
        total: refine_total
      })
    end)

    {done, resolved, budget} = enrich_ids(ids, bid, "pending", nil)

    YouTube.broadcast_enrich(%{
      batch_id: bid,
      scope: "pending",
      id: nil,
      status: :done,
      done: done,
      total: total,
      resolved: resolved,
      budget_exhausted: budget
    })

    :ok
  end

  # Iterate, broadcasting per item; stop early on budget exhaustion; one batched
  # reclassify at the end over just the tracks we actually processed.
  defp enrich_ids(ids, bid, scope, single_id) do
    total = length(ids)

    ctx = %{batch_id: bid, scope: scope, id: single_id, total: total}

    {done, resolved, budget, processed} =
      Enum.reduce_while(ids, {0, 0, false, []}, &enrich_step(&1, &2, ctx))

    # Tail: batch the AI re-evaluation + reclassification (+ análise-fallback pras
    # no-match) over just the tracks we processed — one batched pass, not one AI call
    # per track. Made visible with a `:finishing` phase.
    if processed != [] do
      YouTube.broadcast_enrich(Map.merge(ctx, %{status: :finishing, done: done}))
      Review.reevaluate_tracks(processed)
      YouTube.enrich_fallback(processed)
    end

    {done, resolved, budget}
  end

  defp enrich_step(id, {done, res, b, acc}, ctx) do
    case Tracks.get(id) do
      # Hard-deleted between enqueue and perform — skip it (counted as done so
      # the progress bar still completes) instead of crashing the whole batch.
      nil -> skip_missing(id, {done, res, b, acc}, ctx)
      track -> resolve_step(track, id, {done, res, b, acc}, ctx)
    end
  end

  defp skip_missing(id, {done, res, _b, acc}, ctx) do
    done = done + 1
    Logger.info("enrich: track #{id} gone before enrich — skipped", track_id: id)
    YouTube.broadcast_enrich(Map.merge(ctx, %{status: :running, done: done, resolved: res}))
    {:cont, {done, res, false, acc}}
  end

  defp resolve_step(track, id, {done, res, _b, acc}, ctx) do
    case resolve_track(track) do
      :budget_exhausted ->
        {:halt, {done, res, true, acc}}

      outcome ->
        done = done + 1
        res = res + if outcome == :resolved, do: 1, else: 0

        YouTube.broadcast_enrich(Map.merge(ctx, %{status: :running, done: done, resolved: res}))

        {:cont, {done, res, false, [id | acc]}}
    end
  end

  # One song the app cannot take must not hold back the tracks after it, and a retried
  # job would pay for its search again.
  defp resolve_track(track) do
    YouTube.resolve_track_enrich(track)
  rescue
    error ->
      Logger.error("enrich: track #{track.id} failed: #{Exception.message(error)}",
        track_id: track.id
      )

      :no_match
  end
end
