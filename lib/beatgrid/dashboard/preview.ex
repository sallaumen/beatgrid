defmodule Beatgrid.Dashboard.Preview do
  @moduledoc """
  What a maintenance action will touch before it runs: its scope, what it keeps
  or rewrites, an estimated cost, how to undo it, and the tracks themselves with
  the ones left out and why. The same shape lists a gain batch or a gain
  situation, where `commit` is absent because there is nothing to run.
  """

  alias Beatgrid.{Analysis, Jobs, Loudness, Markers, Operations, VocalReview}
  alias Beatgrid.Library.{Marker, Tracks}

  alias Beatgrid.Workers.{
    AnalyzeWorker,
    GainApplyWorker,
    LoudnessWorker,
    MarkerAnalyzeWorker,
    VocalReviewWorker
  }

  @type row :: %{
          id: Ecto.UUID.t(),
          title: String.t(),
          artist: String.t() | nil,
          folder: String.t() | nil,
          cells: [String.t()],
          note: String.t() | nil,
          restore: Ecto.UUID.t() | nil
        }

  @type t :: %{
          action: String.t(),
          key: String.t() | nil,
          section: String.t(),
          title: String.t(),
          facts: [{String.t(), String.t()}],
          columns: [String.t()],
          rows: [row()],
          excluded: [row()],
          commit: %{event: String.t(), label: String.t(), tone: :normal | :caution} | nil
        }

  @situations %{
    "at_limit" => {:at_limit, "Ajustadas, no limite possível"},
    "stale" => {:stale, "Ajustadas para outro alvo"},
    "no_useful_gain" => {:no_useful_gain, "Sem ganho útil"}
  }

  @doc "Builds the preview for a maintenance action; `nil` for an unknown one."
  @spec build(String.t(), String.t() | nil) :: t() | nil
  def build(action, key \\ nil)

  def build("analyze_library", _key) do
    tracks = Analysis.pending()

    panel("analyze_library", "maintenance-analysis", "Analisar faltantes", tracks,
      facts: [
        {"Escopo", "#{faixas(length(tracks))} sem batidas detectadas"},
        {"Altera", "Grava BPM, tom e batidas. Os arquivos de áudio não mudam."},
        {"Custo", cost(AnalyzeWorker, length(tracks))},
        {"Desfazer", "Não precisa: uma nova análise substitui a anterior."}
      ],
      excluded: unplayable(),
      commit: commit("analyze_library", "Analisar", tracks)
    )
  end

  def build("map_markers", _key) do
    tracks = Tracks.list_by(ids: Markers.unmapped_ids())

    panel("map_markers", "maintenance-markers", "Mapear faltantes", tracks,
      facts: [
        {"Escopo", "#{faixas(length(tracks))} sem marcador automático"},
        {"Preserva", "Os marcadores manuais ficam como estão."},
        {"Custo", cost(MarkerAnalyzeWorker, length(tracks))},
        {"Desfazer", "Não há. Só cria automáticos onde hoje não existe nenhum."}
      ],
      columns: ["Automáticos", "Manuais"],
      cells: &marker_cells/1,
      commit: commit("map_markers", "Mapear", tracks)
    )
  end

  def build("remap_markers", _key) do
    tracks = Tracks.list_by(status: :present)
    counts = Enum.map(tracks, &marker_counts/1)
    auto = Enum.sum_by(counts, &elem(&1, 0))
    with_manual = Enum.count(counts, &(elem(&1, 1) > 0))

    panel("remap_markers", "maintenance-markers", "Remapear tudo", tracks,
      facts: [
        {"Escopo",
         "#{faixas(length(tracks))} · " <>
           if(auto == 1,
             do: "1 marcador automático será recalculado",
             else: "#{auto} marcadores automáticos serão recalculados"
           )},
        {"Preserva", "Marcadores manuais em #{faixas(with_manual)}"},
        {"Custo", cost(MarkerAnalyzeWorker, length(tracks))},
        {"Desfazer", "Não há. Os automáticos atuais são substituídos."}
      ],
      columns: ["Automáticos", "Manuais"],
      cells: &marker_cells/1,
      commit: commit("remap_markers", "Remapear", tracks, :caution)
    )
  end

  def build("transcribe_lyrics", _key) do
    tracks = Tracks.list_by(ids: VocalReview.pending_ids())

    panel("transcribe_lyrics", "maintenance-lyrics", "Transcrever faltantes", tracks,
      facts: [
        {"Escopo", "#{faixas(length(tracks))} sem letra do arquivo atual"},
        {"Altera", "Grava a letra com o tempo de cada verso. Nenhum marcador muda sozinho."},
        {"Custo", cost(VocalReviewWorker, length(tracks)) <> " Uma faixa por vez."},
        {"Desfazer", "Não precisa: uma nova transcrição substitui a anterior."}
      ],
      excluded: unplayable(),
      commit: commit("transcribe_lyrics", "Transcrever", tracks)
    )
  end

  def build("analyze_loudness", _key) do
    tracks = Loudness.pending()

    panel("analyze_loudness", "maintenance-loudness", "Medir loudness", tracks,
      facts: [
        {"Escopo", "#{faixas(length(tracks))} sem medição"},
        {"Altera", "Grava LUFS e pico real. Os arquivos de áudio não mudam."},
        {"Custo", cost(LoudnessWorker, length(tracks))},
        {"Desfazer", "Não precisa: uma nova medição substitui a anterior."}
      ],
      excluded: unplayable(),
      commit: commit("analyze_loudness", "Medir", tracks)
    )
  end

  def build("apply_gain", _key) do
    tracks = Loudness.gain_pending()
    target = Loudness.target_lufs()

    capped =
      for reading <- Loudness.tracks_in_situation(:no_useful_gain),
          target - reading.loudness_lufs >= Loudness.gain_tolerance_db(),
          do: row(reading, [], "pico no teto")

    panel("apply_gain", "maintenance-gain", "Aplicar ganho", tracks,
      facts: [
        {"Escopo", "#{faixas(length(tracks))} medidas, fora do alvo de #{lufs(target)} LUFS"},
        {"Altera",
         "Regrava o áudio de cada faixa. O original é copiado para _Backups/Gain antes."},
        {"Qualidade", Loudness.mp3_loss_warning() || "Ajuste sem perda nos MP3."},
        {"Custo", cost(GainApplyWorker, length(tracks))},
        {"Desfazer",
         "Por lote, em Lotes de ganho, enquanto o backup existir " <>
           "(#{Loudness.backup_keep_batches()} lote(s) por faixa)."}
      ],
      columns: ["Atual", "Ganho", "Previsto"],
      cells: fn track ->
        gain = Loudness.gain_db(track.loudness_lufs, track.true_peak_dbtp)
        [lufs(track.loudness_lufs), db(gain), lufs(track.loudness_lufs + gain)]
      end,
      excluded: capped ++ unplayable(),
      commit: commit("apply_gain", "Aplicar ganho em", tracks, :caution)
    )
  end

  def build("gain_batch", key) do
    with %{} = batch <- Enum.find(Operations.gain_batches(), &(&1.key == key)) do
      entries = Operations.gain_entries(batch.batch_ids)
      {restorable, others} = Enum.split_with(entries, &(&1.current? and &1.backup?))
      backups = Enum.count(entries, & &1.backup?)

      %{
        action: "gain_batch",
        key: key,
        section: "maintenance-gain",
        title: "Lote de ganho",
        facts: [
          {"Escopo", "#{faixas(length(entries))} neste lote"},
          {"Backups", "#{backups} de #{length(entries)} originais ainda no disco"},
          {"Desfazer", undo_fact(batch, restorable)}
        ],
        columns: ["Antes", "Ganho", "Depois", "Pico"],
        rows: Enum.map(restorable, &gain_row(&1, nil)),
        excluded: Enum.map(others, &gain_row(&1, left_out(&1))),
        commit: undo_commit(batch, restorable)
      }
    end
  end

  def build("gain_situation", key) when is_map_key(@situations, key) do
    {situation, title} = @situations[key]
    readings = Loudness.tracks_in_situation(situation)

    %{
      action: "gain_situation",
      key: key,
      section: "maintenance-loudness",
      title: title,
      facts: [{"Escopo", faixas(length(readings))}],
      columns: ["Atual", "Pico", "Ganho hoje"],
      rows:
        for reading <- readings do
          gain = Loudness.gain_db(reading.loudness_lufs, reading.true_peak_dbtp)
          row(reading, [lufs(reading.loudness_lufs), lufs(reading.true_peak_dbtp), db(gain)])
        end,
      excluded: [],
      commit: nil
    }
  end

  def build(_action, _key), do: nil

  defp panel(action, section, title, tracks, opts) do
    cells = Keyword.get(opts, :cells, fn _track -> [] end)

    %{
      action: action,
      key: nil,
      section: section,
      title: title,
      facts: Keyword.fetch!(opts, :facts),
      columns: Keyword.get(opts, :columns, []),
      rows: Enum.map(tracks, &row(&1, cells.(&1))),
      excluded: Keyword.get(opts, :excluded, []),
      commit: Keyword.fetch!(opts, :commit)
    }
  end

  defp commit(_event, _verb, [], _tone), do: nil

  defp commit(event, verb, tracks, tone),
    do: %{event: event, label: "#{verb} #{faixas(length(tracks))}", tone: tone}

  defp commit(event, verb, tracks), do: commit(event, verb, tracks, :normal)

  # A row of one-track batches has no single batch to undo: each track is restored on its own.
  defp undo_commit(%{batch_ids: [_single]}, [_ | _] = restorable) do
    %{
      event: "restore_gain_backup",
      label: "Desfazer lote (#{faixas(length(restorable))})",
      tone: :caution
    }
  end

  defp undo_commit(_batch, _restorable), do: nil

  defp undo_fact(_batch, []), do: "Nenhuma faixa deste lote pode ser restaurada."

  defp undo_fact(%{batch_ids: [_single]}, restorable),
    do: "Devolve o áudio original de #{faixas(length(restorable))} e mede o loudness de novo."

  defp undo_fact(_singles, _restorable),
    do: "Cada faixa foi ajustada em um lote próprio. Restaure uma a uma."

  defp gain_row(%{operation: op, gain_db: gain} = entry, note) do
    track = op.track
    known? = entry.current?

    cells = [
      lufs(known? && track.original_loudness_lufs),
      db(gain),
      lufs(known? && track.loudness_lufs),
      lufs(known? && track.true_peak_dbtp)
    ]

    track
    |> row(cells, note || off_target(entry))
    |> Map.put(:restore, if(entry.current? and entry.backup?, do: op.id))
  end

  defp left_out(%{operation: %{status: :undone}}), do: "já desfeito"
  defp left_out(%{current?: false}), do: "há um ajuste mais novo"
  defp left_out(%{backup?: false}), do: "backup removido"

  # The file reached the peak ceiling before the target, or was levelled for another target.
  defp off_target(%{current?: false}), do: nil

  defp off_target(%{operation: %{track: track}}) do
    gap = Loudness.target_lufs() - (track.loudness_lufs || Loudness.target_lufs())

    cond do
      abs(gap) < Loudness.gain_tolerance_db() -> nil
      Loudness.needs_gain?(track) -> "alvo anterior"
      true -> "parou no pico"
    end
  end

  defp unplayable do
    for track <- Tracks.list_by(status: :present, playable: false) do
      row(track, [], unplayable_reason(track.integrity_status))
    end
  end

  @doc "Why a present track's file cannot be used, in the DJ's words."
  @spec unplayable_reason(atom()) :: String.t()
  def unplayable_reason(:corrupt), do: "corrompido"
  def unplayable_reason(_missing), do: "arquivo ausente"

  @doc "The fields every track line shows, from a track or a slim reading of it."
  @spec row(map(), [String.t()], String.t() | nil) :: row()
  def row(track, cells \\ [], note \\ nil) do
    %{
      id: track.id,
      title: track.tag_title || Path.rootname(track.filename || Path.basename(track.rel_path)),
      artist: track.tag_artist,
      folder: track.genre_folder,
      cells: cells,
      note: note,
      restore: nil
    }
  end

  defp marker_cells(track) do
    {auto, manual} = marker_counts(track)
    [Integer.to_string(auto), Integer.to_string(manual)]
  end

  defp marker_counts(track) do
    auto = Enum.count(track.cue_points, &Marker.auto?/1)
    {auto, length(track.cue_points) - auto}
  end

  defp cost(_worker, 0), do: "Nada a fazer."

  defp cost(worker, count) do
    case Jobs.estimate_ms(worker, count) do
      nil ->
        "Sem histórico para estimar."

      ms ->
        "Cerca de #{duration(ms)}, pela média das últimas execuções."
    end
  end

  @doc "A duration in the two largest units that matter (`7 min 17 s`, `9 h 05 min`)."
  @spec duration(non_neg_integer()) :: String.t()
  def duration(ms) do
    seconds = div(ms, 1000)

    cond do
      seconds < 60 -> "#{max(seconds, 1)} s"
      seconds < 3600 -> "#{div(seconds, 60)} min #{rem(seconds, 60)} s"
      true -> "#{div(seconds, 3600)} h #{div(rem(seconds, 3600), 60)} min"
    end
  end

  defp faixas(1), do: "1 faixa"
  defp faixas(count), do: "#{count} faixas"

  defp lufs(value) when is_number(value),
    do: (value * 1.0) |> Float.round(1) |> to_string() |> String.replace(".", ",")

  defp lufs(_unknown), do: "—"

  defp db(gain) when is_number(gain) and gain > 0, do: "+" <> lufs(gain) <> " dB"
  defp db(gain) when is_number(gain), do: lufs(gain) <> " dB"
  defp db(_unknown), do: "—"
end
