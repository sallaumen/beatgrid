defmodule Beatgrid.YouTube.DownloadRecommendations do
  @moduledoc "Keeps recommendations attached to a shared download through successful ingestion."
  import Ecto.Query

  alias Beatgrid.{Repertoire, Repo}
  alias Oban.Job

  @doc "Register a recommendation when Oban reuses another request's job."
  @spec follow(Job.t(), Ecto.UUID.t() | nil) :: {:ok, Job.t()} | {:error, term()}
  def follow(%Job{conflict?: true} = job, id) when is_binary(id) do
    with {:ok, _} <- Repo.transact(fn -> register(Repo.one!(locked_job(job)), id) end) do
      {:ok, job}
    end
  end

  def follow(job, _id), do: {:ok, job}

  defp register(job, id) do
    if job.meta["ingested"] || job.state == "completed" do
      {:ok, Repertoire.mark_recommendations_imported([id])}
    else
      followers = Enum.uniq([id | Map.get(job.meta, "recommendation_ids", [])])
      put_meta(job, "recommendation_ids", followers)
    end
  end

  @doc "Record successful ingestion before Oban acknowledges the job, including any late followers."
  @spec complete(Job.t()) :: {:ok, :ok} | {:error, term()}
  def complete(%Job{} = job) do
    Repo.transact(fn ->
      stored = job.id && Repo.one(locked_job(job))

      with {:ok, followers} <- record_ingest(stored) do
        ids = List.wrap(job.args["recommendation_id"]) ++ followers
        {:ok, Repertoire.mark_recommendations_imported(ids)}
      end
    end)
  end

  # Inline jobs have no persisted row for followers to share.
  defp record_ingest(nil), do: {:ok, []}

  defp record_ingest(job) do
    with {:ok, _} <- put_meta(job, "ingested", true) do
      {:ok, Map.get(job.meta, "recommendation_ids", [])}
    end
  end

  defp locked_job(job) do
    from(j in Job, where: j.id == ^job.id and j.worker == ^job.worker, lock: "FOR UPDATE")
  end

  defp put_meta(job, key, value) do
    job |> Ecto.Changeset.change(meta: Map.put(job.meta, key, value)) |> Repo.update()
  end
end
