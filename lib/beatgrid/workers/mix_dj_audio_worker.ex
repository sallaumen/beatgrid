defmodule Beatgrid.Workers.MixDjAudioWorker do
  @moduledoc "Best-effort DJ boundaries from audio novelty peaks, by button or after a full analysis."
  use Oban.Worker,
    queue: :mixes,
    max_attempts: 3,
    unique: [
      period: 3600,
      keys: [:mix_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias Beatgrid.{Error, Mixes}
  alias Beatgrid.Mixes.MixQuery

  @segmenter Application.compile_env(
               :beatgrid,
               [Beatgrid.Audio.SetSegmenter, :adapter],
               Beatgrid.Audio.SetSegmenter.LibrosaCli
             )

  @spec enqueue(Beatgrid.Mixes.Mix.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(%Beatgrid.Mixes.Mix{id: id}), do: %{mix_id: id} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"mix_id" => mix_id}}) do
    case Mixes.get_mix(mix_id) do
      nil -> {:cancel, :mix_not_found}
      %{audio_path: nil} -> {:cancel, :no_audio}
      mix -> if_writable(mix)
    end
  end

  # `replace_dj_parts` refuses an :audio result over a manual division, so do not
  # run the audio pass for it. That later check still guards a division typed meanwhile.
  defp if_writable(mix) do
    if MixQuery.manual_dj_parts?(mix.id),
      do: {:cancel, :manual_present},
      else: run_detection(mix)
  end

  defp run_detection(mix) do
    with {:ok, candidates} <- @segmenter.dj_candidates(mix.audio_path) do
      parts = Enum.map(candidates, &%{start_ms: &1.start_ms, dj_name: nil})
      apply_parts(mix, parts)
    end
  end

  defp apply_parts(mix, []) do
    Mixes.broadcast_completion(%{mix_id: mix.id, stage: "dj_none"})

    {:cancel,
     Error.new(:no_dj_found, "O áudio não mostra troca de DJ. A divisão atual foi mantida.")}
  end

  defp apply_parts(mix, parts) do
    case Mixes.replace_dj_parts(mix, :audio, parts) do
      {:ok, _n} ->
        Mixes.broadcast(%{mix_id: mix.id, stage: "dj_audio", done: 1, total: 1})
        :ok

      {:error, :manual_present} ->
        {:cancel, :manual_present}

      {:error, %Error{code: :mix_not_found}} ->
        {:cancel, :mix_not_found}

      {:error, _reason} = error ->
        error
    end
  end
end
