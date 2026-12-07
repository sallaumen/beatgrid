defmodule BeatgridWeb.MaintenanceNavigation do
  @moduledoc "The bidirectional link between a maintenance operation and its task family."

  use BeatgridWeb, :verified_routes

  @worker_sections %{
    "AnalyzeWorker" => "maintenance-analysis",
    "MarkerAnalyzeWorker" => "maintenance-markers",
    "VocalReviewWorker" => "maintenance-lyrics",
    "LoudnessWorker" => "maintenance-loudness",
    "GainApplyWorker" => "maintenance-gain",
    "DbBackupWorker" => "maintenance-database",
    "EnrichWorker" => "maintenance-enrichment"
  }
  @section_workers Map.new(@worker_sections, fn {worker, section} -> {section, worker} end)

  @doc "The task history for a known operation or shared group; nil for other sections."
  @spec jobs_path(String.t()) :: String.t() | nil
  def jobs_path(section) do
    if worker = @section_workers[section], do: ~p"/jobs?worker=#{worker}"
  end

  @doc "The failed tasks of a known operation; nil for other sections."
  @spec failed_jobs_path(String.t()) :: String.t() | nil
  def failed_jobs_path(section) do
    if worker = @section_workers[section], do: ~p"/jobs?#{[state: "failed", worker: worker]}"
  end

  @doc "The precise maintenance anchor for a known worker; nil for other task families."
  @spec destination(String.t() | nil) :: {String.t(), String.t()} | nil
  def destination(worker) do
    if section = @worker_sections[worker], do: {~p"/manutencao" <> "##{section}", "Manutenção"}
  end
end
