# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :beatgrid,
  ecto_repos: [Beatgrid.Repo],
  generators: [timestamp_type: :utc_datetime]

# Repo-wide Ecto defaults: UTC timestamps everywhere + advisory migration lock.
config :beatgrid, Beatgrid.Repo,
  migration_timestamps: [type: :utc_datetime],
  migration_lock: :pg_advisory_lock

# Default library root — the on-disk source of truth. Overridden by LIBRARY_ROOT
# in runtime.exs (and per-test via `setup :isolate_library_root`).
config :beatgrid, :library_root, Path.expand("~/Music/DJ")

# Background jobs (Oban). Concurrency is per-queue; parallelize the local/IO work
# so downloads + analysis finish faster, but keep `soundcharts` serialized (1):
# it hits an external, quota-limited API and its budget guard reads-then-acts, so
# concurrent jobs would race the quota and risk rate-limiting.
#   youtube  2 — yt-dlp downloads/expands; kept low because YouTube returns 429
#                (rate limit) when we pull too many at once
#   analysis 5 — librosa BPM/key (own queue, separate from loudness so the two
#                backfills run in parallel instead of fighting for slots)
#   loudness 5 — ffmpeg loudnorm (LUFS); each proc is pinned to 1 thread, so 5+5
#                CPU-bound procs map cleanly onto the 12 cores with headroom
#   ai       3 — claude CLI (heavy per call; modest parallelism)
#   scan     3 — filesystem scan and bulk import (IO-bound)
#   imports  1 — a few local files the DJ confirmed, also during a set
#   soundcharts 1 — external API, budget-guarded → must stay serial
#   lyrics   1 — whisper.cpp uses the whole machine; a batch runs one track at a
#                time without holding `analysis` slots
config :beatgrid, Oban,
  repo: Beatgrid.Repo,
  # The DJ app runs on a single node. Keep playback pause/resume in its process
  # group so a reconnecting PostgreSQL listener cannot lose the resume signal.
  # Oban's stager also picks up committed inserts from external, unconnected nodes.
  notifier: Oban.Notifiers.PG,
  queues: [
    default: 10,
    scan: 3,
    imports: 1,
    soundcharts: 1,
    ai: 3,
    analysis: 5,
    loudness: 5,
    youtube: 2,
    mixes: 2,
    lyrics: 1
  ],
  plugins: [
    # interval 30min, not hours: this app runs in short desktop sessions — a
    # 6h interval meant the pruner NEVER fired and month-old discarded jobs
    # haunted the Jobs page forever.
    {Oban.Plugins.Pruner, max_age: 60 * 60 * 24 * 7, interval: :timer.minutes(30)},
    # Rescue jobs orphaned in :executing (e.g. node crash / dev recompile) back to
    # :available for retry. rescue_after is 90min (not 15) because a multi-hour set's
    # analyze/vision/OCR job legitimately runs many minutes — at 15min Lifeline would
    # rescue + RE-RUN a live long job (Lifeline can't tell a busy job from an orphaned
    # one). 90min comfortably exceeds the longest real job (a ~4h video OCR ≈ 20-30min),
    # so a real orphan still recovers, just later (Beatgrid.Jobs.Orphans recovers the
    # ones it can prove dead within seconds). Even so, those jobs are idempotent
    # (transactional replace_segments/replace_dj_parts; schedule_cleanup cancels the
    # prior cleanup before scheduling a new one).
    {Oban.Plugins.Lifeline, rescue_after: :timer.minutes(90), interval: :timer.minutes(15)},
    # Daily dump of the curation database into _Backups/DB (see Beatgrid.Backup).
    {Oban.Plugins.Cron, crontab: [{"0 5 * * *", Beatgrid.Workers.DbBackupWorker}]}
  ]

config :beatgrid, Beatgrid.Playback.QuietMode,
  controller: Beatgrid.Playback.QuietMode.ObanController,
  scope: [:default, :scan, :soundcharts, :ai, :mixes],
  # A pause between two records, or a booth whose connection fell, ends well within this.
  grace_ms: 60_000

