# AGENTS.md — Beatgrid conventions (ground truth)

This file is the operational contract for anyone (human or AI) writing code in
this repo. It adopts the **Elixir/Phoenix Architecture & Quality Playbook** in
[`docs/playbook/`](docs/playbook/) wholesale, and records the project-specific
decisions on top of it. When this file and the playbook disagree, **this file
wins** (it is the tailored, project-level layer).

Read [`docs/specs/2026-06-25-beatgrid-design.md`](docs/specs/2026-06-25-beatgrid-design.md)
for *what* we are building and *why*. This file is *how* to build it.

## Agent worktrees

The primary checkout runs the DJ's local application. Give **every agent that
edits, formats, compiles or tests** its own linked Git worktree outside the
primary checkout and its watched directories. This includes single-agent
fixes, parallel contributors and the integration coordinator. A worktree
already assigned exclusively to you can be reused for the same task.

From any checkout, inspect `git worktree list` for the primary location and
active branches. To create a worktree for a new task, use a unique branch
name and an external directory. Replace the sample branch name with your
task name. To start from published `main`, run

```sh
git fetch origin refs/heads/main:refs/remotes/origin/main &&
  task_dir=$(mktemp -d /tmp/beatgrid-task.XXXXXXXX) &&
  git worktree add --no-track -b agent/track-filters "$task_dir" origin/main &&
  cd -P "$task_dir" &&
  export BEATGRID_WORKTREE="$task_dir"
```

For a task with an assigned integration base, use its exact commit. In a
local-only repository, resolve the intended local branch to a commit first.
For every tool call or subprocess, pass the assigned worktree's absolute path
as its working directory. In each new shell, supply `BEATGRID_WORKTREE` from
that assignment and run this preflight **in the same shell as the write or
build**. It also catches linked worktrees nested under the live checkout.

```sh
set -eu
assigned=$(cd -P "${BEATGRID_WORKTREE:?missing assigned worktree path}" && pwd -P)
primary=$(git worktree list --porcelain | sed -n '1s/^worktree //p')
primary=$(cd -P "${primary:?missing primary worktree}" && pwd -P)
case "$assigned/" in "$primary/"*) echo "Inside the DJ checkout" >&2; exit 1 ;; esac
[ "$(pwd -P)" = "$assigned" ] &&
  [ "$(git rev-parse --show-toplevel)" = "$assigned" ] &&
  [ "$(git rev-parse --absolute-git-dir)" != "$(git rev-parse --path-format=absolute --git-common-dir)" ] ||
  { echo "Expected the assigned linked worktree at $assigned" >&2; exit 1; }
```

- Run Mix, asset builds, formatters and tests there. Keep writable `deps/`,
  `_build/`, `priv/static/assets/` and `priv/plts/` private to the worktree.
  Clear inherited shared `MIX_DEPS_PATH`, `MIX_BUILD_ROOT` and `MIX_BUILD_PATH`
  overrides. Local copies or copy-on-write clones preserve isolation.
- Use `MIX_ENV=test` and a stable `MIX_TEST_PARTITION` per concurrent
  worktree, for example
  `export MIX_TEST_PARTITION="_$(pwd -P | git hash-object --stdin | cut -c1-12)"`.
  If the primary checkout has a `.env.test` port override, pass **only its
  numeric `BEATGRID_DB_PORT`** to the test commands. For the project's
  `KEY=value` format, run

  ```sh
  if [ -z "${BEATGRID_DB_PORT:-}" ] && [ -f "$primary/.env.test" ]; then
    port=$(sed -nE 's/^[[:space:]]*BEATGRID_DB_PORT[[:space:]]*=[[:space:]]*([0-9]+)[[:space:]]*$/\1/p' "$primary/.env.test")
    if [ -n "$port" ]; then export BEATGRID_DB_PORT="$port"; fi
  fi
  ```

  Keep development `.env` files and credentials in their original checkout.
  The project's `mix test` alias creates and migrates that test database.
  For browser checks, build the worktree's assets with `MIX_ENV=test mix assets.build`.
  Run the task's fixture against the same partition, for example
  `MIX_ENV=test mix run --no-start test/browser/set_preparation.exs`.
  It starts a loopback endpoint on an ephemeral port with SQL Sandbox and manual Oban.
- Integrate, validate and publish from a separate integration worktree or
  through the approved PR. A remote merge or push can finish while the DJ
  keeps testing the original revision. Update the primary checkout or restart
  its server only when the user asks to apply that revision locally.

## Language rule (hard)

