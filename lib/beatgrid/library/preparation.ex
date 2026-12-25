defmodule Beatgrid.Library.Preparation do
  @moduledoc """
  Gets an imported recording ready to play: every import path calls `start/1`
  once and the steps then hand over to each other, one job at a time.

      integrity → loudness → gain (only outside tolerance) → BPM/key → lyrics → markers

  The order is the contract. A file that does not decode stops the chain before
  it costs anything else. The gain writer replaces the file's bytes, and the
  transcript is stored for the exact bytes it heard, so the gain goes first.
  Markers read the transcript (early exits and repeated-line cues), so they go
  last.

  Each step is the ordinary worker on its ordinary queue, carrying `prepare` in
  its args and a place ahead of the sweeps waiting there. These queues stay
  available during playback. The file is playable from the moment it lands, even
  while preparation is still running.
  A step that fails for good still hands over: a missing whisper model must not
  cost the track its markers. Only a file that is gone or broken ends the chain;
  Manutenção's sweeps pick up whatever a step left undone.
  """
  require Logger

  alias Beatgrid.Library.{Track, Tracks}
  alias Beatgrid.Loudness
  alias Beatgrid.Repo

  alias Beatgrid.Workers.{
    AnalyzeWorker,
    GainApplyWorker,
    IntegrityCheckWorker,
    LoudnessWorker,
    MarkerAnalyzeWorker,
    VocalReviewWorker
  }

  @type step :: :integrity | :loudness | :gain | :analysis | :lyrics | :markers

  # A whole-library sweep can hold a queue for hours; a song that just arrived cannot wait.
  @preparation_priority 0
  @sweep_priority 3

  # A plain job already waiting for the same track (a Manutenção sweep) takes the
  # flag and the place in the queue instead of swallowing the step. One already
  # executing keeps the flag in its row, where `advance/3` finds it.
  @adopt [
    available: [:args, :priority],
    scheduled: [:args, :priority],
    retryable: [:args, :priority],
    executing: [:args]
  ]

  @doc "Starts the preparation of a freshly imported track."
  @spec start(Track.t()) :: :ok | {:error, term()}
  def start(%Track{id: id}), do: enqueue(:integrity, id)

  @doc "Inserts a worker's job, as a preparation step when `opts[:prepare]` is set."
  @spec insert(module(), map(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def insert(worker, args, opts) do
    if opts[:prepare] do
      args
      |> Map.put(:prepare, true)
      |> worker.new(replace: @adopt, priority: @preparation_priority)
      |> Oban.insert()
    else
      args |> worker.new(priority: @sweep_priority) |> Oban.insert()
    end
  end

  @doc """
  Called by each step's worker with its `perform/1` result, which it returns
  untouched. Queues the next step once this one will not run again.
  """
  @spec advance(Oban.Job.t(), step(), result) :: result when result: term()
  def advance(%Oban.Job{args: %{"track_id" => id}} = job, step, result) do
    if settled?(job, result) and prepares?(job), do: continue(step, Tracks.get(id))
    result
  end

  def advance(_job, _step, result), do: result

  defp prepares?(%{args: %{"prepare" => true}}), do: true

  # The flag may have arrived while this job, started by a sweep, was running.
  defp prepares?(%{id: id}) when is_integer(id),
    do: match?(%{args: %{"prepare" => true}}, Repo.get(Oban.Job, id))

  defp prepares?(_job), do: false

  defp settled?(_job, {:snooze, _seconds}), do: false
  defp settled?(_job, {:cancel, :file_missing}), do: false
  defp settled?(%{attempt: attempt, max_attempts: max}, {:error, _reason}), do: attempt >= max
  defp settled?(_job, _done), do: true

  defp continue(step, %Track{status: :present, integrity_status: integrity} = track)
       when integrity in [:ok, :unchecked] do
    with next when next != nil <- next(step, track),
         {:error, reason} <- enqueue(next, track.id) do
      Logger.warning("Preparation of #{track.id} stopped before #{next}: #{inspect(reason)}")
    end

    :ok
  end

  defp continue(_step, _gone_or_broken), do: :ok

  defp next(:integrity, _track), do: :loudness
  # A file already within tolerance is never rewritten.
  defp next(:loudness, %Track{loudness_lufs: lufs, true_peak_dbtp: peak}) do
    if Loudness.needs_gain?(%{loudness_lufs: lufs, true_peak_dbtp: peak}),
      do: :gain,
      else: :analysis
  end

  defp next(:gain, _track), do: :analysis
  defp next(:analysis, _track), do: :lyrics
  defp next(:lyrics, _track), do: :markers
  defp next(:markers, _track), do: nil

  defp enqueue(step, id) do
    with {:ok, _job} <- enqueue_step(step, id), do: :ok
  end

  defp enqueue_step(:integrity, id), do: IntegrityCheckWorker.enqueue(id, prepare: true)
  defp enqueue_step(:loudness, id), do: LoudnessWorker.enqueue(id, prepare: true)
  # shortcut: one reversible gain batch per imported track, so "desfazer" in
  # Manutenção reverts imports one at a time; share an id when imports get a batch.
  defp enqueue_step(:gain, id), do: GainApplyWorker.enqueue(id, Uniq.UUID.uuid7(), prepare: true)
  defp enqueue_step(:analysis, id), do: AnalyzeWorker.enqueue(id, prepare: true)
  defp enqueue_step(:lyrics, id), do: VocalReviewWorker.enqueue(id, prepare: true)
  defp enqueue_step(:markers, id), do: MarkerAnalyzeWorker.enqueue(id, prepare: true)
end
