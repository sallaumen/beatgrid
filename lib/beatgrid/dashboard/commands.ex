defmodule Beatgrid.Dashboard.Commands do
  @moduledoc """
  The dashboard's command side: each `run/2` clause dispatches one panel action
  (enqueue a batch, restore a backup, update a recommendation) and returns either
  assign patches or a flash tuple. Reads that feed the panel live in
  `Beatgrid.Dashboard.ReadModel`.
  """

  alias Beatgrid.{
    Analysis,
    Integrations,
    Jobs,
    Loudness,
    Markers,
    Operations,
    Repertoire,
    VocalReview,
    YouTube
  }

  alias Beatgrid.Dashboard.ReadModel
  alias Beatgrid.Workers.{DbBackupWorker, EnrichWorker, RecommendWorker, UndoBatchWorker}

  @doc "Runs a dashboard command and returns either assign patches or a flash tuple."
  @spec run(term(), keyword()) :: {:ok, map()} | {:flash, atom(), String.t()}
  def run(command, opts \\ [])

  def run(:analyze_library, _opts) do
    {:ok, count} = Analysis.enqueue_pending()
    progress = Analysis.progress()

    note =
      cond do
        count > 0 -> "#{count} faixa(s) enfileirada(s) — analisando em segundo plano…"
        progress.analyzed < progress.total -> "As faixas sem análise já estão na fila."
        true -> "Todas as faixas já foram analisadas."
      end

    {:ok, with_run(%{analysis: progress, analysis_note: note}, :run_analysis)}
  end

  def run(:map_markers, _opts) do
    {:ok, count} = Markers.enqueue_unmapped()
    patch = markers_patch()

    note =
      cond do
        count > 0 ->
          "Mapeando marcadores de #{count} faixa(s) em segundo plano. Acompanhe na fila de tarefas."

        patch.markers_unmapped > 0 ->
          "As faixas sem marcadores já estão na fila."

        true ->
          "Tudo já mapeado — nenhuma faixa sem marcadores."
      end

    {:ok, Map.put(patch, :markers_note, note)}
  end

  def run(:transcribe_lyrics, _opts) do
    note =
      case VocalReview.enqueue_pending() do
        {:ok, 0} ->
          "Todas as faixas já têm letra transcrita."

        {:ok, count} ->
          "#{count} faixa(s) na fila de letras — transcrevendo uma por vez, pausa quando algo toca."

        {:error, error} ->
          error.message
      end

    {:ok, with_run(%{lyrics: VocalReview.progress(), lyrics_note: note}, :run_lyrics)}
  end

  def run(:db_backup, _opts) do
    note =
      case DbBackupWorker.enqueue() do
        {:ok, %Oban.Job{conflict?: true}} ->
          "Já teve backup na última hora — o arquivo está em _Backups/DB."

        {:ok, _job} ->
          "Backup em andamento. A data será atualizada quando terminar."

        {:error, _reason} ->
          "Não consegui enfileirar o backup. Consulte a fila de tarefas."
      end

    {:ok, %{backup_note: note}}
  end

  def run(:remap_markers, _opts) do
    {:ok, count} = Markers.enqueue_all()

    note =
      if count > 0,
        do: "Remapeando #{count} faixa(s). Acompanhe na fila de tarefas.",
        else: "Nenhuma faixa nova entrou na fila de remapeamento."

    {:ok, Map.put(markers_patch(), :markers_note, note)}
  end

  def run(:analyze_loudness, _opts) do
    {:ok, count} = Loudness.enqueue_pending()
    progress = Loudness.progress()

    note =
      cond do
        count > 0 -> "#{count} faixa(s) na fila — medindo loudness em segundo plano…"
        progress.measured < progress.total -> "As faixas sem medição já estão na fila."
        true -> "O loudness de todas as faixas já foi medido."
      end

    {:ok, with_run(%{loudness: progress, loudness_note: note}, :run_loudness)}
  end

  def run(:apply_gain, _opts) do
    {:ok, count, _batch_id} = Loudness.enqueue_apply_pending()
    pending = Loudness.gain_pending_count()

    note =
      cond do
        count > 0 -> "#{count} faixa(s) na fila para ajuste de ganho."
        pending > 0 -> "As faixas já estão na fila para ajuste de ganho."
        true -> "Nenhuma faixa precisa de ajuste de ganho."
      end

    {:ok, Map.put(ReadModel.volume_patch(), :gain_note, note)}
  end

  # One file copy and one measure, like the track page's own restore.
  def run({:restore_gain_operation, operation_id}, _opts) do
    note =
      with [operation] <- Operations.list_by(ids: [operation_id], kind: :gain),
           :undone <- Operations.undo_operation(operation) do
        "Áudio original restaurado em 1 faixa."
      else
        _not_restored -> "Não foi possível restaurar o original desta faixa."
      end

    {:ok, Map.put(ReadModel.volume_patch(), :gain_note, note)}
  end

  def run({:cancel_waiting, run_key}, _opts) do
    case ReadModel.run_worker(run_key) do
      {key, worker} ->
        count = Jobs.cancel_waiting(worker)
        {_key, run} = ReadModel.run_patch(key)

        {:ok,
         %{key => run, cancel_note(key) => "#{count} tarefa(s) cancelada(s) antes de começar."}}

      nil ->
        {:flash, :error, "Operação desconhecida."}
    end
  end

  def run({:restore_gain_backup, nil}, _opts),
    do: {:ok, %{gain_note: "Nenhum ajuste de ganho disponível para desfazer."}}

  # One file copy + one ffmpeg measure per track: that runs in the worker, and
  # the screen hears the result through `{:batch_undone, _}`.
  def run({:restore_gain_backup, batch_id}, _opts) do
    case UndoBatchWorker.enqueue(batch_id) do
      {:ok, %Oban.Job{conflict?: true}} ->
        {:ok,
         %{
           pending_gain_undo: batch_id,
           gain_note: "A restauração deste lote já está em andamento."
         }}

      {:ok, _job} ->
        {:ok,
         %{
           pending_gain_undo: batch_id,
           gain_note:
             "Restaurando os originais em segundo plano. O resultado aparece aqui quando terminar."
         }}

      {:error, _reason} ->
        {:ok, %{gain_note: "Não consegui enfileirar a restauração. Consulte a fila de tarefas."}}
    end
  end

  def run({:download_youtube, urls}, _opts) do
    {:ok, count} = YouTube.enqueue(urls)

    note =
      if count > 0,
        do: "#{count} na fila — baixando em segundo plano. Acompanhe em Jobs.",
        else: "Cole ao menos uma URL do YouTube."

    {:ok, %{youtube_note: note}}
  end

  def run(:enrich_youtube, _opts) do
    if Integrations.configured?(:soundcharts) do
      enqueue_enrich("pending")
    else
      {:flash, :error, "Configure SOUNDCHARTS_APP_ID + SOUNDCHARTS_API_KEY no .env."}
    end
  end

  def run(:enrich_rare, _opts), do: enqueue_enrich("rare")

  def run({:fetch_gaps, folder}, _opts) do
    {:ok, _job} = RecommendWorker.enqueue_for_folder(folder)

    {:ok, %{recommending?: true}}
  end

  def run({:download_recommendation, id}, opts) do
    folder = Keyword.fetch!(opts, :folder)
    current_note = Keyword.get(opts, :current_note)

    note =
      case Repertoire.get_recommendation(id) do
        nil ->
          current_note

        rec ->
          YouTube.enqueue("ytsearch1:" <> (rec.youtube_query || ""))
          Repertoire.set_recommendation_status(rec, :imported)
          "#{rec.artist} — #{rec.song}: na fila. Consulte a fila de tarefas."
      end

    {:ok, Map.put(ReadModel.gaps(folder), :youtube_note, note)}
  end

  def run({:dismiss_recommendation, id}, opts) do
    folder = Keyword.fetch!(opts, :folder)

    case Repertoire.get_recommendation(id) do
      nil -> :ok
      rec -> Repertoire.set_recommendation_status(rec, :dismissed)
    end

    {:ok, ReadModel.gaps(folder)}
  end

  defp markers_patch, do: ReadModel.markers_patch()

  defp with_run(patch, key) do
    {key, run} = ReadModel.run_patch(key)
    Map.put(patch, key, run)
  end

  defp cancel_note(:run_analysis), do: :analysis_note
  defp cancel_note(:run_markers), do: :markers_note
  defp cancel_note(:run_lyrics), do: :lyrics_note
  defp cancel_note(:run_loudness), do: :loudness_note
  defp cancel_note(:run_gain), do: :gain_note

  defp enqueue_enrich(scope) do
    case EnrichWorker.enqueue(scope) do
      {:ok, %Oban.Job{conflict?: true}} ->
        {:ok, %{youtube_note: enrich_conflict_note(scope)}}

      {:ok, _job} ->
        {:ok, enrich_queued_patch(scope)}

      {:error, _reason} ->
        {:ok, %{youtube_note: enrich_error_note(scope)}}
    end
  end

  defp enrich_queued_patch("rare"), do: %{enrich_rare: %{status: :queued}, youtube_note: nil}
  defp enrich_queued_patch(_pending), do: %{enrich: %{status: :queued}, youtube_note: nil}

  defp enrich_conflict_note("rare"),
    do: "Já existe um enriquecimento de raras em andamento. Consulte a fila de tarefas."

  defp enrich_conflict_note(_pending),
    do: "Já existe um enriquecimento em andamento. Consulte a fila de tarefas."

  defp enrich_error_note("rare"), do: "Não foi possível iniciar o enriquecimento das raras."
  defp enrich_error_note(_pending), do: "Não foi possível iniciar o enriquecimento."
end
