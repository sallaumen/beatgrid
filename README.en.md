# Beatgrid

[![CI](https://github.com/sallaumen/beatgrid/actions/workflows/ci.yml/badge.svg)](https://github.com/sallaumen/beatgrid/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Elixir](https://img.shields.io/badge/Elixir-1.19-4e2a8e.svg)](https://elixir-lang.org)

**[Versão em português](README.md)** *(the canonical README — this project
celebrates Brazilian forró, so Portuguese comes first)*

A DJ library manager built with Elixir + Phoenix LiveView. Born to organize a
forró/MPB record bag: it scans the audio files on disk, de-duplicates,
organizes into genre folders, enriches with metadata (BPM, key, energy),
builds sets with an energy arc and transitions, and plays everything through a
crossfading player.

The **filesystem is the source of truth**: moving a track in the app moves the
file on disk (with undo). The database is a knowledge layer over the files —
the music never lives in this repository.

## Mac

**[Download Beatgrid for Mac](https://github.com/sallaumen/beatgrid/releases/latest/download/Beatgrid-Mac.zip)** · macOS 15 Sequoia or later. Check **Apple menu → About This Mac**. The same file supports Apple silicon and Intel.

### First launch

1. Use the link above or select just **Beatgrid-Mac.zip** under [official releases](https://github.com/sallaumen/beatgrid/releases/latest). You can skip GitHub signup. No Terminal, Docker or payment details needed.
2. In Finder, open **Downloads**. Double-click the ZIP if needed. Drag **Beatgrid** into **Applications** and open it there.
3. Click **Instalar**. Stay online for several minutes while Beatgrid detects your chip and downloads the audio tools and local database. Watch the waveform in the menu bar at the top of your screen.
4. Once **Biblioteca** opens in your browser, you're ready. Next time open **Applications → Beatgrid**. To reopen a closed tab, choose **Beatgrid → Abrir Beatgrid** in the menu bar.

**If macOS blocks the app**, check that the ZIP came from `github.com/sallaumen/beatgrid`. This build is not notarized by Apple. Only if you trust this source and the warning concerns an unidentified developer, follow [Apple's guidance](https://support.apple.com/en-us/102445) under **System Settings → Privacy & Security → Open Anyway**. Stop if the warning mentions damage or malware. Keep Mac security enabled.

### Play a track without creating accounts

1. Try a small folder of MP3s you can use. Choose **Beatgrid → Importar pasta…**, select the folder and click **Copiar caminho**.
2. In your browser, paste with **⌘V** into **Caminho da pasta ou arquivo**. Leave **Refinar títulos com IA** and **Resolver no Soundcharts depois** unchecked. Click **Pré-visualizar caminho**.
3. Review the titles and the track count on the **Importar** button, then click it. Wait for the batch results. Beatgrid keeps your originals and saves the copies in **Music → Beatgrid**. Use **Mostrar biblioteca** to see the copies.
4. Return to **Biblioteca** and click a track’s cover to listen. Organizing a track may move its copy within the library.

### Build your first set

1. In **Biblioteca**, tick the boxes to the left of two or three tracks. They enter the set in list order, even if you select the last one first.
2. Choose **Novo set** from **Pôr no set…** and click **Pôr**. The editor opens with your selection. Enter a name in **Nome do set** and press Enter.
3. Check the order. Choose **Ouvir faixas inteiras** for full tracks in the player or **Abrir na cabine** to rehearse with both decks.
4. In the booth, click **Conferir** to check which files are available and which analyses are pending. Check your output and volume before clicking **Tocar set do início** (**Do início** in a narrow window).

### Update on your schedule

Finish your set and let **Fila de tarefas** empty. Choose **Beatgrid → Verificar atualizações…** and review the versions. Choose **Atualizar agora** to download the new version and restart, or **Cancelar** to keep playing. After setup, opening the app skips GitHub entirely. Upgrades save a database copy before migrations. To cover disk loss, keep the entire library on another disk.

**Before the party.** Go to **Manutenção → Backup da curadoria**, click **Fazer backup agora** and check that the new backup appears. The archive in `_Backups/DB` stores curation data. Recordings live in the music folders. With the queue empty and the app closed, copy the entire library folder to a separate disk, including `_Backups`. Preserve file names and subfolders.

**After disk loss.** Recover the entire folder into an empty destination. Before importing or reorganizing, restore the matching curation archive into an empty database and check standalone tracks, set order and markers. Ask for help if you are unsure which database will receive the data. The restore command replaces data.

- **Offline**, you can reopen an existing installation and play local files. If setup fails, reconnect and choose **Tentar abrir novamente**.
- **Encerrar Beatgrid** stops the service. Closing your browser leaves it running. Use **Abrir Beatgrid** or [open the local library](http://localhost:4317/).
- **Mostrar diagnóstico** reveals the installation log. Keep the error message and menu version handy. Never share entire folders, keys or personal details. Keep `~/.beatgrid-mac` when reinstalling. It holds the database and preferences.

## Optional accounts and offline use

| Task | Requirements | Without this connection |
| --- | --- | --- |
| Import local music, organize, plan sets and play | Installed app and local files | Works offline, including local BPM, key, loudness and marker analysis. |
| Spotify and YouTube links | Internet and available public content. Includes yt-dlp. | No new lookups or downloads. Spotify supplies public listings. You select audio from YouTube. Private or restricted links can fail. |
| Soundcharts metadata | Internet, compatible App ID and API Key. Requests consume quota. | File tags, local analysis and saved results remain available. |
| Identify tracks in recorded sets | Internet and AudD token. Confirming can send up to 20 seconds of audio and incur charges. | You can still work with the set and cut clips without AudD identification. |
| AI title refinement and classification | Internet and [Claude Code](https://code.claude.com/docs/en/quickstart) installed and signed in. Costs may apply. | Edit and classify manually. |
| Timed lyrics | Local whisper.cpp and separately downloaded model | No new transcripts without the model. Saved lyrics remain available. |

**Beatgrid → Configurar contas…** accepts optional personal API credentials. Never paste your password or share keys or screenshots of them.

- **Soundcharts** — check [API access](https://developers.soundcharts.com/api/getting-started). Supply the legacy **App ID** and **API Key** together. If you only have an access token, request compatible credentials or skip this step.
- **AudD** — sign in to the [dashboard](https://dashboard.audd.io/), check pricing and copy your **API Token**. Request identification from **Sets gravados**.
- Click **Salvar**. After your set, choose **Encerrar Beatgrid** and reopen. Saving uses no quota and does not validate credentials. Keys are stored as plain text in the private `~/.beatgrid-mac/.env` file. Clear the fields, save and restart to disconnect.
- **Claude and transcription** are advanced extras. Follow the Claude Code guide, run `claude` in Terminal and sign in as the same Mac user. For lyrics, install `whisper-cli` and set `BEATGRID_WHISPER_MODEL` to the absolute model file path in `.env`. Restart the app.

### Requests during a set

Confirm a YouTube track in **Importações → YouTube e Spotify**. Individual requests take priority over waiting playlist downloads. You can load the file as soon as it arrives. Audio checks, loudness measurement, backed-up gain when needed, tempo, key, lyrics and markers keep running in the background, including for batches. The booth receives tempo and lyrics without restarting the track. Local transcription handles one recording at a time. Check **Fila de tarefas** before relying on automatic effects.

## Finding a task

The [set performance guide](docs/performance.md) follows a set from planning and vocal review to automatic handoffs, beat-synced scratch and live FX on the Mac.

In the booth, open the name next to **FX Auto** to [compare DJ profiles](docs/performance.md#comparar-perfis-na-cabine), repeat each track’s draw or remember a preferred profile for the set.

Navigation labels are in Brazilian Portuguese.

| Menu group | Page | Tasks |
| --- | --- | --- |
| Coleção | Biblioteca | Find and audition music, see each recording's wave on one time ruler and click it to listen from there, filter by tempo or key, and organize multiple tracks. In **Mixagem**, press `R` to see what mixes with a track: how far the pitch has to go and whether the key fits. Open a track to edit its metadata, notes, cues and gold status. |
| Coleção | Importações | Paste a track or playlist, audition versions and confirm the recordings to download under **YouTube e Spotify**. The batch shows queue and import times. Review and copy local files under **Pasta ou arquivo**. |
| Coleção | Repertório | View collection statistics and get suggestions for a folder. A selected recommendation opens in Imports for review. |
| Curadoria | Revisão de sugestões | Approve, edit or reject proposed names and classifications. Inspect and undo applied batches. |
| Curadoria | Duplicatas · Gêneros · Recuperação de arquivos | Compare duplicate files, manage genre folders and recover damaged or quarantined audio in their respective pages. |
| Sets e palco | Montagem de sets | Use **Editar set** to adjust the running order, duplicate a set or merge two into a new sequence of three-track groups. On a computer, the tape beside the list draws each recording's wave at its BPM: a step is a tempo jump. `↑` and `↓` walk the tracks, typing a number goes to that track and `Alt` with the arrows changes the order. You can also plan by duration, audition the result and export M3U. **Abrir na cabine** opens the selected set in the booth. |
| Sets e palco | Retrato da noite | Use **Retrato** in a set or a group to see the whole night drawn from each recording's waveform, play from any point, save a poster for the feed or for a story, or copy the track list. **Telão** shows the song on air in letters for the hall: open the portrait in another window, take it to the projector and play from the booth. |
| Sets e palco | [Grupos de sets](docs/performance.md#grupos-de-sets) | Use **Escolher grupo** in a set to link originals and arrange blocks. In the booth, **Grupos** lets you start an independent **Nova fila** or use **Retomar** to reopen the last saved queue. Both allow repeated recordings. |
| Sets e palco | Sets gravados | Study long recordings, identify segments and open extracted tracks. Paid AudD recognition requires confirmation. |
| Sets e palco | Vistoria | Before a party, check in about a minute whether the night is safe: every file of the set decoded to its end, track preparation, disk, the tools that download requests, the backup and a sound test only your ear can confirm. The internet is not tested. |
| Sets e palco | Discotecagem | Mix live with two decks, vinyl, scratch, effects, transitions, headphones and MIDI. Use **Faixas** to browse with the transport in reach. Press `/` to focus search and `T` to start the set. |
| Any screen | Achar (find) | `⌘K` or `Ctrl+K`: type part of a name, then use only the arrows and `Enter` to hear a song, add it to a set where it fits best, open a set or take it to the booth. With the booth open, the song you found can play next. |
| Sistema | Fila de tarefas | Filter downloads, imports and analyses by type and state. Inspect errors and retry jobs. |
| Sistema | Manutenção | Run library-wide analysis, measure loudness, apply or undo gain batches, prepare markers, enrich metadata and back up curation data. |
| Sistema | Ajustes | Change set, booth, audio, backup and curation preferences. |

## What it does

- **Real organization**: content-hash dedup, genre folders, reversible
  quarantine — files are never deleted.
- **Metadata from every angle**: ID3 tags (ffprobe), the Soundcharts API
  (BPM/key/energy), local librosa analysis (API-independent) and AI genre
  classification — everything becomes a reviewable suggestion before touching
  disk.
- **DJ-worthy sets**: a planner with an energy arc (opener → peaks and rests →
  fade-out), rare gems on the peaks, automatic transitions
  (cut/fade/crossfade) driven by intro/outro markers detected via audio
  analysis, and a dual-deck crossfading player.
- **Volume adjustment** measures loudness in LUFS and saves a backup
  before applying gain. With `mp3gain`, MP3 adjustments avoid re-encoding.
  Without it, ffmpeg re-encodes MP3s with quality loss. Undo the adjustment
  in **Manutenção** to restore the previous file.
- **Importações** lets you review titles and select tracks before downloading.
  A video link with a radio opens only that video. Paste an explicit playlist link
  to select tracks from it. The queue shows the state of each download and supports retries.
- **Public Spotify playlists** serve as a repertoire reference. Review tracks exposed
  by the public preview, check artist/title matches in your library, and search YouTube
  for versions. The preview lists up to 100 tracks and the screen says when it may be cut
  short. The DJ chooses the video. Audio availability depends on YouTube.
- Every disk change follows **propose → review → apply → undo**, recorded in
  an operations log.

## Running from source (development)

To play music on a Mac, follow the [Finder instructions](#mac). To work with the source, install Git and open a terminal. If you already have a checkout, open its directory and skip these two commands.

```sh
git clone https://github.com/sallaumen/beatgrid.git
cd beatgrid
```

### Requirements

Use the Elixir and Erlang versions in `.tool-versions`. Start Docker with Compose and check that `ffmpeg -version` and `ffprobe -version` work in the terminal. External service accounts are optional.

| Tool | Used for |
| --- | --- |
| Elixir 1.19 / OTP 27 | the app |
| Docker | dev + test PostgreSQL (port 5434) |
| ffmpeg | metadata, tags, gain |
| mp3gain *(optional)* | lossless MP3 gain |
| yt-dlp *(optional)* | YouTube import |
| Python 3.11+ with librosa *(optional)* | offline BPM/key/markers |
| claude CLI *(optional)* | AI genre classification and suggestions |
| Soundcharts API key *(optional)* | metadata enrichment (`.env`) |

On macOS, Beatgrid prefers yt-dlp installed at
`~/Library/Application Support/beatgrid/yt-dlp/bin/yt-dlp`. It also accepts the system executable.

### macOS

```sh
brew install elixir ffmpeg           # + optional: mp3gain yt-dlp
```

To install optional audio dependencies in an isolated environment:

```sh
python3 -m venv "$HOME/.local/share/beatgrid/audio-venv"
source "$HOME/.local/share/beatgrid/audio-venv/bin/activate"
python3 -m pip install -r priv/scripts/requirements-audio-gpu.txt
```

The GPU file installs WebGPU (`wgpu`) for the same vocal reduction kernel on
Metal (Apple), Vulkan (AMD/NVIDIA on Linux and Windows), or Direct3D 12 (Windows). It does
not download AI models. Physical GPU use is optional; software adapters,
inputs outside verified limits, and device failures use the same CPU graph.
Results have been validated on Apple M4 Max (Metal), Steam Deck AMD
(RADV/Vulkan), and NVIDIA RTX 5070 (Windows, Direct3D 12 and Vulkan) hardware.
CI also exercises software Vulkan shader conformance, not physical GPU performance.
Start Beatgrid with the chosen Python environment on PATH.
To validate a physical GPU, run `BEATGRID_TEST_GPU=1 python3 -m unittest discover -s priv/scripts -p '*_test.py'`.
On Linux, install `requirements-audio-gpu.txt` instead of the CPU file if a GPU
with a compatible Vulkan driver is available.

To validate only the Python analysis on Windows with Python 3.11+ and a
compatible driver (PowerShell, without installing the Phoenix server):

```powershell
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r priv/scripts/requirements-audio-gpu.txt
$env:BEATGRID_TEST_GPU = "1"
.\.venv\Scripts\python.exe -m unittest discover -s priv/scripts -p "*_test.py"
```

### Linux (Debian/Ubuntu)

```sh
# Elixir/OTP: asdf recommended (https://asdf-vm.com) or distro packages
sudo apt install ffmpeg              # + optional: mp3gain yt-dlp
python3 -m venv "$HOME/.local/share/beatgrid/audio-venv"  # optional
source "$HOME/.local/share/beatgrid/audio-venv/bin/activate"
python3 -m pip install -r priv/scripts/requirements-audio.txt
```

### Run it

If you use asdf, run `asdf install` from the project root with the Erlang and Elixir plugins installed. Check `elixir --version` against `.tool-versions`. If your shell picks Homebrew first, run `export PATH="${ASDF_DATA_DIR:-$HOME/.asdf}/shims:$PATH"`.

```sh
cp -n .env.example .env              # keep existing local settings
```

Check the port before starting the database. If 5434 is taken, choose a free port and put a line such as `BEATGRID_DB_PORT=55434` in `.env`. Use the same value in `.env.test` for tests. The development library lives in `~/Music/DJ`. If you already use that folder, check its contents before importing or organizing tracks.

```sh
docker compose up -d --wait db       # wait for PostgreSQL to respond
mix setup                            # dependencies, database, genres and assets
mix beatgrid.init_library            # create the genre, inbox and quarantine folders
mix phx.server                       # http://localhost:4003
```

Mix separates builds by Elixir version, OTP major version and environment. You can also start the server with `iex -S mix phx.server`. Scripts should use the default build path to keep this isolation.

**To update an existing installation**, stop the previous server with `System.stop()` in IEx. With PostgreSQL running, use:

```sh
git pull --ff-only && bin/dev
```

The command uses the asdf versions when available, fetches the dependencies in `mix.lock`, applies pending migrations and starts Phoenix with IEx on port `4003`. To select another available port, use `PORT=4002 bin/dev`. If Hex reports that your personal session expired, renew it with `mix hex.user auth`. Beatgrid's Hex packages are public.

Enter optional credentials in the project’s `.env` and restart the server.

### Tests and quality

```sh
mix test     # Elixir tests with a separate database and simulated providers
mix lint     # format + credo --strict + sobelow + dialyzer
```

To check the analysis without starting the app, use Python with the [audio dependencies](priv/scripts/requirements-audio.txt) and run `python3 priv/scripts/analysis_accuracy_test.py -v`. The test creates synthetic signals in memory and in a temporary directory. It does not read the library or use the database. With `ffmpeg` and `ffprobe` on PATH, it also compares BPM for the same WAV in track, set segment and marker analysis.

A detected beat counts as a hit within 35 ms of its target. Precision measures the share of detections that were correct. Recall measures the share of expected beats found. Each tested section must reach at least 95% on both measures. The test also checks key, silent breaks and entry timing. Choosing an entry on a real recording still requires listening.

#### Compare a recording with listening marks

1. Open [tools/escuta.html](tools/escuta.html) in a browser from the downloaded project. Pick a local recording. The page works offline and starts paused.
2. Listen first. Use the waveform and the 10 ms arrows to adjust the position. Press `E` for the first sustained sound and `B` for each beat you can identify. Pause to fine-tune the marks. Tapping during playback includes your reaction time. Enter the tempo and key if known.
3. Choose **Salvar marcações**. The file `marcacoes.json` identifies the recording by its bytes. Keep it private with the original recording.
4. With the analysis dependencies above, run this from the project directory. Replace both file names with your paths.

```sh
python3 priv/scripts/compare_marks.py "track.wav" "marcacoes.json"
```

Both grids report hits within 35 ms and the offset for each mark in order. Positive means late. The sample measures only the points you marked. The command accepts `--json` and rejects a different recording even if it has the same name.

CI runs `mix hex.audit` separately. If it reports dependency issues or the audit fails, GitHub shows a warning and continues with lint and tests. The local command keeps its original exit status.

### GitHub Releases

To publish an app release, a maintainer runs **Actions → macOS → Run workflow** on `main`. The menu follows published releases. Merging code does not trigger installation. For changes to the menu app itself, quit and replace it in Applications with the latest ZIP.

### Elixir Agent Kit

[Elixir Agent Kit](https://hexdocs.pm/elixir_agent_kit/installation.html) is a Hex dependency for development and tests. After `mix deps.get`, run `mix agent_kit.check` to verify the local references. To update within `~> 1.2`, run `mix deps.update elixir_agent_kit`, review `mix agent_kit.sync --dry-run`, apply with `mix agent_kit.sync` and run the check again.

## Architecture in one note

Domain contexts with dedicated query modules; every external integration is a
behaviour with a real adapter + a Mox mock; heavy jobs run in the background
(Oban) with live PubSub progress; errors are data (`{:ok, _}` /
`{:error, _}`); TDD with a strict quality gate. Details in `docs/playbook/`
and `AGENTS.md`.

## License

[MIT](LICENSE) — free software: use, study, modify and share.

---

A personal project, built for one forró DJ's bag.
