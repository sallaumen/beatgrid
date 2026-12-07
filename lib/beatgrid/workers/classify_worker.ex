defmodule Beatgrid.Workers.ClassifyWorker do
  @moduledoc """
  Classifies one scope of the library with the AI, from an explicit click on
  Gêneros: the tracks with no folder yet (`folder: nil`) or the tracks already
  filed in one folder. It only proposes. Every verdict that disagrees with where
  the track sits becomes a pending suggestion for the Revisão, whatever its
  confidence, so nothing moves on disk without the DJ's approval.

  `max_attempts: 1`: each batch spends the `claude` CLI, so a retry would pay
  again for the batches that already answered. A failed batch is counted in
  `errors` and its tracks stay candidates for the next click.
  """
  use Oban.Worker,
    queue: :ai,
    max_attempts: 1,
    unique: [
      period: 3600,
      keys: [:folder],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias Beatgrid.Library.GenreFolders
  alias Beatgrid.Organization
  alias Beatgrid.Organization.ClassificationAI

  @doc "Enqueues a run for one folder key, or for the unfiled tracks when `nil`."
  @spec enqueue(String.t() | nil) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(folder) when is_binary(folder) or is_nil(folder),
    do: %{folder: folder} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"folder" => folder}}) do
    if is_nil(folder) or GenreFolders.get_by_key(folder) do
      run(folder)
    else
      {:cancel, :unknown_genre_folder}
    end
  end

  defp run(folder) do
    tracks = ClassificationAI.candidates(folder)
    total = length(tracks)

    tick =
      &Organization.broadcast_classify(%{
        folder: folder,
        status: :running,
        done: &1,
        total: total
      })

    tick.(0)

    result =
      ClassificationAI.reclassify(
        tracks: tracks,
        auto_file: false,
        on_progress: fn done, _total -> tick.(done) end
      )

    Organization.broadcast_classify(
      Map.merge(result, %{folder: folder, status: :done, done: total, total: total})
    )

    :ok
  end
end