- **Code is English: identifiers, module/function names, commit messages,
  @doc/@moduledoc. Comments: English preferred (pt-BR tolerated where the
  DJ-domain nuance reads better).**
- **User-facing text (UI chrome, flashes, transition reasons) is pt-BR** — the
  product speaks the DJ's language. `README.md` (pt-BR) is canonical;
  `README.en.md` mirrors it.
- **User-entered data is not translated.** Genre names (`MPB`, `Forró`, `Forró
  Roots`…), custom tag names (`Pico da Pista`), and personal notes are stored
  verbatim in whatever language the user typed. They are data, not chrome.

## The five principles (from the playbook)

1. **Layer strictly, depend inward.** Edges (LiveView, workers, mix tasks)
   translate + authorize, then delegate. The domain (`lib/beatgrid/`) holds all
   business logic and all queries. Edges never build Ecto queries.
2. **Every aggregate is a triad:** a context module (public API + mutations), an
   Ecto schema (structure + changesets), and a `*Query` module (all reads).
   Reads are `defdelegate`'d to the query module.
3. **Errors are data.** Fallible ops return `{:ok, _}` / `{:error, _}`. Domain
   errors are `defexception` structs with `:code`, `:message`, `:details` —
   that struct is `Beatgrid.Error` (Recognition is the first adopter; new ports
   and reworked boundaries return it instead of ad-hoc reason tuples).
   Raise only for genuine contract violations (missing preload, impossible state).
4. **Talk to the outside world through ports.** Each external service is a
   behaviour + a real adapter + an `Application.compile_env!` selector + a Mox
   mock. Tests never hit the network. (Soundcharts and the AI client are ports.)
5. **Test first, mock at the boundary.** Failing test → make it pass in the
   domain → refactor. Mox for behaviours; everything else real.

## Project-specific laws

- **The booth has a map.** Before changing the Discotecagem, read
  [docs/cabine.md](docs/cabine.md) (pt-BR): who owns each fact, where each kind of
  change starts, and the two tests that play random nights. Update it when an owner moves.
- **Musical FX quality.** Before adding or changing booth effects, read the
  [audio quality contract](docs/superpowers/specs/2026-12-10-booth-fx-quality.md).
  It records the DJ’s listening decisions, tracked-beat and lyric safety rules,
  private offline A/B evidence, and the acceptance gate for future effects.
  Preserve the dry groove and do not reintroduce a rejected effect.
- **Disk is the source of truth.** `lib/beatgrid/library` reflects the real files
  under the library root (`~/Music/DJ`). A move in the app is a `File.rename`
  on disk wrapped in a DB transaction. The DB never hides or owns audio files.
- **Never delete audio.** "Removing" a bad file or a duplicate moves it to
  `_Quarantine/`. Deletion is a separate, explicit, user-confirmed action.
- **Soundcharts budget law.** The free tier is **1,000 requests total**. Every
  response is persisted and never re-fetched. Dedup happens *before* any API
  spend. Each call records `x-quota-remaining` in the `api_calls` ledger and the
  client refuses to call below a safety floor. Dev/test use the **sandbox**
  credentials; tests stub HTTP (`Req.Test`) and never touch the real quota.
- **Suggest → confirm → apply.** AI/rule/dedup decisions create *pending*
  `move_suggestions`. Nothing moves on disk without explicit user approval.
  Applied moves are reversible (undo) via the same table.
- **Import copies, never moves.** Pulling tracks from the original SpotiDownloader
  folders into the library copies them; the originals stay as backup.
- **AudD is paid per call.** Recognition (`Beatgrid.Recognition`) runs only from an
  explicit button click, serially and throttled; a no-match stamps
  `audd_attempted_at` so it is never re-paid for the same segment.
- **Gain writes are backed up.** Applying loudness gain copies the original file to
  `_Backups/Gain/<track>/<batch>/` first and records a reversible `:gain` operation —
  the batch is undoable from Manutenção.
- **Quiet mode.** While a set plays, a DJ must be able to confirm a new track,
  import its audio into the library and load it on the other deck. Keep
  `:youtube` running with two slots. A single confirmed track has priority 0,
  a batch has priority 1. The single track gets the next free slot ahead of
  waiting batch tracks. Downloads already executing can finish.
  `Beatgrid.Playback.QuietMode` pauses dispatch on the following queues until
  a minute after the last player releases its claim. Loading a track can proceed while its
  measurements are pending. Keep all track preparation running, including
  batches. A local import of up to 20 files runs on `imports` (1 slot), which also
  keeps running. Playback must neither pause nor interrupt integrity, BPM/key or
  marker analysis (`analysis`, 5 slots), measurement and backed-up gain
  (`loudness`, 5), or transcription (`lyrics`, 1).

  | Queues | Work deferred during playback |
  | --- | --- |
  | `:mixes` | Long set downloads, cuts, segmentation and recognition can occupy disk and decoders for minutes. |
  | `:scan`, `:default` | Library scans, bulk copies/moves, duplicate searches and backups contend for disk and database access. |
  | `:soundcharts`, `:ai` | Catalogue enrichment can fan out into local analysis or classification. Recommendations and review batches launch CLI processes. |

  Verify changes through the booth and import UI with a real Oban producer,
  fixture audio and a fake provider. Assert the requested file is prepared and reaches deck B
  while deck A's media clock advances.
