defmodule Beatgrid.Workers.ImportWorker do
  @moduledoc """
  Commits a reviewed folder/file import in the background: copies the chosen files
  into `_Inbox` and creates tracks with the reviewed (possibly edited) artist/title,
  broadcasting `{:import_progress, …}` so the Library screen shows live progress.

  Runs on the `:scan` queue (the FS-heavy queue, concurrency 2). `max_attempts: 1`
  — a partial copy shouldn't silently re-run; re-running would be safe anyway
  (already-copied files dedup-skip), but the user retries from `/jobs` instead.

  When `"resolve_soundcharts"` is set (opt-in checkbox), it chains the full
  Soundcharts enrich over the freshly-imported pending tracks via `EnrichWorker`
  (`scope: "pending"`) — the only quota-spending step, and only ever on this
  explicit opt-in.

  Any imported file also queues the duplicate search (`DedupWorker`).
  """
  # Unique per batch so a retried enqueue can't commit the same batch twice.
  use Oban.Worker, queue: :scan, max_attempts: 1, unique: [period: 60, keys: [:batch_id]]

  alias Beatgrid.Library
  alias Beatgrid.Workers.{DedupWorker, EnrichWorker}

  @spec enqueue([map()], Ecto.UUID.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(items, batch_id, opts \\ []) do
    %{
      "items" => items,
      "batch_id" => batch_id,
      "resolve_soundcharts" => Keyword.get(opts, :resolve_soundcharts, false)
    }
    |> new()
    |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"items" => items, "batch_id" => bid} = args}) do
    summary = Library.import_files(items, bid)

    if args["resolve_soundcharts"] && summary.imported > 0 do
      {:ok, _job} = EnrichWorker.enqueue("pending")
    end

    # New files may copy what the library already holds; the search only proposes
    # groups, and its `:default` queue waits while a set plays.
    if summary.imported > 0, do: {:ok, _job} = DedupWorker.enqueue()

    if summary.failed > 0 do
      files = Enum.map_join(summary.failures, ", ", & &1.file)

      {:error,
       Beatgrid.Error.new(
         :import_failed,
         "Falha ao importar #{files}. Confira os arquivos e tente novamente.",
         summary
       )}
    else
      {:ok, summary}
    end
  end
end
