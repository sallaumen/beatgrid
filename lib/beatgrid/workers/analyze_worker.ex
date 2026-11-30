defmodule Beatgrid.Workers.AnalyzeWorker do
  @moduledoc """
  Runs local audio analysis (BPM + key) for one track in the background, then
  broadcasts a progress tick. Queued on `:analysis` (small local_limit — librosa
  is CPU-heavy), unique per track so a track isn't queued twice.
  """
  use Oban.Worker,
    queue: :analysis,
    max_attempts: 2,
    unique: [period: 300, keys: [:track_id]]

  alias Beatgrid.Analysis
  alias Beatgrid.Library.Tracks

  @spec enqueue(Ecto.UUID.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(track_id), do: %{track_id: track_id} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"track_id" => track_id}}) do
    case Tracks.get(track_id) do
      nil ->
        {:cancel, :track_not_found}

      track ->
        case Analysis.analyze_track(track) do
          {:error, :playback_active} ->
            {:snooze, 10}

          result ->
            Analysis.broadcast_tick()
            with {:ok, _track} <- result, do: :ok
        end
    end
  end
end