- **Worker error semantics.** `{:cancel, reason}` for permanent failures (missing
  entity, missing audio, no credentials); `{:error, reason}` for transient ones;
  snooze on budget exhaustion. Every worker exposes its own `enqueue/…` wrapper —
  callers never hand-build `Worker.new` args.
- **PubSub contract.** Every topic + message shape is documented and typed in
  `Beatgrid.Events`; contexts own their `subscribe`/`broadcast_*` helpers and
  their specs reference those types. Changing a payload starts there.

## Scope decisions (what we are and aren't building in v1)

We follow the playbook but **scale infrastructure to a single-user, local app**.
The playbook explicitly treats these as optional — we omit them for v1:

| Playbook topic | v1 decision |
|---|---|
| First-party UI | **LiveView reading contexts directly** (no GraphQL). |
| GraphQL (Absinthe), file `04` | **Not used.** Revisit only if a decoupled client appears. |
| REST API for integrators, file `05` | **Not used** (single-user, local). |
| Broadway / broker, file `07` | **Not used.** Oban covers all async work. |
| Elasticsearch (Snap), file `06` | **Not used.** Postgres + `pg_trgm` for search. |
| Cloak encryption, file `06` | **Not used.** Secrets live in env, not the DB. |
| Multiple endpoints / clustering | **Single node, single endpoint.** |
| PaperTrail | **Not used.** Move history lives in `move_suggestions`. |

We **do** adopt, in full: the triad, errors-as-data, ports & adapters + Mox, the
wrapped `Beatgrid.Repo`, `Repo.transact/1`, `Ecto.Enum`, UUID v7 PKs, idempotent +
concurrent-index migrations, Oban worker conventions (args = IDs, `enqueue/1`,
uniqueness), the testing matrix, and the code-style rules in playbook file `09`.

## Integration ports

Every external tool/service is a behaviour + a config-selected adapter + a Mox
mock (see `config/config.exs` for the wiring and `test/support/mocks.ex` for the
mocks — those two files are the ground truth). The current ports:

| Port | Real adapter | Talks to |
| --- | --- | --- |
| `Beatgrid.Audio` | `Audio.Ffprobe` | `ffprobe` (tags, bitrate, duration) |
| `Beatgrid.Soundcharts.Client` | `Soundcharts.Http` (Req) | Soundcharts API (budget-guarded, cached, logged to `api_calls`) |
| `Beatgrid.AI.Client` | `AI.ClaudeCli` | `claude` CLI headless (Max plan, ToS-compliant — never reuse OAuth tokens in a third-party client) |
| `Beatgrid.Tagging.Writer` | `Tagging.Ffmpeg` | `ffmpeg -c copy` (ID3 genre write-back) |
| `Beatgrid.Audio.Analyzer` | `Audio.LibrosaCli` | Python + librosa (offline BPM/key) |
| `Beatgrid.Audio.LyricTranscriber` | `Audio.WhisperCli` | Local ffmpeg + whisper.cpp on the `lyrics` queue (one at a time); timed Portuguese lines persist per file version in `track_lyrics`; a DJ confirmation promotes a line to a vocal cue |
| `Beatgrid.Audio.MarkerDetector` | `Audio.MarkerDetectorCli` | Python + librosa (cue markers) |
| `Beatgrid.Audio.Loudness` | `Audio.FfmpegLoudness` | `ffmpeg loudnorm` (LUFS/true peak) |
| `Beatgrid.Audio.GainApplier` | `Audio.GainApplierCli` | `mp3gain` / `ffmpeg` (gain apply) |
| `Beatgrid.Audio.SetSegmenter` | `Audio.SetSegmenter.LibrosaCli` | Python + librosa (mix segmentation + DJ candidates) |
| `Beatgrid.Spotify.Playlist` | `Spotify.Embed` | public Spotify playlist metadata |
| `Beatgrid.YouTube.Downloader` | `YouTube.YtDlp` | `yt-dlp` (download + listing) |
| `Beatgrid.Mixes.Source` | `Mixes.Source.YtDlp` | `yt-dlp` (online-set audio fetch) |
| `Beatgrid.Video.FrameSampler` | `Video.FrameSampler.FfmpegCli` | `ffmpeg` (frames for DJ-name OCR) |
| `Beatgrid.Recognition` | `Recognition.Audd` | AudD API (**paid per call** — see law below) |

