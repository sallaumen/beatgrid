defmodule Beatgrid.Events do
  @moduledoc """
  The PubSub contract: every topic, who broadcasts on it, and the exact message
  shapes it carries. Each context still OWNS its `subscribe/0` + `broadcast_*`
  helpers (call those, never `Phoenix.PubSub` directly) — this module is the one
  place to see the whole event map, so a payload change starts by updating the
  type here and following the compiler/greps to every consumer.

  | Topic             | Owner (subscribe/broadcast)       | Messages                                            | Consumed by                    |
  | ----------------- | --------------------------------- | --------------------------------------------------- | ------------------------------ |
  | `analysis:grid`   | `Beatgrid.Analysis`               | `beat_grid_ready()`                                 | Discotecagem                   |
  | `analysis:<id>`   | `Beatgrid.Analysis`               | `analysis_finished()`                                | Detalhe da faixa                |
  | `analysis`        | `Beatgrid.Analysis`               | `{:analysis_tick}`                                  | Manutenção, Repertório         |
  | `loudness`        | `Beatgrid.Loudness`               | `{:loudness_tick}`                                  | Manutenção                     |
  | `markers_progress` | `Beatgrid.Markers`               | `{:markers_tick}`                                   | Manutenção                     |
  | `jobs:settled`    | `Beatgrid.Jobs`                   | `job_settled()`                                     | Manutenção                     |
  | `backup`          | `Beatgrid.Backup`                 | `{:backup_tick}`                                    | Manutenção, Vistoria           |
  | `youtube`         | `Beatgrid.YouTube`                | `{:youtube_tick}`                                   | Manutenção, Importações                         |
  | `youtube:arrivals` | `Beatgrid.YouTube`              | `download_result()`                                 | Chegou agora                   |
  | `enrich`          | `Beatgrid.YouTube` (`_enrich`)    | `{:enrich_progress, enrich_progress()}`             | Manutenção, Detalhe da faixa, Repertório |
  | `classify`        | `Beatgrid.Organization` (`_classify`) | `{:classify_progress, classify_progress()}`      | Gêneros                        |
  | `reevaluate`      | `Beatgrid.Review`                 | `{:reevaluate_progress, reevaluate_progress()}`, `{:re_resolve_done, re_resolve_done()}`, `{:review_applied, batch_result()}`, `{:review_apply_failed, job_failure()}` | Revisão de sugestões |
  | `operations`      | `Beatgrid.Operations`             | `{:batch_undone, undo_result()}`, `{:batch_undo_failed, undo_failure()}` | Revisão de sugestões, Biblioteca, Manutenção |
  | `import`          | `Beatgrid.Library` (`_import`)    | `{:import_progress, import_progress()}`, `{:tracks_moved, move_result()}` | Importações, Biblioteca |
  | `mixes`           | `Beatgrid.Mixes`                  | `{:mix_progress, mix_progress()}`                   | Sets gravados (lista + estudo)   |
  | `rescue`          | `Beatgrid.Rescue`                 | `{:integrity_checked, track_id}`, `{:backups_restored, restore_result()}` | Resgate, Detalhe da faixa |
  | `dedup`           | `Beatgrid.Dedup`                  | `{:dedup_progress, dedup_progress()}`               | Duplicatas                     |
  | `recommendations` | `Beatgrid.Repertoire`             | `{:recommend_progress, recommend_progress()}`       | Repertório, Detalhe da faixa       |
  | `show:start`        | `Beatgrid.Playback`               | `:show_started`                                     | Studio vocal preview           |
  | `now_playing`     | `Beatgrid.Playback`               | `{:now_playing, now_playing()}`                     | Player + todas as telas        |
  | `track_ratings`   | `Beatgrid.Library.Tracks`         | `{:ratings_changed, rated_track_ids()}`             | Biblioteca, Detalhe da faixa   |
  | `markers`         | `Beatgrid.Playback` (`_markers`)  | `{:markers_changed, track_id}`                      | Player, Detalhe da faixa, Discotecagem |
  | `lyrics`          | `Beatgrid.Lyrics`                 | `{:lyrics_changed, track_id}`                       | Discotecagem, Manutenção       |
  | `group_sessions` | `Beatgrid.GroupSessions` | `{:group_sessions_changed, group_id}` | Saved queues in the planner and booth picker, Vistoria |
  | `groups`          | `Beatgrid.SetGroups` | `{:group_changed, group_id}` | Linked set planners and booth picker |
  | `sets:names`      | `Beatgrid.Sets` (`subscribe_names`) | `{:set_renamed, set_id}`, `{:set_list_changed, set_id}` | Set editor, booth and Vistoria pickers |
  | `sets:<id>`       | `Beatgrid.Sets` (`subscribe_set`) | `{:set_changed, set_id}`, `{:set_style_changed, set_id}` | Set editor (order and suggestions), booth (queue edits, deletion and namesake labels), Vistoria (an edit takes the verdict back) |
  """

  @typedoc "A job of this worker, by module name, finished, failed for good or was cancelled."
  @type job_settled :: {:job_settled, String.t()}

  @type download_failure ::
          :video_unavailable | :verification_required | :invalid_link | :exhausted
  @typedoc "The terminal result of one request, keyed by job for deduplication on reconnect."
  @type download_result ::
          {:track_arrived,
           %{
             job_id: pos_integer(),
             track_id: Ecto.UUID.t(),
             alone?: boolean(),
             reused?: boolean()
           }}
          | {:download_failed,
             %{
               job_id: pos_integer(),
               title: String.t(),
               code: download_failure(),
               alone?: boolean()
             }}

  @typedoc "A local analysis job reached a terminal state for this track."
  @type analysis_finished ::
          {:analysis_finished, Ecto.UUID.t(), pos_integer(), :done | :file_missing | :failed}

  @typedoc "Newly detected source tempo and beat positions in milliseconds."
  @type beat_grid_ready :: {:beat_grid_ready, Ecto.UUID.t(), number() | nil, [integer()]}

  @type show_started :: :show_started

  @typedoc "A track's stored lyrics were saved or one line was corrected. Consumers read the lines with `Lyrics.lines/1`."
  @type lyrics_changed :: {:lyrics_changed, Ecto.UUID.t()}

  @type group_changed :: {:group_changed, Ecto.UUID.t()}

  @typedoc "A saved performance was added or its queue was edited."
  @type group_sessions_changed :: {:group_sessions_changed, Ecto.UUID.t()}

  @typedoc "A committed set rename. Pickers read the current name from the catalog."
  @type set_renamed :: {:set_renamed, Ecto.UUID.t()}

  @typedoc "A set entered or left the catalog after a successful save."
  @type set_list_changed :: {:set_list_changed, Ecto.UUID.t()}

  @typedoc "Another process saved the target style used to rank suggestions for this set."
  @type set_style_changed :: {:set_style_changed, Ecto.UUID.t()}

  @typedoc "Tracks affected by one successful rating command. Consumers reload the persisted scores."
  @type rated_track_ids :: [Ecto.UUID.t()]

  @typedoc "Pointer to what is playing — never the track itself."
  @type now_playing :: %{track_id: Ecto.UUID.t() | nil, set_id: Ecto.UUID.t() | nil}

  @typedoc """
  Per-item progress of an enrich batch (scope: track | pending | rare). The rare
  scope's final tick also carries the classification counts
  (classified/suggested/auto_filed/agreed/errors) for the Painel summary.
  """
  @type enrich_progress :: %{
          :batch_id => Ecto.UUID.t(),
          :scope => String.t(),
          :id => Ecto.UUID.t() | nil,
          :status => :running | :refining | :finishing | :done,
          :done => non_neg_integer(),
          :total => non_neg_integer(),
          optional(:resolved) => non_neg_integer(),
          optional(:budget_exhausted) => boolean(),
          optional(:classified) => non_neg_integer(),
          optional(:suggested) => non_neg_integer(),
          optional(:auto_filed) => non_neg_integer(),
          optional(:agreed) => non_neg_integer(),
          optional(:errors) => non_neg_integer()
        }

  @typedoc """
  Progress of a genre-classification run over one scope: `folder` is the genre
  key being checked, or `nil` for the tracks with no folder yet. The final tick
  carries the run's counts; a run started from Gêneros never files on its own,
  so its `auto_filed` is always 0.
  """
  @type classify_progress :: %{
          :folder => String.t() | nil,
          :status => :running | :done,
          :done => non_neg_integer(),
          :total => non_neg_integer(),
          optional(:classified) => non_neg_integer(),
          optional(:suggested) => non_neg_integer(),
          optional(:auto_filed) => non_neg_integer(),
          optional(:agreed) => non_neg_integer(),
          optional(:errors) => non_neg_integer()
        }

  @typedoc "Chunked progress of an AI re-evaluation run (`updated` only on the final tick)."
  @type reevaluate_progress :: %{
          :batch_id => Ecto.UUID.t(),
          :status => :running | :done,
          :done => non_neg_integer(),
          :total => non_neg_integer(),
          optional(:updated) => non_neg_integer()
        }

  @typedoc "Completion of a single re-resolve (audit tab)."
  @type re_resolve_done :: %{
          suggestion_id: Ecto.UUID.t(),
          outcome: :resolved | :no_match | :budget_exhausted | :error
        }

  @typedoc "Result of applying a review batch to disk."
  @type batch_result :: %{
          batch_id: Ecto.UUID.t(),
          applied: non_neg_integer(),
          failed: non_neg_integer()
        }

  @typedoc """
  A background job gave up before it could report a result. The screen stops
  waiting; `reason` is for the log, the job itself stays in `/jobs`.
  """
  @type job_failure :: %{reason: String.t()}

  @typedoc "The undo of this batch gave up partway; some operations may already be reverted."
  @type undo_failure :: %{batch_id: Ecto.UUID.t(), reason: String.t()}

  @typedoc "Result of undoing an operations batch."
  @type undo_result :: %{
          batch_id: Ecto.UUID.t(),
          undone: non_neg_integer(),
          failed: non_neg_integer()
        }

  @typedoc "Result of Resgate's background restore of every damaged track with a backup."
  @type restore_result :: %{restored: non_neg_integer(), failed: non_neg_integer()}

  @typedoc "The initiating screen matches the Oban job before offering undo for its resulting batch."
  @type move_result :: %{
          job_id: pos_integer(),
          moved: non_neg_integer(),
          failed: non_neg_integer(),
          batch_id: Ecto.UUID.t()
        }

  @typedoc "Per-file progress of a background import commit."
  @type import_progress :: %{
          :batch_id => Ecto.UUID.t(),
          :status => :running | :done,
          :done => non_neg_integer(),
          :total => non_neg_integer(),
          :imported => non_neg_integer(),
          optional(:skipped) => non_neg_integer(),
          optional(:failed) => non_neg_integer(),
          optional(:failures) => [map()]
        }

  @typedoc """
  Stage ticks of an online-set pipeline (download/analyze/recognize/DJ
  detection). A `"dj_vision"` tick marks an OCR grid in progress.
  `"dj_vision_done"` means the image-derived DJ parts have been stored and
  can be read. `"dj_none"` means a detection ended without finding a DJ and
  kept the division. `"analysis_kept"` means an analysis changed nothing
  because the segments were edited after its request.
  `"cut_done"` carries the new library track's id and title.
  """
  @type mix_progress :: %{
          :mix_id => Ecto.UUID.t(),
          optional(:status) => atom(),
          optional(:stage) => String.t(),
          optional(:done) => non_neg_integer(),
          optional(:total) => non_neg_integer(),
          optional(:matched) => non_neg_integer(),
          optional(:no_match) => non_neg_integer(),
          optional(:error) => non_neg_integer(),
          optional(:track_id) => Ecto.UUID.t(),
          optional(:title) => String.t()
        }

  @typedoc "Progress of a duplicate-detection rebuild (`:failed` = the last attempt gave up)."
  @type dedup_progress :: %{
          :status => :running | :done | :failed,
          :batch_id => Ecto.UUID.t(),
          optional(:groups) => non_neg_integer()
        }

  @typedoc "Progress of an AI recommendation run (scope: folder | track)."
  @type recommend_progress :: %{
          batch_id: Ecto.UUID.t(),
          scope: String.t(),
          key: String.t() | Ecto.UUID.t(),
          status: :running | :done | :error,
          count: non_neg_integer()
        }
end
