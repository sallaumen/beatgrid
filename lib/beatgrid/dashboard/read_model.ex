defmodule Beatgrid.Dashboard.ReadModel do
  @moduledoc """
  Repertoire and maintenance snapshots, recommendation gaps, and updates
  from PubSub progress events.
  """

  alias Beatgrid.{
    Analysis,
    Backup,
    Jobs,
    Loudness,
    Lyrics,
    Markers,
    Operations,
    Repertoire,
    VocalReview,
    YouTube
  }

  alias Beatgrid.Dashboard.Preview
  alias Beatgrid.Library.{GenreFolders, Health, Tracks}

  alias Beatgrid.Workers.{
    AnalyzeWorker,
    GainApplyWorker,
    LoudnessWorker,
    MarkerAnalyzeWorker,
    VocalReviewWorker
  }

  # The maintenance operations whose progress is read from their worker's jobs.
  @run_workers %{
    run_analysis: AnalyzeWorker,
    run_markers: MarkerAnalyzeWorker,
    run_lyrics: VocalReviewWorker,
    run_loudness: LoudnessWorker,
    run_gain: GainApplyWorker
  }

  @doc "Subscribes the repertoire to tempo, recommendation and enrichment updates."
  @spec subscribe() :: :ok
  def subscribe do
    Analysis.subscribe()
    Repertoire.subscribe()
    YouTube.subscribe_enrich()
  end

  @doc "Subscribes the caller to library maintenance progress."
  @spec subscribe_maintenance() :: :ok
  def subscribe_maintenance do
    Jobs.subscribe_settled()
    Analysis.subscribe()
    Backup.subscribe()
    Loudness.subscribe()
    Markers.subscribe()
    YouTube.subscribe()
    YouTube.subscribe_enrich()
    Lyrics.subscribe()
    Operations.subscribe()
    :ok
  end

  @doc "Returns the repertoire overview and recommendation gaps."
  @spec snapshot(String.t() | nil) :: map()
  def snapshot(selected_folder \\ nil) do
    folders = GenreFolders.list()
    gaps_folder = selected_folder || folders |> List.first() |> then(&(&1 && &1.key))

    collection_stats()
    |> Map.merge(%{page_title: "Repertório", folders: folders})
    |> Map.merge(gaps(gaps_folder))
  end

  @doc "Headline counts and distributions for the current collection."
  @spec collection_stats() :: map()
  def collection_stats do
    %{
      overview: Repertoire.overview(),
      attention: attention(),
      genres: Repertoire.genre_distribution() |> Enum.sort_by(fn {_key, count} -> -count end),
      artists: Repertoire.top_artists(10),
      decades: Repertoire.decade_distribution() |> Enum.sort()
    }
    |> Map.merge(tempo())
  end

  @doc """
  What is waiting for the DJ: the present library's `Health.counts/0` plus the
  quarantined tracks and the present ones without a genre folder.
  """
  @spec attention() :: %{
          health: %{Health.problem() => non_neg_integer()},
          quarantined: non_neg_integer(),
          unfiled: non_neg_integer()
        }
  def attention do
    %{
      health: Health.counts(),
      quarantined: Tracks.count(status: :quarantined),
      unfiled: Tracks.count(status: :present, genre_folder: nil)
    }
  end

  @doc "The effective tempo of the repertoire: overall in ascending order, and per folder."
  @spec tempo() :: %{
          bpm: [{integer(), non_neg_integer()}],
          tempo_map: %{{String.t(), integer()} => pos_integer()}
        }
  def tempo do
    %{bpm: Repertoire.bpm_histogram() |> Enum.sort(), tempo_map: Repertoire.tempo_map()}
  end

  @doc "Returns the library maintenance snapshot."
  @spec maintenance_snapshot() :: map()
  def maintenance_snapshot do
    backups = Backup.list()

    %{
      page_title: "Manutenção",
      analysis: Analysis.progress(),
      analysis_note: nil,
      loudness: Loudness.progress(),
      gain_note: nil,
      pending_gain_undo: nil,
      loudness_note: nil,
      markers_note: nil,
      lyrics: VocalReview.progress(),
      lyrics_note: nil,
      backup: List.first(backups),
      backups: backups,
      backup_keep: Backup.keep(),
      backup_note: nil,
      youtube_pending: YouTube.pending_count(),
      youtube_note: nil,
      enrich: nil,
      rare_pending: YouTube.rare_unfiled_count(),
      enrich_rare: nil,
      preview: nil,
      preview_query: "",
      unplayable:
        for track <- Tracks.list_by(status: :present, playable: false) do
          track
          |> Preview.row([], Preview.unplayable_reason(track.integrity_status))
          |> Map.put(:rel_path, track.rel_path)
        end
    }
    |> Map.merge(markers_patch())
    |> Map.merge(volume_patch())
    |> Map.merge(Map.new(@run_workers, fn {key, _worker} -> run_patch(key) end))
  end

  @doc "The job-table run of one maintenance operation."
  @spec run_patch(atom()) :: {atom(), map() | nil}
  def run_patch(key) do
    {key, Jobs.run(Map.fetch!(@run_workers, key))}
  end

  @doc "The worker behind a run assign, for the commands that act on its jobs."
  @spec run_worker(String.t()) :: {atom(), module()} | nil
  def run_worker(name), do: Enum.find(@run_workers, fn {key, _worker} -> "#{key}" == name end)

  @doc "Everything the Volume group shows: coverage, eligible tracks, distribution and batches."
  @spec volume_patch() :: map()
  def volume_patch do
    Map.new([run_patch(:run_loudness), run_patch(:run_gain)])
    |> Map.merge(%{
      loudness: Loudness.progress(),
      gain_pending: Loudness.gain_pending_count(),
      volume: Loudness.overview(),
      gain_batches: Operations.gain_batches()
    })
  end

  @doc "Returns the selected folder's recommendation gaps plus per-folder counts."
  @spec gaps(String.t() | nil) :: map()
  def gaps(folder) do
    gaps = Repertoire.list_recommendations(source: :gaps, statuses: [:new, :imported])

    %{
      gaps_folder: folder,
      recommending?: Jobs.folder_recommendation_pending?(folder),
      gap_counts: Enum.frequencies_by(gaps, & &1.genre_folder),
      recs: Enum.filter(gaps, &(&1.genre_folder == folder))
    }
  end

  @doc """
  The Painel's marker fields from one read of the present tracks: the unmapped
  count is what the progress leaves.
  """
  @spec markers_patch() :: map()
  def markers_patch do
    %{mapped: mapped, total: total} = progress = Markers.progress()

    Map.new([run_patch(:run_markers)])
    |> Map.merge(%{
      markers: progress,
      marker_coverage: Tracks.marker_coverage(),
      markers_unmapped: total - mapped
    })
  end

  @doc "Returns assign patches for PubSub progress events consumed by the dashboard."
  @spec refresh(term()) :: {:ok, map()} | :ignore
  def refresh(:analysis_tick),
    do: {:ok, Map.new([run_patch(:run_analysis), {:analysis, Analysis.progress()}])}

  def refresh({:job_settled, worker}) do
    case Enum.find(@run_workers, fn {_key, module} -> Oban.Worker.to_string(module) == worker end) do
      {key, _module} -> {:ok, Map.new([run_patch(key)])}
      nil -> :ignore
    end
  end

  def refresh(:backup_tick) do
    backups = Backup.list()
    {:ok, %{backup: List.first(backups), backups: backups, backup_note: nil}}
  end

  def refresh(:markers_tick), do: {:ok, markers_patch()}

  def refresh(:loudness_tick), do: {:ok, volume_patch()}

  def refresh({:batch_undone, %{undone: undone, failed: failed}}) do
    note =
      if failed == 0,
        do: "Áudio original restaurado em #{undone} faixa(s).",
        else: "Áudio original restaurado em #{undone} faixa(s). Falha em #{failed}."

    {:ok, Map.put(volume_patch(), :gain_note, note)}
  end

  def refresh({:batch_undo_failed, _failure}) do
    {:ok,
     Map.put(
       volume_patch(),
       :gain_note,
       "A restauração parou antes de terminar. Veja a fila de tarefas e tente de novo."
     )}
  end

  def refresh({:lyrics_changed, _track_id}),
    do: {:ok, Map.new([run_patch(:run_lyrics), {:lyrics, VocalReview.progress()}])}

  def refresh(:youtube_tick), do: {:ok, %{youtube_pending: YouTube.pending_count()}}

  def refresh({:enrich_progress, %{scope: "rare", status: :done} = payload}) do
    {:ok,
     %{
       enrich_rare: payload,
       rare_pending: YouTube.rare_unfiled_count(),
       youtube_pending: YouTube.pending_count(),
       youtube_note: rare_summary(payload)
     }}
  end

  def refresh({:enrich_progress, %{scope: "rare"} = payload}),
    do: {:ok, %{enrich_rare: payload}}

  def refresh({:enrich_progress, %{scope: "pending", status: :done} = payload}) do
    {:ok,
     %{
       enrich: payload,
       youtube_note: enrich_summary(payload),
       youtube_pending: YouTube.pending_count()
     }}
  end

  def refresh({:enrich_progress, %{scope: "pending"} = payload}),
    do: {:ok, %{enrich: payload}}

  def refresh({:enrich_progress, _payload}), do: :ignore

  @doc "Text shown after a rare-enrichment run finishes — what the AI actually did."
  @spec rare_summary(map()) :: String.t() | nil
  def rare_summary(%{classified: c} = payload) when is_integer(c) do
    base =
      "Raras: #{c} classificada(s) — #{payload[:auto_filed] || 0} auto-arquivada(s), " <>
        "#{(payload[:suggested] || 0) - (payload[:auto_filed] || 0)} na Revisão, " <>
        "#{payload[:agreed] || 0} já estavam certas."

    case payload[:errors] || 0 do
      0 -> base
      n -> base <> " #{n} falharam na IA — rode de novo (as prontas são puladas)."
    end
  end

  def rare_summary(_payload), do: nil

  @doc "Text shown after a pending enrichment batch finishes."
  @spec enrich_summary(map()) :: String.t()
  def enrich_summary(%{total: 0}), do: "Nada pendente para enriquecer."

  def enrich_summary(%{done: 0, budget_exhausted: true}),
    do: "Cota do Soundcharts esgotada em todas as contas."

  def enrich_summary(%{done: 0}),
    do: "Nada enriquecido — verifique a conta do Soundcharts (veja os logs)."

  def enrich_summary(%{done: count, resolved: resolved} = payload) do
    base = "#{count} enriquecida(s) (#{resolved} com match)"
    if payload[:budget_exhausted], do: base <> " — cota esgotada.", else: base <> "."
  end
end