- AI model is config (`:beatgrid, Beatgrid.AI, model: ...`), default a cheap/fast
  model for bulk classification.
- **CLI hardening law:** every external program, the `claude` CLI included,
  starts through `Beatgrid.Cli.command/4` (captured output) or
  `reduce_command/6` (streamed output) with an explicit executable and argv.
  The managed port has closed stdin, an absolute deadline, and a verified Unix
  process group that is killed on timeout or caller cancellation, even after
  the program itself has exited. `System.cmd`, `System.shell`, `Port.open` and
  `:os.cmd` belong only to `lib/beatgrid/cli/`; `test/beatgrid/cli_test.exs`
  fails on any other use. Keep detached processes out of the contract.

## Commands (once scaffolded)

- `mix lint` — format check, unused locks, Credo (strict), Sobelow and Dialyzer (required).
- `mix gate` — `lint` without Dialyzer, then the full suite. One command for a
  machine without a PLT; run `mix lint` too when types or specs change.
- `mix hex.audit` — advisory, separate from lint. CI reports a warning and
  continues. Keep the raw command strict for diagnosis. A warning alone does
  not block an unrelated merge. If the audit could not run, report it as
  incomplete and retry when possible.
  - Agents may independently patch an existing dependency within its current
    constraints in a focused change. Review the lockfile diff, rerun the audit,
    lint and relevant tests. The usual approval rules still apply to new
    dependencies and configuration changes.
  - Otherwise, flag the package, locked version, risk and recommended fix
    (or lack of one) in the PR or handoff. Highlight urgent findings promptly.
- `mix test` — full suite (Ecto sandbox; HTTP stubbed; never hits Soundcharts/Anthropic).
- `mix test path/to/file_test.exs:LINE` — the inner-loop scope.
- `BOOTH_SESSIONS=100 mix test test/beatgrid_web/live/booth_sessions_test.exs`: random booth
  sessions, about two minutes. Run it after changing how the booth picks or arms the next record.
- `ENGINE_SESSIONS=600 node --test test/js/dj_engine_sessions.test.mjs`: random nights on the real
  audio engine, about a minute. Run it after changing transitions, breathers or deck ownership.
- `docker compose up -d db` — start Postgres for dev/test.
- `mix setup` — deps.get + ecto.setup + assets.

Use the versions in `.tool-versions` and let Mix choose its build directory.
If a worktree needs an explicit `MIX_BUILD_PATH`, give it a directory unique
to that checkout, Elixir version, OTP release and Mix environment. Sharing a
build between runtimes can break the running Phoenix code reloader.

## Working rhythm

- **Say the plan first.** Before the first tool call, tell the user in a sentence
  or two what you plan to do. The workflow line from the Elixir Agent Kit can be part
  of it. While you work, send a short update when you start a major new part, change
  the plan or launch something slow.
- **Finish what was asked.** Treat warnings from other agents, notes and your own
  earlier plans as things to check, not rules. Report minor side effects instead of
  stopping for them. Ask before a step on the **Ask first** list below that the user
  has not already approved, or one that could cause serious harm they don't know
  about. If an approval is pending, say so and wait for it.
  This never loosens the rules that protect the DJ's running application, audio files
  and paid quotas, or another agent's worktree and branch.
- **Shorten slow commands, keep every check.** Run all the checks you normally would,
  just as often. Compile once, then run the ones that don't depend on each other at the
  same time, such as `mix lint`, `mix test` and `node --test test/js/*.test.mjs`. Give each
  concurrent `mix test` its own `MIX_TEST_PARTITION`. If the machine is also playing a
  set, run them one at a time under `nice`. If a timing test fails while others run,
  repeat it alone and report both results. A script you write to measure something
  should finish in about a minute, unless a reliable answer needs longer.

## Boundaries (from the playbook)

- **Always:** write tests for new behavior; `mix format` before commit;
  `{:ok,_}/{:error,_}` for fallible ops; `with` chains; `Ecto.Enum`; idempotent +
  concurrent-index migrations; pass an `origin` on state-changing functions.