# Integration ports (ports & adapters). Tests override these with Mox mocks.
config :beatgrid, Beatgrid.Audio, adapter: Beatgrid.Audio.Ffprobe
config :beatgrid, Beatgrid.Soundcharts.Client, adapter: Beatgrid.Soundcharts.Http
config :beatgrid, Beatgrid.AI.Client, adapter: Beatgrid.AI.ClaudeCli
config :beatgrid, Beatgrid.Tagging.Writer, adapter: Beatgrid.Tagging.Ffmpeg
config :beatgrid, Beatgrid.Audio.Analyzer, adapter: Beatgrid.Audio.LibrosaCli
config :beatgrid, Beatgrid.Audio.LyricTranscriber, adapter: Beatgrid.Audio.WhisperCli
config :beatgrid, Beatgrid.Audio.MarkerDetector, adapter: Beatgrid.Audio.MarkerDetectorCli
config :beatgrid, Beatgrid.Audio.Loudness, adapter: Beatgrid.Audio.FfmpegLoudness
config :beatgrid, Beatgrid.Audio.Waveform, adapter: Beatgrid.Audio.FfmpegWaveform
config :beatgrid, Beatgrid.Audio.GainApplier, adapter: Beatgrid.Audio.GainApplierCli
config :beatgrid, Beatgrid.Spotify.Playlist, adapter: Beatgrid.Spotify.Embed
config :beatgrid, Beatgrid.YouTube.Downloader, adapter: Beatgrid.YouTube.YtDlp
config :beatgrid, Beatgrid.Video.FrameSampler, adapter: Beatgrid.Video.FrameSampler.FfmpegCli
config :beatgrid, Beatgrid.Recognition, adapter: Beatgrid.Recognition.Audd
config :beatgrid, Beatgrid.Audio.IntegrityChecker, adapter: Beatgrid.Audio.IntegrityCheckerCli
config :beatgrid, Beatgrid.Audio.MixCutter, adapter: Beatgrid.Audio.MixCutterCli
config :beatgrid, Beatgrid.Audio.SetSegmenter, adapter: Beatgrid.Audio.SetSegmenter.LibrosaCli
config :beatgrid, Beatgrid.Backup.Dumper, adapter: Beatgrid.Backup.DumperCli
config :beatgrid, Beatgrid.Mixes.Source, adapter: Beatgrid.Mixes.Source.YtDlp

# AI: model for bulk classification + batch size, and a stronger model for the
# metadata VERIFIER — its calls are few, button-triggered, and gate disk renames.
# Plan-covered via the `claude` CLI; drop verifier_model to "sonnet" if too slow.
config :beatgrid, Beatgrid.AI, model: "sonnet", batch_size: 15, verifier_model: "opus"

# Soundcharts budget: hard cap on successful API calls + a safety floor below
# which the client refuses to call (the free tier is ~1,000 requests total).
config :beatgrid, Beatgrid.Soundcharts, request_cap: 1000, budget_floor: 50

# Loudness normalization settings. The target is in LUFS; the gain tolerance avoids
# rewriting files for tiny volume changes that are not worth touching on disk.
# These are the DEFAULTS — Beatgrid.Settings overrides them at runtime, no restart.
config :beatgrid, Beatgrid.Loudness, gain_tolerance_db: 1.0

# Limiar de visualizações no YouTube pra contar uma faixa como "popular" (Ouro).
# Default — Beatgrid.Settings sobrepõe em runtime, sem restart.
config :beatgrid, Beatgrid.Gold, view_threshold: 1_000_000

# Confiança mínima da IA pra ARQUIVAR sozinho (mover o arquivo, reversível). Abaixo
# disso vira proposta na Revisão. Default — Beatgrid.Settings sobrepõe em runtime.
config :beatgrid, Beatgrid.Organization, auto_file_confidence: 0.80

# Rule-based organization: source playlist (folder name) => genre folder key.
# Used by `Beatgrid.Organization.suggest_by_rule/1` to seed move suggestions.
config :beatgrid, :playlist_genre_rules, %{
  "SpotiDownloader.com - MPBzera" => "mpb",
  "SpotiDownloader.com - Tá escrito em MPB" => "mpb",
  "SpotiDownloader.com - Baile Forrodélico" => "forro_psicodelico",
  "SpotiDownloader.com - Forró in the Light (2)" => "forro_in_the_light",
  "SpotiDownloader.com - Forró lentinho" => "forro_in_the_light",
  "SpotiDownloader.com - Grupo de estudo Roots" => "forro_roots",
  "SpotiDownloader.com - Rooteira boaa" => "forro_roots"
}

# Configure the endpoint
config :beatgrid, BeatgridWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: BeatgridWeb.ErrorHTML, json: BeatgridWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Beatgrid.PubSub,
  live_view: [signing_salt: "xcj3TIqm"]

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  beatgrid: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.0",
  beatgrid: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure Elixir's Logger. The entity ids double as searchable metadata (the
# messages still carry them for readability — redundancy on purpose).
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id, :track_id, :mix_id, :segment_id, :batch_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
