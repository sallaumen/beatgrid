defmodule Beatgrid.Analysis do
  @moduledoc """
  Local audio analysis — runs the `Audio.Analyzer` port on a track's file and
  stores the detected BPM + Camelot alongside the Soundcharts metadata, as a free,
  offline second opinion (useful to spot suspect Soundcharts values). Use
  `analyze_track/1`; `mix beatgrid.analyze` backfills the whole library.
  """
  require Logger

  alias Beatgrid.Library
  alias Beatgrid.Library.{Track, Tracks}
  alias Beatgrid.Soundcharts.Camelot
  alias Beatgrid.Workers.AnalyzeWorker

  @adapter Application.compile_env(
             :beatgrid,
             [Beatgrid.Audio.Analyzer, :adapter],
             Beatgrid.Audio.LibrosaCli
           )

  @topic "analysis"

  @doc "Subscribe to live analysis progress ticks (broadcast per analyzed track)."
  @spec subscribe() :: :ok
  def subscribe, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, @topic)

  @doc "Broadcast a progress tick so subscribers refresh their counts."
  @spec broadcast_tick() :: :ok
  def broadcast_tick, do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, @topic, {:analysis_tick})

  @doc "Receive Beatgrid.Events.beat_grid_ready/0 as soon as analysis is stored."
  @spec subscribe_grids() :: :ok
  def subscribe_grids, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, "analysis:grid")

  @spec broadcast_grid(Beatgrid.Events.beat_grid_ready()) :: :ok
  defp broadcast_grid(event),
    do: Phoenix.PubSub.broadcast(Beatgrid.PubSub, "analysis:grid", event)

  @doc "Subscribe to the terminal results of jobs for one track."
  @spec subscribe_track(Ecto.UUID.t()) :: :ok | {:error, term()}
  def subscribe_track(id), do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, "analysis:#{id}")

  @spec unsubscribe_track(Ecto.UUID.t()) :: :ok
  def unsubscribe_track(id), do: Phoenix.PubSub.unsubscribe(Beatgrid.PubSub, "analysis:#{id}")

  @doc false
  def attach_job_results do
    :telemetry.attach_many(
      {__MODULE__, :job_results},
      [[:oban, :job, :stop], [:oban, :job, :exception]],
      &__MODULE__.handle_job_result/4,
      nil
    )
  end

  # Oban decides whether an error will retry. Only its final acknowledgement
  # releases the button, including when the worker raised on its last attempt.
  @doc false
  def handle_job_result(
        _event,
        _measurements,
        %{
          worker: worker,
          args: %{"track_id" => id},
          id: job_id,
          state: state,
          result: result
        },
        _config
      )
      when state in [:success, :cancelled, :discard] do
    if worker == Oban.Worker.to_string(AnalyzeWorker) do
      notify_track({:analysis_finished, id, job_id, job_outcome(state, result)})
    else
      :ok
    end
  end

  def handle_job_result(_event, _measurements, _metadata, _config), do: :ok

  defp job_outcome(:success, _result), do: :done
  defp job_outcome(:cancelled, {:cancel, :file_missing}), do: :file_missing
  defp job_outcome(_state, _result), do: :failed

  @spec notify_track(Beatgrid.Events.analysis_finished()) :: :ok
  defp notify_track({:analysis_finished, id, _, _} = message) do
    Phoenix.PubSub.broadcast(Beatgrid.PubSub, "analysis:#{id}", message)
  rescue
    # A callback that raises is permanently detached by telemetry.
    error in [ArgumentError, MatchError] ->
      Logger.warning("Analysis notification unavailable: #{Exception.message(error)}")
  end

  # A track counts as analysed once its beats were tracked. One analysed before the beats were
  # stored is pending again: its tempo was librosa's rounded lag step, up to 3% off the band.
  @doc "Analyzed-vs-total counts over present tracks with a readable file (for the progress bar)."
  @spec progress() :: %{analyzed: non_neg_integer(), total: non_neg_integer()}
  def progress do
    %{
      analyzed: Tracks.count(status: :present, playable: true, beats_tracked: true),
      total: Tracks.count(status: :present, playable: true)
    }
  end

  @doc "Present tracks with a readable file that were not yet analysed with their beats."
  @spec pending() :: [Track.t()]
  def pending, do: Tracks.list_by(status: :present, playable: true, beats_tracked: false)

  @doc "Enqueues a background analysis job for every present track not yet analysed with its beats."
  @spec enqueue_pending() :: {:ok, non_neg_integer()}
  def enqueue_pending do
    pending()
    |> Enum.map(& &1.id)
    |> enqueue_tracks()
  end

  @doc "Enqueues BPM and key analysis for the given tracks, analysed before or not."
  @spec enqueue_tracks([Ecto.UUID.t()]) :: {:ok, non_neg_integer()}
  def enqueue_tracks(ids) when is_list(ids) do
    count =
      Enum.reduce(ids, 0, fn id, acc ->
        case AnalyzeWorker.enqueue(id) do
          {:ok, %Oban.Job{conflict?: false}} -> acc + 1
          _conflict_or_error -> acc
        end
      end)

    {:ok, count}
  end

  @spec analyze_track(Track.t()) :: {:ok, Track.t()} | {:error, term()}
  def analyze_track(%Track{} = track) do
    with {:ok, %{bpm: bpm, key: key, mode: mode} = result} <-
           @adapter.analyze(abs_path(track)),
         {:ok, updated} <-
           Tracks.update_reading(track, %{
             bpm_detected: bpm,
             camelot_detected: Camelot.from_key(key, mode),
             beat_times_ms: Map.get(result, :beats, []),
             analyzed_at: DateTime.truncate(DateTime.utc_now(), :second)
           }) do
      broadcast_tick()

      broadcast_grid(
        {:beat_grid_ready, updated.id, updated.bpm_detected, updated.beat_times_ms || []}
      )

      {:ok, updated}
    end
  end

  defp abs_path(track), do: Path.join(Library.library_root(), track.rel_path)
end