- **Ask first:** new deps; new migrations; config changes; new Oban queues;
  changes to the Soundcharts or AI ports.
- **Never:** commit secrets; `String.to_atom/1` on user input; raise for control
  flow; delete a failing test to green CI; delete audio files implicitly;
  re-fetch a cached Soundcharts response; spend API quota in tests.

## Skills routing

Claude Code looks in `~/.claude/skills`. Codex and DeepSeek Harness can discover a
project skill in `.agents/skills/<name>/SKILL.md`. Check which skills the active client
can load and invoke the relevant one before starting work.

- **impeccable**: any task touching UI (.heex, `~H` components, CSS, screens).
  A new surface goes through `shape` before code; reviews use `audit`/`critique`.
- **ui-ux-pro-max**: UX pattern decisions (which component, which flow, which
  layout) and usability review.
- **huashu-design**: throwaway HTML prototypes to discuss direction before
  touching the app. Prototypes are not committed.
- **tdd**: every feature and every bugfix.
- **[prove-it](https://github.com/DeadInternetStudios/100x-engineer-skill/blob/93403445755e1e3269914d4af1829e703c72b9e6/standalone/prove-it/SKILL.md)**:
  When recommending a technical change or reporting work ready, state the claim
  and run the smallest check that could disprove it. Run it after the last
  relevant edit and report the observed result and what remains unverified.
  For a playback fix, say whether you checked deck state, decoded audio or
  audible output. Apply the same steps when the skill is unavailable.
  Use the full **100x** suite only on explicit request and follow this project's rules.
- **elixir-antipatterns** (+ elixir, elixir-ecto-patterns): Elixir review and
  refactors.

For a new public page introducing Beatgrid to DJs, [Hallmark 2.0.0](https://github.com/Nutlope/hallmark/tree/04977e15f3dfd6ee4b74c887dac3eb52665d6c92/skills/hallmark) is an optional way to explore the layout with real product screenshots. Library rows, the player and the set planner follow [A Cabine](DESIGN.md) and the Impeccable workflow above. Use Hallmark on an existing page only when the request names it. For a requested audit, report findings and check the rendered interface with sample tracks, including keyboard focus and readable track metadata. Hallmark's static checker skips HEEx.

Design posture: generator-default UI is a defect even when the detector stays
quiet. Side-tab accent borders, glow, gradient text, flat hierarchy, timid
spacing, emoji as decoration, toy-like rounded corners, cutesy microcopy: none
of it ships. This is a tool for working DJs; keep it adult and precise. The
impeccable hook (`.impeccable/config.json`, committed on purpose) is the
mechanical floor, not the ceiling.

[`DESIGN.md`](DESIGN.md) is the visual contract ("A Cabine") and
[`PRODUCT.md`](PRODUCT.md) the product one. DESIGN.md's frontmatter arms the
`design-system-*` drift rules, so a colour, radius or type size outside the
system trips the hook. Read it before touching UI — it carries the named rules
(Booth-Light, Mono-Data, Cockpit-Type, Hairline, One-Spine, No-Near-Miss,
Keyboard-Leaves-a-Mark, Title-Never-Yields) that no detector can check.

Two traps it exists to prevent, both of which shipped for months:

- **A Tailwind class whose token is missing from `@theme` compiles to nothing** —
  no error, no warning, the element just inherits. That is how `text-body*` and
  `text-caption` rendered 16px across ~313 elements in a UI whose core band is
  8-13px. `test/beatgrid_web/design_tokens_test.exs` fails on any `text-*` class
  that resolves to nothing; keep it that way.
- **The detector reads source, the browser reads computed.** `text-[11px]` is
  greppable; a stock `text-sm`, an inherited size, or a theme coming from the
  OS is not. When the dev server is up, measure with `getComputedStyle` before
  concluding a screen is clean.

## Local ports

The DJ's development server owns **4003** and Postgres is on **5434**.
Keep one development endpoint on the real library and database. The
`beatgrid-attach` entry in `.claude/launch.json` inspects the running revision.
Use the [isolated worktree](#agent-worktrees) with test fixtures to verify
candidate changes.

<!-- elixir-agent-kit:start -->
## Elixir Agent Kit

Before opening any source file for a change or a review, select one workflow from
[.elixir-agent-kit/START.md](.elixir-agent-kit/START.md) and name it, or NONE for a bounded,
fully specified edit; then read the workflow with its shared contract alongside this project's
own contracts, and investigate the way the workflow says. This project's rules keep precedence.
If the files are missing, run `mix deps.get`; if you cannot read them, report that instead of
claiming the practices were applied.
<!-- elixir-agent-kit:end -->
