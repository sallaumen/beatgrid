defmodule Beatgrid.Workers.MixWaveWorker do
  @moduledoc """
  Reads a long recording once on the quiet-mode-aware mixes queue. The trace
  belongs to the downloaded copy and is independent of track analysis.
  """
  use Oban.Worker,
    queue: :mixes,
    max_attempts: 2,
    unique: [period: :infinity, keys: [:mix_id], states: :incomplete]

  alias Beatgrid.Mixes
  alias Beatgrid.Mixes.Mix

  @waveform Application.compile_env!(:beatgrid, [Beatgrid.Audio.Waveform, :adapter])
  @step_ms 250
  @waiting Oban.Job.unique_states(:incomplete) -- [:executing]

  @spec enqueue(Mix.t(), :open | :download) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(%Mix{id: id}, source \\ :open) do
    # A waiting job picks up the latest copy. A reader already decoding an old
    # download cannot do that, so only a replacement may queue behind it.
    opts = if source == :download, do: [unique: [states: @waiting]], else: []
    %{mix_id: id} |> new(opts) |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"mix_id" => id}} = job) do
    case Mixes.get_mix(id) do
      nil -> {:cancel, :mix_not_found}
      %{audio_path: path, audio_deleted_at: nil} when is_binary(path) -> run(id, path, job)
      _ -> {:cancel, :no_audio}
    end
  end

  defp run(id, path, job) do
    with false <- Mixes.wave?(id),
         {:ok, source} <- Mixes.wave_source(path) do
      decode(id, path, source, job)
    else
      true -> :ok
      {:error, :no_audio} -> failed(id, {:cancel, :no_audio})
    end
  end

  defp decode(id, path, source, job) do
    with {:ok, levels} <- @waveform.trace(path, @step_ms),
         :ok <- Mixes.save_wave(id, path, levels, source) do
      Mixes.broadcast_completion(%{mix_id: id, stage: "wave_ready"})
    else
      {:error, :audio_changed} -> {:cancel, :audio_changed}
      {:error, _} = error -> retry(id, path, source, job, error)
    end
  end

  defp retry(id, path, source, job, error) do
    cond do
      Mixes.wave_source(path) != {:ok, source} -> {:cancel, :audio_changed}
      job.attempt >= job.max_attempts -> failed(id, error)
      true -> error
    end
  end

  defp failed(id, result) do
    Mixes.broadcast_completion(%{mix_id: id, stage: "wave_failed"})
    result
  end
end
