defmodule BeatgridWeb.BoothInstruments do
  @moduledoc """
  Deck and mixer function components for the DJ booth.

  DiscotecagemLive supplies recording and transition state and owns all events.
  Its console hook owns the audio engine and the client-side instrument state;
  these components render the DOM controls and their stable hook-facing IDs.
  """
  use BeatgridWeb, :html
  alias BeatgridWeb.RecordOpening

  import BeatgridWeb.BoothTracks, only: [booth_track_link: 1, version_path: 1, bpm_text: 1]
  import BeatgridWeb.UI

  alias Beatgrid.Library
  alias BeatgridWeb.SetPassages

  @doc "Shows the active record’s automatic FX and the engine-confirmed state of each gesture."
  def show_timeline(assigns) do
    ~H"""
    <section
      id="dj-show-timeline"
      class="dj-show-timeline"
      aria-label="Linha do tempo dos FX de pulso"
    >
      <button
        type="button"
        id="dj-show-toggle"
        class="booth-feedback booth-press"
        aria-label="FX de pulso"
        aria-pressed="false"
        aria-controls="dj-show-cues"
        title="Armar o retorno do grave e o recorte rítmico, independentemente do FX Auto"
        disabled
      >
        <strong>FX de pulso</strong><span data-show-armed>Desarmados</span>
      </button>
      <div id="dj-show-cues" role="status" aria-atomic="true">
        <span data-show-empty hidden></span>
        <ol aria-label="Gestos em ordem de reprodução">
          <li :for={_ <- 1..3} data-show-event hidden>
            <span data-show-state></span>
            <strong data-show-name></strong>
            <span data-show-time></span>
          </li>
        </ol>
      </div>
      <span data-show-clock title="Deck e posição na faixa" hidden></span>
      <div data-show-axis aria-hidden="true" hidden>
        <i :for={_ <- 1..3} data-show-mark hidden></i>
        <i data-show-head></i>
      </div>
      <button
        id="dj-placar-toggle"
        type="button"
        popovertarget="dj-placar"
        title="Placar do set: trocas medidas, silêncios, volume e efeitos na letra, com o motivo de cada lance"
        class="booth-feedback rounded-sm px-2 text-body-sm font-semibold text-ink-secondary hover:text-ink"
      >
        Placar <span id="dj-placar-badge" class="font-mono text-caption" data-sign="0">0</span>
      </button>
      <.placar />
      <button
        id="dj-show-history-toggle"
        type="button"
        popovertarget="dj-show-history"
        class="booth-feedback rounded-sm px-2 text-body-sm font-semibold text-ink-secondary hover:text-ink"
      >
        Histórico <span id="dj-show-history-count" class="font-mono text-caption">0</span>
      </button>
      <button
        id="dj-keys-toggle"
        type="button"
        aria-pressed="false"
        aria-keyshortcuts="?"
        aria-label="Teclas da cabine"
        title="Mostrar as teclas da cabine sobre os controles (?)"
        class="booth-feedback rounded-sm px-2 font-mono text-body-sm font-semibold text-ink-secondary hover:text-ink aria-pressed:bg-primary/10 aria-pressed:text-primary"
      >
        ?
      </button>
      <section
        id="dj-show-history"
        popover
        aria-labelledby="dj-show-history-heading"
        class="rounded-md border border-white/10 bg-surface p-3 text-ink"
      >
        <header class="mb-2 flex items-center justify-between gap-3">
          <h3 id="dj-show-history-heading" class="text-body-lg font-semibold">Histórico da sessão</h3>
          <button
            type="button"
            popovertarget="dj-show-history"
            popovertargetaction="hide"
            aria-label="Fechar histórico"
            class="grid size-7 place-items-center rounded-sm text-ink-muted hover:text-ink"
          >
            <span class="hero-x-mark size-4" aria-hidden="true"></span>
          </button>
        </header>
        <p data-history-empty class="text-body-sm text-ink-muted">
          Nenhum efeito ou passagem executado.
        </p>
        <ol aria-label="Eventos mais recentes primeiro" tabindex="0"></ol>
        <template>
          <li>
            <time></time>
            <div class="min-w-0">
              <strong data-history-name class="text-body font-semibold"></strong>
              <span data-history-state class="ml-1 text-caption text-ink-muted"></span>
              <p data-history-record class="break-words text-body-sm text-ink-secondary"></p>
            </div>
            <span data-history-position title="Posição na faixa de origem"></span>
          </li>
        </template>
      </section>
    </section>
    """
  end

  # The Placar panel: client-owned (placar_view.js fills it), floating at the top right
  # until closed, so the DJ can keep it open while playing.
  defp placar(assigns) do
    ~H"""
    <section
      id="dj-placar"
      popover="manual"
      phx-update="ignore"
      aria-labelledby="dj-placar-heading"
      class="booth-placar"
    >
      <header class="booth-placar-head">
        <h3 id="dj-placar-heading">Placar do set</h3>
        <span class="text-caption text-ink-muted">
          <span data-placar-air class="font-mono tabular-nums">0:00</span> no ar
        </span>
        <button
          type="button"
          popovertarget="dj-placar"
          popovertargetaction="hide"
          aria-label="Fechar placar"
          class="grid size-7 place-items-center rounded-sm text-ink-muted hover:text-ink"
        >
          <span class="hero-x-mark size-4" aria-hidden="true"></span>
        </button>
      </header>
      <dl class="booth-placar-totals">
        <div>
          <dt>Saldo</dt>
          <dd data-placar-saldo data-sign="0">0</dd>
        </div>
        <div>
          <dt>Por minuto</dt>
          <dd data-placar-rate>—</dd>
        </div>
        <div>
          <dt>Lances</dt>
          <dd class="booth-placar-count">
            <span data-placar-good>0</span><span aria-hidden="true"> / </span><span data-placar-bad>0</span>
            <span class="sr-only">bons e ruins</span>
          </dd>
        </div>
      </dl>
      <figure class="booth-placar-chart" aria-label="Saldo acumulado ao longo do set">
        <svg viewBox="0 0 600 100" preserveAspectRatio="none" aria-hidden="true">
          <line data-placar-zero x1="0" x2="600" y1="50" y2="50" />
          <path data-placar-line d="" />
        </svg>
      </figure>
      <div role="group" aria-label="Filtrar lances" class="booth-placar-filters">
        <button
          :for={
            {key, label} <- [
              {"todos", "Todos"},
              {"bons", "Bons"},
              {"ruins", "Ruins"},
              {"Troca", "Troca"},
              {"Silêncio", "Silêncio"},
              {"Volume", "Volume"},
              {"Efeito", "Efeito"}
            ]
          }
          type="button"
          data-filter={key}
          aria-pressed={to_string(key == "todos")}
          class="booth-feedback"
        >
          {label}
        </button>
      </div>
      <p data-placar-empty class="text-body-sm text-ink-muted">
        Nenhum lance ainda. Trocas medidas na pista e efeitos que você soltar na letra entram aqui.
      </p>
      <p data-placar-filter-empty hidden role="status" class="text-body-sm text-ink-muted">
        Nenhum lance neste filtro. Selecione Todos para ver os lances do set.
      </p>
      <ol aria-label="Lances, mais recentes primeiro" tabindex="0"></ol>
      <template>
        <li>
          <time></time>
          <strong data-points data-sign="0"></strong>
          <span class="min-w-0">
            <span data-reason class="block"></span>
            <span class="block truncate text-caption text-ink-muted">
              <span data-source class="font-semibold text-ink-secondary"></span>
              · <span data-where></span>
            </span>
          </span>
        </li>
      </template>
      <footer class="booth-placar-foot">
        <%!-- placar_view.js writes the criteria from the scoring table (placar.js CRITERIA). --%>
        <p data-placar-criteria></p>
        <button type="button" data-placar-clear class="booth-feedback">Zerar</button>
      </footer>
    </section>
    """
  end

  attr :d, :string, required: true
  attr :track, :map, default: nil
  attr :lyrics, :list, default: []
  attr :set_id, :string, default: nil
  attr :active, :boolean, default: false
  attr :accent, :string, required: true
  attr :ambiguous?, :boolean, default: false, doc: "another recording has the same name"

  @doc "Renders a deck’s recording identity and client-owned playback controls."
  def deck_panel(assigns) do
    eff = assigns.track && Library.effective(assigns.track)

    assigns =
      assign(assigns,
        bpm: eff && eff.bpm,
        camelot: eff && eff.camelot,
        voice: assigns.track && voice_span(assigns.lyrics, assigns.track.duration_ms)
      )

    ~H"""
    <section
      id={"dj-deck-#{@d}"}
      aria-labelledby={"dj-deck-label-#{@d}"}
      class="booth-deck-face min-w-0 rounded-xl border transition-colors"
      data-active={to_string(@active)}
      style={"--deck-accent:#{@accent}"}
    >
      <header class="booth-deck-header">
        <div class="flex min-w-0 items-center justify-between gap-2">
          <h2
            id={"dj-deck-label-#{@d}"}
            class="booth-deck-name shrink-0 text-body font-bold uppercase tracking-wider"
          >
            Deck {String.upcase(@d)}
          </h2>
          <a
            id={"dj-opening-#{@d}"}
            phx-update="ignore"
            hidden
            target="_blank"
            rel="noopener"
            class="booth-feedback mr-auto truncate rounded-sm px-1 py-1 font-mono text-body-sm text-ink-secondary underline underline-offset-2 hover:text-primary data-[review=true]:text-amber"
          ></a>
          <div
            :if={@track}
            data-mixing-only
            class="flex min-w-0 flex-wrap items-center justify-end gap-x-2 gap-y-1"
          >
            <span class="font-mono text-caption text-ink-secondary" title="BPM original">
              {bpm_text(@bpm)} BPM orig.
            </span>
            <.camelot_seal value={@camelot} />
            <span
              :if={@track.rating}
              class="font-mono text-caption font-bold"
              style={"color:#{rating_color(@track.rating)}"}
              title="Nota"
            >
              {@track.rating}
            </span>
            <button
              type="button"
              phx-click="eject_deck"
              phx-value-deck={@d}
              disabled={@active}
              aria-label={"Ejetar deck #{String.upcase(@d)}"}
              title="Ejetar o deck (só quando parado)"
              class="booth-feedback flex h-6 w-6 shrink-0 items-center justify-center rounded-md text-ink-muted hover:bg-white/5 hover:text-coral disabled:cursor-not-allowed disabled:opacity-40"
            >
              <span class="hero-x-mark pointer-events-none size-4" aria-hidden="true" />
            </button>
          </div>
        </div>
        <div :if={@track} class="booth-deck-record flex min-w-0 items-start gap-2">
          <.cover src={cover_src(@track)} artist={@track.tag_artist} size={40} />
          <div class="booth-deck-track min-w-0 flex-1" title={@track.rel_path}>
            <.booth_track_link track={@track} set_id={@set_id} emphasis />
            <p class="break-words text-body-sm leading-tight text-ink-muted [overflow-wrap:anywhere]">
              {@track.tag_artist || "—"}
            </p>
            <.version_path :if={@ambiguous?} track={@track} class="mt-0.5" />
          </div>
        </div>
        <div :if={!@track} class="booth-deck-track flex flex-col justify-center gap-1">
          <p class="text-body-lg font-semibold text-ink-secondary">Sem faixa</p>
          <p data-mixing-only class="text-body-sm text-ink-muted">
            Carregue uma faixa da fila ou biblioteca.
          </p>
        </div>
        <%!-- The readings wrap and scroll in their own box; the lyrics toggle keeps the row's end. --%>
        <div
          data-mixing-only
          class="booth-deck-meta flex min-w-0 items-center gap-x-3 text-caption text-ink-muted"
        >
          <div class="booth-deck-readings flex min-w-0 flex-1 flex-wrap items-center gap-x-3 gap-y-1">
            <span class="shrink-0" data-meta-wide>
              Duração
              <span class="font-mono text-ink-secondary">
                {if @track && @track.duration_ms, do: format_ms(@track.duration_ms), else: "—"}
              </span>
            </span>
            <span
              class="shrink-0 font-mono text-ink-secondary"
              title="Loudness integrado da faixa"
            >
              {if @track && @track.loudness_lufs,
                do: format_lufs(@track.loudness_lufs),
                else: "LUFS —"}
            </span>
            <%!-- Where transitions breathe: everything outside this span has no voice. --%>
            <span
              :if={@voice}
              id={"dj-voice-#{@d}"}
              class="booth-deck-voice shrink-0"
              title={@voice.title}
            >
              <span aria-hidden="true">
                Voz <span class="font-mono text-ink-secondary">{@voice.text}</span>
              </span>
              <span class="sr-only">{@voice.title}</span>
            </span>
            <.folder_badge :if={@track && @track.genre_folder} folder={@track.genre_folder} />
          </div>
          <span :if={@track && @lyrics == []} class="shrink-0" title="Sem letra transcrita">
            Letra <span class="font-mono text-ink-secondary" aria-hidden="true">—</span>
            <span class="sr-only">não transcrita</span>
          </span>
          <%!-- The list floats over the deck so loading or opening it never moves Play/Cue (A Mesa). --%>
          <details
            :if={@track && @lyrics != []}
            id={"dj-lyrics-#{@d}"}
            phx-mounted={JS.ignore_attributes("open")}
            class="booth-deck-lyrics shrink-0"
          >
            <%!-- 24px to press inside a 21px row: the negative margin keeps the row's height. --%>
            <summary class="-my-0.5 flex h-6 cursor-pointer items-center gap-1 rounded-xs px-1 hover:text-ink">
              Letra
              <span class="font-mono text-ink-secondary">
                {length(@lyrics)} {if length(@lyrics) == 1, do: "linha", else: "linhas"}
              </span>
              <.icon name="hero-chevron-down" class="booth-lyrics-chevron size-3" />
            </summary>
            <div class="booth-lyrics-sheet absolute inset-x-0 top-full z-20 mt-1 rounded-md border border-white/10 bg-surface p-1 shadow-[var(--shadow-elevated)]">
              <%!-- The voice reading's hover text, where a keyboard reaches it. --%>
              <p class="px-1 text-caption text-ink-muted">{@voice.title}</p>
              <p class="booth-lyrics-hint px-1 pb-1 text-caption text-ink-faint">
                Clique numa linha para posicionar o deck parado. <kbd>,</kbd>
                <kbd>.</kbd> andam pela letra.
              </p>
              <ol
                class="relative max-h-36 overflow-y-auto"
                aria-label={"Letra do deck #{String.upcase(@d)}"}
              >
                <li :for={line <- @lyrics}>
                  <button
                    type="button"
                    data-lyric-ms={line["ms"]}
                    class="flex min-h-6 w-full min-w-0 items-baseline gap-2 rounded-xs px-1 py-1 text-left hover:bg-white/5"
                  >
                    <span class="shrink-0 font-mono text-caption tabular-nums text-ink-muted">
                      {format_ms(line["ms"])}
                    </span>
                    <span class="min-w-0 text-body-sm text-ink-secondary">{line["label"]}</span>
                  </button>
                </li>
              </ol>
            </div>
          </details>
        </div>
      </header>

      <div id={"dj-client-#{@d}"} phx-update="ignore" class="booth-deck-client">
        <div class="booth-deck-instrument">
          <div
            id={"dj-jog-#{@d}"}
            data-mixing-only
            class="booth-deck-jog relative cursor-grab touch-none select-none active:cursor-grabbing"
            title="Arraste o jog para buscar ou fazer scratch"
          >
            <div
              id={"dj-jogring-#{@d}"}
              class="absolute inset-0 rounded-full"
              style={"background:conic-gradient(#{@accent} 0deg, rgba(255,255,255,.06) 0deg)"}
            >
            </div>
            <%!-- the effect's clock: four marks charge up to the word, then the tail drains --%>
            <svg
              id={"dj-fxring-#{@d}"}
              class="booth-fx-ring"
              viewBox="0 0 100 100"
              data-mode="idle"
              aria-hidden="true"
            >
              <path
                :for={
                  {n, arc} <- [
                    {1, "M13.23 19.15A48 48 0 0 1 28.21 7.23"},
                    {2, "M31.24 5.82A48 48 0 0 1 48.32 2.03"},
                    {3, "M51.68 2.03A48 48 0 0 1 68.76 5.82"},
                    {4, "M71.79 7.23A48 48 0 0 1 86.77 19.15"}
                  ]
                }
                data-mark={n}
                data-on="false"
                d={arc}
              />
              <circle data-tail cx="50" cy="50" r="48" pathLength="100" transform="rotate(-90 50 50)" />
            </svg>
            <div
              class="absolute inset-[4px] overflow-hidden rounded-full border border-white/10"
              style="background:repeating-radial-gradient(circle at 50% 50%, #14161d 0px, #14161d 2px, #0e0f15 2px, #0e0f15 5px)"
            >
              <%!-- o disquinho: capa (ou iniciais) girando junto com o áudio/scratch --%>
              <div
                id={"dj-vinyl-#{@d}"}
                class="absolute left-1/2 top-1/2 booth-deck-vinyl overflow-hidden rounded-full border border-white/15"
                style="transform:translate(-50%,-50%);box-shadow:inset 0 0 6px rgba(0,0,0,.6);will-change:transform"
              >
                <div
                  id={"dj-vinyl-face-#{@d}"}
                  class="flex size-full items-center justify-center text-[13px] font-bold text-white/90"
                  style="background:linear-gradient(135deg,#1a1c24,#0e0f15)"
                >
                </div>
                <img
                  id={"dj-vinyl-img-#{@d}"}
                  alt=""
                  class="absolute inset-0 size-full object-cover"
                  style="display:none"
                />
                <span class="pointer-events-none absolute left-1/2 top-[3px] size-1 -translate-x-1/2 rounded-full bg-white/70"></span>
              </div>
              <%!-- furo central do vinil (estático) --%>
              <div class="pointer-events-none absolute left-1/2 top-1/2 size-1.5 -translate-x-1/2 -translate-y-1/2 rounded-full bg-black/80 ring-1 ring-white/25">
              </div>
            </div>
            <%!-- a legenda no jog: o nome do efeito enquanto ele soa, a voz sobre a banda
                 (os botões e o feed já anunciam o efeito a quem não vê) --%>
            <div id={"dj-fxcaption-#{@d}"} class="booth-fx-caption" aria-hidden="true" hidden>
              <span data-caption-voz hidden></span>
              <span data-caption-banda hidden></span>
            </div>
          </div>
          <div class="booth-deck-readout min-w-0">
            <div class="booth-deck-measures">
              <div class="booth-deck-bpm min-w-0">
                <span class="booth-deck-readout-label">BPM ao vivo</span>
                <span id={"dj-jogbpm-#{@d}"} class="booth-deck-tempo booth-deck-readout-number"></span>
              </div>
              <div class="min-w-0 text-right">
                <span class="booth-deck-readout-label">Restante</span>
                <span id={"dj-rem-#{@d}"} class="booth-deck-readout-number">−0:00</span>
              </div>
            </div>
            <div
              data-mixing-only
              class="flex min-w-0 flex-wrap items-center justify-between gap-x-1 font-mono text-caption text-ink-muted"
            >
              <span
                id={"dj-target-#{@d}"}
                class="min-w-[10ch] shrink-0 data-[matched=true]:text-green"
                title="Andamento escolhido no outro deck para o SYNC"
              ></span>
              <span class="shrink-0">Decorrido <span id={"dj-el-#{@d}"}>0:00</span></span>
            </div>
            <div
              id={"dj-filter-response-#{@d}"}
              data-mixing-only
              data-engaged="false"
              class="booth-filter-response"
              aria-hidden="true"
              title="Resposta do filtro manual"
            >
              <svg viewBox="0 0 48 13" aria-hidden="true" focusable="false">
                <path class="booth-filter-axis" d="M0 11.5H48" />
                <path data-filter-curve d="M0 2H48" />
              </svg>
              <span data-filter-label>Filtro aberto</span>
              <span data-filter-frequency></span>
              <span data-filter-key><kbd>0</kbd> zera</span>
            </div>
            <span
              id={"dj-pitch-wait-#{@d}"}
              data-mixing-only
              class="font-sans text-caption font-medium text-amber empty:hidden"
            ></span>
          </div>
          <div class="booth-deck-transport">
            <button
              id={"dj-cue-#{@d}"}
              type="button"
              aria-label={"Cue do deck #{String.upcase(@d)}"}
              aria-pressed="false"
              title="Com a faixa pausada, marque o cue. Segure para ouvir e solte para voltar. Aperte Play enquanto segura para continuar tocando."
              class="booth-feedback booth-deck-key booth-deck-cue border-white/15 bg-input text-ink-secondary hover:border-amber/50 hover:text-amber"
            >
              <span class="pointer-events-none">Cue</span>
            </button>
            <button
              id={"dj-play-#{@d}"}
              type="button"
              title="Tocar / pausar"
              aria-label={"Reprodução do deck #{String.upcase(@d)}"}
              aria-pressed="false"
              class="booth-feedback booth-deck-key booth-deck-play"
            >
              <span
                id={"dj-playicon-#{@d}"}
                aria-hidden="true"
                class="hero-play-solid size-5 pointer-events-none"
              />
            </button>
            <button
              id={"dj-sync-#{@d}"}
              data-mixing-only
              type="button"
              aria-label={"Sync do deck #{String.upcase(@d)}"}
              aria-describedby={"dj-pitch-wait-#{@d}"}
              title="Igualar o BPM ao outro deck (até ±8%). Use a borda do jog para encaixar as batidas."
              class="booth-feedback booth-deck-key border-white/15 bg-input text-ink-secondary hover:border-green/50 hover:text-green"
            >
              <span class="pointer-events-none">Sync</span>
            </button>
          </div>
          <div data-mixing-only class="booth-deck-pitch">
            <span class="text-caption font-semibold uppercase tracking-wider text-ink-muted">Pitch</span>
            <div class="booth-deck-pitch-well">
              <input
                id={"dj-pitch-#{@d}"}
                type="range"
                min="0"
                max="100"
                step="0.25"
                value="50"
                aria-label={"Pitch do deck #{String.upcase(@d)}"}
                aria-describedby={"dj-pitch-wait-#{@d}"}
                class="booth-deck-pitch-slider w-5 cursor-pointer appearance-none bg-transparent"
                style={"writing-mode:vertical-lr;direction:rtl;accent-color:#{@accent}"}
              />
            </div>
            <span id={"dj-pitchlab-#{@d}"} class="font-mono text-body-sm text-ink-secondary">0.0%</span>
            <button
              id={"dj-vinil-#{@d}"}
              type="button"
              aria-label={"Modo vinil do deck #{String.upcase(@d)}"}
              data-on="false"
              title="Modo vinil: o pitch passa a mudar a afinação (tom) junto com o tempo"
              class="booth-feedback booth-deck-vinil h-6 rounded-md border border-white/10 bg-input px-1.5 text-caption font-bold uppercase tracking-wider text-ink-muted hover:text-ink"
            >
              Vinil
            </button>
          </div>
        </div>
      </div>
    </section>
    """
  end

  attr :d, :string, required: true
  attr :accent, :string, required: true

  @doc """
  The deck's pads, under the deck they play: hot cues, loops and the one-click
  effects. Owned by the client like the deck face (ids are the hooks' contract).
  """
  def deck_pads(assigns) do
    ~H"""
    <section
      id={"dj-padbank-#{@d}"}
      class="booth-pads"
      data-deck={@d}
      style={"--deck-accent:#{@accent}"}
      aria-label={"Pads do deck #{String.upcase(@d)}"}
    >
      <div id={"dj-pads-client-#{@d}"} phx-update="ignore" class="booth-pads-client">
        <div class="booth-pads-modes">
          <div
            role="tablist"
            aria-label={"Modo dos pads do deck #{String.upcase(@d)}"}
            class="booth-pad-tabs"
          >
            <button
              :for={{mode, label} <- [{"cues", "Cues"}, {"loop", "Loop"}, {"fx", "FX"}]}
              id={"dj-padmode-#{@d}-#{mode}"}
              type="button"
              role="tab"
              data-pad-mode={mode}
              aria-selected={to_string(mode == "fx")}
              aria-controls={
                if mode == "loop", do: "dj-loops-#{@d}", else: "dj-padpanel-#{@d}-#{mode}"
              }
              tabindex={if mode == "fx", do: "0", else: "-1"}
              class="booth-feedback booth-pads-mode"
            >
              {label}
            </button>
          </div>
          <fieldset
            id={"dj-loopstrip-#{@d}"}
            disabled
            class="booth-loop-strip"
            aria-label={"Loop rápido do deck #{String.upcase(@d)}"}
          >
            <button
              id={"dj-loophalf-#{@d}"}
              type="button"
              class="booth-feedback"
              title="Metade da duração"
              aria-label={"Reduzir o loop do deck #{String.upcase(@d)} pela metade"}
            >÷2</button>
            <button
              id={"dj-quickloop-#{@d}"}
              type="button"
              class="booth-feedback booth-loop-toggle"
              aria-pressed="false"
              aria-label={"Iniciar loop de 4 tempos no deck #{String.upcase(@d)}"}
            >
              <span data-loop-action-label>Loop</span>
              <span data-loop-length>4</span>
            </button>
            <button
              id={"dj-loopdouble-#{@d}"}
              type="button"
              class="booth-feedback"
              title="Dobro da duração"
              aria-label={"Dobrar o loop do deck #{String.upcase(@d)}"}
            >×2</button>
          </fieldset>
          <button
            id={"dj-markcue-#{@d}"}
            type="button"
            disabled
            title="Marcar um cue na posição atual da agulha"
            aria-label={"Marcar cue na posição do deck #{String.upcase(@d)}"}
            class="booth-feedback booth-pads-mark"
          >
            <span class="hero-map-pin size-4" aria-hidden="true"></span>
            <span class="booth-mark-label">Marcar</span>
          </button>
        </div>

        <div
          id={"dj-padpanel-#{@d}-cues"}
          role="tabpanel"
          aria-labelledby={"dj-padmode-#{@d}-cues"}
          class="booth-pad-grid"
          hidden
        >
          <button
            :for={n <- 1..8}
            id={"dj-pad-#{@d}-#{n}"}
            type="button"
            disabled
            title={"Hot cue #{n}"}
            class="booth-feedback booth-pad"
          >
            <span class="sr-only">Hot cue {n} do deck {String.upcase(@d)} · </span>
            <span id={"dj-padlab-#{@d}-#{n}"} class="min-w-0 truncate">—</span>
          </button>
        </div>

        <fieldset
          id={"dj-loops-#{@d}"}
          role="tabpanel"
          aria-labelledby={"dj-padmode-#{@d}-loop"}
          disabled
          class="booth-pad-grid"
          hidden
        >
          <button
            :for={beats <- [1, 2, 4, 8]}
            id={"dj-loop-#{@d}-#{beats}"}
            type="button"
            aria-pressed="false"
            aria-label={"Loop de #{beats} #{if beats == 1, do: "tempo", else: "tempos"} no deck #{String.upcase(@d)}"}
            title={"Loop de #{beats} #{if beats == 1, do: "tempo", else: "tempos"}"}
            class="booth-feedback booth-pad booth-pad-loop"
          >
            {beats}
          </button>
          <button
            id={"dj-loop-#{@d}-0.5"}
            type="button"
            aria-pressed="false"
            aria-label={"Loop de meio tempo no deck #{String.upcase(@d)}"}
            title="Loop de meio tempo"
            class="booth-feedback booth-pad booth-pad-loop"
          >
            ½
          </button>
          <button
            :for={
              {action, label, title} <- [
                {"half", "Metade", "Corta o loop ativo pela metade"},
                {"double", "Dobrar", "Dobra o loop ativo, se couber até o fim da faixa"},
                {"reloop", "Reloop", "Liga de novo o último loop e volta ao começo dele"}
              ]
            }
            id={"dj-loopctl-#{@d}-#{action}"}
            type="button"
            data-loop-action={action}
            aria-label={"#{label} — #{title} — deck #{String.upcase(@d)}"}
            title={title}
            class="booth-feedback booth-pad booth-pad-loopctl"
          >
            {label}
          </button>
        </fieldset>

        <div
          id={"dj-padpanel-#{@d}-fx"}
          role="tabpanel"
          aria-labelledby={"dj-padmode-#{@d}-fx"}
          class="booth-pad-fx"
        >
          <div
            id={"dj-throws-#{@d}"}
            role="group"
            aria-label={"Efeitos de um clique do deck #{String.upcase(@d)}"}
            class="booth-deck-hotcues booth-deck-throws"
          >
            <span class="booth-deck-bank-label" aria-hidden="true">FX</span>
            <.throw_button
              :for={
                {kind, key, label, name, title} <- [
                  {"eco", "E", "Eco voz", "Eco na voz",
                   "Eco na última palavra da próxima linha da letra. Sem letra por perto, entra na próxima batida. Segure para escolher quantos tempos; toque de novo para cancelar."},
                  {"salao", "S", "Salão", "Salão",
                   "Cauda de reverb na última palavra da próxima linha. A zabumba segue seca. Segure para escolher quantos tempos; toque de novo para cancelar."},
                  {"radio", "R", "Rádio", "Rádio",
                   "Som de rádio até a voz entrar ou a frase virar, e abre devagar no último tempo. Segure para escolher quantos tempos; toque de novo para cancelar."}
                ]
              }
              d={@d}
              kind={kind}
              key={key}
              label={label}
              name={name}
              title={title}
            />
            <span aria-hidden="true"></span>
            <.throw_button
              :for={
                {kind, key, label, name, title} <- [
                  {"plateia", "P", "Plateia", "Plateia",
                   "Abaixa a voz na próxima linha cantada (de preferência o refrão) para o salão cantar junto. A zabumba e a sanfona seguem. Segure para escolher quantos tempos; toque de novo para cancelar."},
                  {"subida", "U", "Subida", "Subida",
                   "Corta os graves aos poucos até a virada da próxima frase e solta tudo no um. Segure para escolher quantos tempos de subida; toque de novo para cancelar."},
                  {"pingpong", "G", "Ping-pong", "Ping-pong",
                   "Eco que alterna esquerda e direita na última palavra da próxima linha. Segure para escolher quantos tempos; toque de novo para cancelar."}
                ]
              }
              d={@d}
              kind={kind}
              key={key}
              label={label}
              name={name}
              title={title}
            />
            <div
              id={"dj-blocks-#{@d}"}
              role="group"
              aria-label={"Quantos tempos o efeito dura no deck #{String.upcase(@d)}"}
              class="booth-blocks booth-disclosure"
              hidden
            >
              <span class="booth-blocks-title" data-blocks-title></span>
              <button
                :for={beats <- [1, 2, 4, 8, 16]}
                type="button"
                data-beats={beats}
                data-recommended="false"
                class="booth-feedback booth-blocks-cell"
              >
                {beats}
              </button>
            </div>
          </div>
        </div>
        <div class="booth-fx-under">
          <div class="booth-fx-readout">
            <p id={"dj-repeat-preview-#{@d}"} class="booth-repeat-preview"></p>
            <div
              class="booth-now"
              role="group"
              aria-label={"Efeitos soando no deck #{String.upcase(@d)}"}
            >
              <span class="booth-now-auto">Auto</span>
              <strong id={"dj-now-auto-#{@d}"} hidden></strong>
              <span class="booth-now-hand">Manual</span>
              <strong id={"dj-now-hand-#{@d}"} hidden></strong>
            </div>
            <p
              id={"dj-fxfeed-#{@d}"}
              role="status"
              aria-live="polite"
              data-show="false"
              data-tone="info"
              class="booth-fx-feed"
            >
            </p>
          </div>
          <%!-- a pauta: o próximo efeito parado em cima, o roteiro deslizando até a agulha embaixo
               (pauta_view.js escreve tudo; os títulos do Auto e da sensibilidade vêm de fx_booth.js) --%>
          <div
            id={"dj-pauta-#{@d}"}
            role="group"
            tabindex="-1"
            aria-label={"Pauta de efeitos do deck #{String.upcase(@d)}: o roteiro do FX Auto chegando à agulha"}
            aria-keyshortcuts="N"
            class="booth-pauta"
          >
            <div class="booth-pauta-head">
              <p class="booth-pauta-next" data-pauta-next hidden>
                <span class="booth-pauta-next-label">Próximo</span>
                <strong data-next-name></strong>
                <span class="booth-pauta-next-count" data-next-count></span>
                <span class="booth-pauta-next-line" data-next-line></span>
              </p>
              <button
                type="button"
                data-decision-open
                aria-label="Por que aqui? Ver a decisão do FX Auto neste trecho"
                title="Por que aqui? Ver a decisão do FX Auto neste trecho"
                aria-haspopup="dialog"
                aria-controls={"dj-pauta-decision-#{@d}"}
                class="booth-pauta-inspect shrink-0 rounded-sm font-semibold text-ink-secondary hover:text-ink"
              >
                <span class="hero-information-circle size-4" aria-hidden="true"></span>
                <span class="booth-pauta-inspect-label">Por que aqui?</span>
              </button>
              <p class="booth-pauta-tally">
                FX Auto tocou <span id={"dj-copilot-count-#{@d}"} data-on="false"></span>
              </p>
            </div>
            <span class="booth-pauta-name" aria-hidden="true">Voz</span>
            <div class="booth-pauta-lane" data-lane="voz"></div>
            <span class="booth-pauta-name" aria-hidden="true">Banda</span>
            <div class="booth-pauta-lane" data-lane="banda"></div>
            <p class="booth-pauta-empty" data-pauta-empty>Carregue uma faixa para ver o roteiro.</p>
            <section
              id={"dj-pauta-decision-#{@d}"}
              popover="manual"
              role="dialog"
              aria-labelledby={"dj-pauta-decision-title-#{@d}"}
              data-decision-panel
              class="booth-placar overflow-y-auto text-body text-ink"
            >
              <header class="booth-placar-head">
                <h3 id={"dj-pauta-decision-title-#{@d}"} data-decision-title></h3>
                <button
                  type="button"
                  data-decision-close
                  class="rounded-sm px-2 py-1 text-ink-secondary"
                >
                  Fechar
                </button>
              </header>
              <div data-decision-body class="space-y-2 text-body-sm text-ink-secondary"></div>
              <button
                type="button"
                data-decision-action
                hidden
                class="self-start rounded-sm border border-strong px-2 py-1 font-semibold text-ink"
              >
                Retirar do roteiro
              </button>
            </section>
          </div>
        </div>
      </div>
    </section>
    """
  end

  attr :d, :string, required: true
  attr :kind, :string, required: true
  attr :key, :string, required: true
  attr :label, :string, required: true
  attr :name, :string, required: true
  attr :title, :string, required: true

  # One one-click effect: tap arms its suggested block, hold opens the blocks.
  defp throw_button(assigns) do
    ~H"""
    <button
      id={"dj-throw-#{@d}-#{@kind}"}
      type="button"
      data-throw={@kind}
      data-name={@label}
      data-state="off"
      aria-pressed="false"
      aria-label={"#{@name} no deck #{String.upcase(@d)}"}
      aria-keyshortcuts={"#{@key} Shift+#{@key}"}
      aria-expanded="false"
      aria-controls={"dj-blocks-#{@d}"}
      title={"#{@title} Tecla #{@key} no deck no ar; Shift+#{@key} no outro."}
      class="booth-feedback booth-throw"
    >
      {@label}
    </button>
    """
  end

  attr :deck, :string, required: true
  attr :accent, :string, required: true

  # The channel's own processing, beside its fader as on a hardware mixer.
  defp mix_knobs(assigns) do
    ~H"""
    <div
      class="dj-mix-knobs"
      data-channel={@deck}
      role="group"
      aria-label={"Efeitos de canal do deck #{String.upcase(@deck)}"}
    >
      <.knob
        id={"dj-filter-#{@deck}"}
        response={"dj-filter-response-#{@deck}"}
        label="Filtro"
        aria_label={"Filtro do deck #{String.upcase(@deck)}"}
        accent={@accent}
        min={-100}
        max={100}
        value={0}
        size={30}
        bipolar={true}
        title="À esquerda corta agudos, à direita corta graves. Duplo clique ou tecla 0 com foco para voltar ao centro."
      />
      <.knob
        id={"dj-echofx-#{@deck}"}
        label="Eco"
        aria_label={"Eco do deck #{String.upcase(@deck)}"}
        accent={@accent}
        min={0}
        max={100}
        value={0}
        size={30}
        title="Abre o delay sincronizado ao BPM da faixa"
      />
      <.knob
        id={"dj-tom-#{@deck}"}
        label="Tom"
        aria_label={"Tom do deck #{String.upcase(@deck)}"}
        accent={@accent}
        min={-100}
        max={100}
        value={0}
        size={30}
        bipolar={true}
        title="Tom (EQ): à esquerda realça grave e abafa agudo, à direita o contrário — duplo clique zera"
      />
    </div>
    """
  end

  attr :hint, :map, default: nil
  attr :hint_deck, :string, default: nil
  attr :hint_position, :integer, default: nil
  attr :standby, :map, default: nil
  attr :empty_hint_label, :string, required: true

  @doc """
  The Próxima card: the first question of every passage, at the head of the Passagem.
  Opens to the recording's details, its transition and whether the voices cross.
  """
  def next_card(assigns) do
    assigns = assign(assigns, :choruses, reviewed_choruses(assigns.hint, assigns.hint_deck))

    ~H"""
    <details
      :if={@hint}
      id="dj-next-card"
      data-mixing-only
      class="dj-mix-next dj-passage-next relative"
    >
      <summary
        class="grid h-full cursor-pointer list-none content-center rounded-sm"
        title="Ver detalhes da próxima faixa"
      >
        <span class="flex items-center justify-between gap-1">
          <span data-next="deck" class="text-caption font-semibold text-amber">
            Próxima · {if @hint_deck,
              do: "Deck #{String.upcase(@hint_deck)}",
              else: "Aguardando deck"}
          </span>
          <.icon name="hero-chevron-up-micro" class="dj-mix-caret size-3 shrink-0 text-ink-muted" />
        </span>
        <span class="block truncate text-body font-semibold text-ink">
          <RecordOpening.source track={@hint.track} />
          <span data-next="title">{@hint.track.tag_title || @hint.track.filename}</span>
        </span>
        <span class="flex items-baseline justify-between gap-1">
          <span id="dj-countdown-wrap" phx-update="ignore" class="dj-mix-countdown min-w-0 truncate">
            <span id="dj-countdown">—</span>
          </span>
          <span
            :if={@hint.transition && @hint.transition["type"]}
            id="dj-next-kind"
            class="ml-auto mr-1.5 shrink-0 text-caption font-semibold text-ink-secondary"
            title="Transição planejada — a tecla T dispara esta"
          >
            {if @hint.transition["breather"], do: "Respiro · "}{transition_label(
              @hint.transition["type"]
            )}
          </span>
          <.hint_voices clash={@hint[:voice_clash]} />
        </span>
      </summary>
      <div class="dj-mix-next-detail space-y-1 rounded-md border border-white/10 bg-surface-2 p-2 shadow-elevated">
        <p data-next="title" class="text-body-lg font-semibold text-ink [overflow-wrap:anywhere]">
          {@hint.track.tag_title || @hint.track.filename}
        </p>
        <p data-next="artist" class="text-body-sm text-ink-secondary [overflow-wrap:anywhere]">
          {@hint.track.tag_artist || "—"}
        </p>
        <.version_path track={@hint.track} />
        <p class="text-caption text-amber">
          {if @hint_position, do: "Fila ##{@hint_position}", else: "Faixa avulsa"} ·
          <span :if={@hint.transition && @hint.transition["breather"]}>Respiro ·</span>
          {transition_label(@hint.transition && @hint.transition["type"])}
        </p>
        <div :if={@choruses != []} data-chorus-recording={@hint.track.id} class="space-y-1">
          <p class="text-body-sm text-ink-secondary">
            Com o Auto de transições desligado, prepare um tempo antes do refrão e use Corte na hora da troca.
          </p>
          <div class="flex flex-wrap gap-1">
            <button
              :for={ms <- @choruses}
              type="button"
              data-chorus-cue={ms}
              class="booth-feedback rounded-sm border border-white/10 bg-input px-2 py-1.5 text-body-sm font-semibold text-ink-secondary hover:text-ink"
            >
              Preparar refrão <span class="font-mono">{format_ms(ms)}</span>
            </button>
            <button
              type="button"
              data-chorus-cue="reset"
              class="booth-feedback rounded-sm px-2 py-1.5 text-body-sm text-ink-secondary hover:text-ink"
            >
              Restaurar entrada
            </button>
          </div>
        </div>
        <p :if={!@hint.transition} class="text-body-sm text-ink-muted">
          Em sequência. A próxima faixa entra no fim da gravação, sem mistura antecipada.
        </p>
        <p :if={@hint.transition} class="text-body-sm text-ink-muted">
          {@hint.transition["reason"] || "O DJ escolheu esta transição para o par."}
        </p>
        <p
          :if={@hint.transition && @hint.transition["timing_reason"]}
          data-timing-reason
          class="text-body-sm text-ink-secondary"
        >
          {@hint.transition["timing_reason"]}
        </p>
        <p
          :if={@hint.transition && @hint.transition["vocal_unavailable"]}
          class="text-body-sm text-ink-muted"
        >
          O corte vocal salvo perdeu o encaixe. Ele precisa da mesma frase nos pontos atuais deste par.
        </p>
        <p
          :if={@hint.transition && @hint.transition["alternative_type"]}
          data-alternative-type
          class="text-body-sm text-ink-muted"
        >
          Alternativa descartada · {transition_label(@hint.transition["alternative_type"])} antes do fim.
        </p>
        <SetPassages.voice_clash
          :if={@hint[:voice_clash]}
          clash={@hint.voice_clash}
          id="dj-next-voices"
          expanded
        />
        <details :if={@hint[:transition_options]} id="dj-technique-options" class="text-body-sm">
          <summary class="cursor-pointer text-ink-secondary">Outras transições</summary>
          <p data-suggested class="mt-1 text-ink-secondary">
            {technique_caption(@hint)} · {transition_label(@hint.transition_options.type)}. {@hint.transition_options.reason}
          </p>
          <ul class="mt-1 space-y-1">
            <li
              :for={group <- other_techniques(@hint)}
              data-techniques={Enum.join(group.types, " ")}
              class="text-ink-muted"
            >
              <span class="font-semibold text-ink-secondary">
                {Enum.map_join(group.types, " · ", &transition_label/1)}
              </span>
              {group.reason}
            </li>
            <li data-manual-techniques class="text-ink-muted">
              Rasgo, rebobina, chirp, transforma e risca dependem de disparo do DJ.
            </li>
          </ul>
        </details>
      </div>
    </details>
    <div
      :if={!@hint}
      id="dj-next-empty"
      data-mixing-only
      class="dj-mix-next dj-passage-next flex items-center text-body-sm text-ink-muted"
    >
      <span :if={!@standby}>{@empty_hint_label}</span>
      <strong :if={!@standby} id="dj-standby-status" role="status" class="ml-auto text-ink"></strong>
      <div :if={@standby} class="dj-standby">
        <div>
          <span>{@empty_hint_label}</span><strong>Tecla ou clique → {String.upcase(@standby.deck)}</strong>
        </div>
        <button
          :for={{track, n} <- Enum.with_index(@standby.rows, 1)}
          type="button"
          data-standby={n}
          aria-keyshortcuts={n}
          phx-click="load_deck"
          phx-value-track_id={track.id}
          phx-value-deck={@standby.deck}
          title={"Carregar no deck #{String.upcase(@standby.deck)} · #{track.rel_path}"}
        >
          <kbd>{n}</kbd>
          <span>{track.tag_title || track.filename}</span>
          <small>{track.tag_artist}</small>
        </button>
      </div>
    </div>
    """
  end

  defp reviewed_choruses(%{transition: %{"breather" => true}}, _deck), do: []

  defp reviewed_choruses(%{track: %{cue_points: cues, duration_ms: duration}}, deck)
       when deck in ["a", "b"] and is_integer(duration) do
    for %{"type" => "cue", "role" => "chorus", "source" => "manual", "ms" => ms} <- cues || [],
        is_integer(ms) and ms > 0 and ms < duration,
        uniq: true,
        do: ms
  end

  defp reviewed_choruses(_hint, _deck), do: []

  defp technique_caption(hint) do
    if hint.transition && !hint.transition["finish_at_end"] &&
         hint.transition["type"] == hint.transition_options.type,
       do: "Sugestão pelos sinais deste par",
       else: "Alternativa pelos sinais deste par"
  end

  defp other_techniques(hint) do
    current = hint.transition && hint.transition["type"]

    for group <- hint.transition_options.groups,
        remaining = List.delete(group.types, current),
        remaining != [],
        do: %{group | types: remaining}
  end

  @doc "Renders the mixer: channel knobs and faders, master, crossfader and compressor."
  def mixer(assigns) do
    ~H"""
    <section
      aria-labelledby="dj-mixer-label"
      class="dj-mix-strip flex min-w-0 flex-col border border-white/10 bg-surface"
    >
      <div id="dj-mixer" phx-update="ignore" class="flex min-w-0 flex-1 flex-col">
        <div data-mixing-only class="flex items-center justify-between gap-2">
          <h2 id="dj-mixer-label" class="text-body-lg font-bold text-ink">Mixer</h2>
          <div
            id="dj-echo-light"
            data-on="false"
            class="booth-echo-return"
            title="Retorno da transição Eco"
            role="status"
          >
            <svg viewBox="0 0 14 12" aria-hidden="true" focusable="false">
              <path d="M2 1v10" />
              <path d="M7 3v6" />
              <path d="M12 4v4" />
            </svg>
            <span>Eco da troca</span>
            <span data-echo-label>Em repouso</span>
          </div>
        </div>

        <div data-mixing-only class="dj-mix-bank">
          <.mix_knobs deck="a" accent="#8b7bf0" />
          <.mix_channel deck="a" />
          <div class="dj-mix-signal" title="Nível RMS do master antes da saída de áudio">
            <span class="text-caption font-semibold text-ink-secondary">Master</span>
            <.signal_meter channel="m" />
            <span class="dj-mix-rms"><span id="dj-master-rms">—</span> dBFS</span>
          </div>
          <.mix_channel deck="b" />
          <.mix_knobs deck="b" accent="#2d9cff" />
        </div>
        <div class="dj-mix-cross">
          <div class="flex flex-wrap items-center gap-1">
            <label for="dj-xfader" class="text-body-sm font-semibold text-ink">Crossfader</label>
            <span
              id="dj-cross-position"
              aria-hidden="true"
              class="dj-mix-position"
              title="Distância do crossfader ao centro"
            >Centro</span>
            <button
              id="dj-xfader-curve"
              data-mixing-only
              type="button"
              data-on="false"
              title="Alternar curva do crossfader entre suave (mixagem) e seca (scratch)"
              class="ml-auto min-h-6 rounded-sm border border-white/10 bg-input px-1.5 text-caption font-medium text-ink-muted hover:text-ink"
            >
              Suave
            </button>
            <div role="group" aria-label="Posicionar o crossfader" class="dj-mix-stops">
              <button
                :for={
                  {pos, label, action} <- [
                    {0, "A", "Levar o crossfader até A"},
                    {50, "|", "Centralizar o crossfader"},
                    {100, "B", "Levar o crossfader até B"}
                  ]
                }
                type="button"
                data-cross-target={pos}
                aria-pressed={to_string(pos == 50)}
                aria-label={action}
                title={action}
              >
                {label}
              </button>
            </div>
          </div>
          <div class="dj-mix-cross-slot">
            <input
              id="dj-xfader"
              title="Posição do crossfader entre A e B"
              type="range"
              min="0"
              max="100"
              value="50"
              aria-label="Crossfader"
              aria-valuetext="Centro"
              class="dj-mix-fader dj-mix-blend"
            />
          </div>
        </div>

        <div
          data-mixing-only
          class="dj-mix-master flex items-center justify-between gap-2 border-t border-white/8"
        >
          <div class="flex min-w-0 items-baseline gap-2">
            <span class="text-body-sm font-semibold text-ink-secondary" title="Compressor master">Compressor</span>
            <p
              id="dj-master-peak"
              aria-live="off"
              title="Maior pico estimado da pista nos últimos 4 segundos"
              class="font-mono text-caption leading-tight font-semibold tabular-nums text-coral-soft"
            >
            </p>
          </div>
          <.knob
            id="dj-punch"
            label="Punch"
            aria_label="Punch do master"
            accent="var(--coral)"
            min={0}
            max={100}
            value={0}
            size={24}
            title="Compressor da saída master · duplo clique zera"
          />
        </div>
      </div>
    </section>
    """
  end

  attr :clash, :map, default: nil

  # One short reading beside the countdown: the card keeps its height.
  defp hint_voices(%{clash: %{status: :clash}} = assigns) do
    ~H"""
    <span
      id="dj-next-voices-glance"
      class="shrink-0 font-mono text-caption font-medium tabular-nums text-amber"
      title="As duas letras cantam ao mesmo tempo nesta transição. Abra a próxima para ver os versos."
    >
      <span class="sr-only">As vozes se cruzam por</span>
      <span aria-hidden="true">vozes</span> {format_ms(@clash.ms)}
    </span>
    """
  end

  defp hint_voices(%{clash: %{status: :unknown}} = assigns) do
    ~H"""
    <span
      id="dj-next-voices-glance"
      class="shrink-0 font-mono text-caption font-medium text-ink-muted"
      title="Falta a letra de uma das faixas ou o ponto da transição. Não dá para saber se as vozes se cruzam."
    >
      <span class="sr-only">Sem leitura das vozes</span>
      <span aria-hidden="true">vozes ?</span>
    </span>
    """
  end

  defp hint_voices(assigns), do: ~H""

  attr :channel, :string, required: true

  defp signal_meter(assigns) do
    ~H"""
    <div class="dj-mix-leds" aria-hidden="true">
      <div id={"dj-meter-#{@channel}"} class="dj-mix-meter-level"></div>
    </div>
    """
  end

  attr :deck, :string, required: true

  defp mix_channel(assigns) do
    ~H"""
    <div class="dj-mix-channel" data-channel={@deck}>
      <label for={"dj-level-#{@deck}"} class="text-caption font-semibold">
        Volume {String.upcase(@deck)}
      </label>
      <div class="dj-mix-channel-path">
        <div class="dj-mix-level-slot">
          <input
            id={"dj-level-#{@deck}"}
            type="range"
            min="0"
            max="100"
            value="100"
            aria-label={"Volume do deck #{String.upcase(@deck)}"}
            aria-orientation="vertical"
            class="dj-mix-fader dj-mix-level"
          />
        </div>
        <div title={"Sinal do deck #{String.upcase(@deck)} antes do fader"}>
          <.signal_meter channel={@deck} />
        </div>
      </div>
      <button
        id={"dj-pfl-#{@deck}"}
        type="button"
        aria-label={"Pré-escuta do deck #{String.upcase(@deck)}"}
        aria-pressed="false"
        title="Escutar este deck no fone (pré-fader)"
        class="dj-mix-pfl inline-flex min-h-6 items-center justify-center gap-1 rounded-sm border border-white/10 bg-input px-1.5 text-caption font-medium text-ink-muted hover:text-ink"
      >
        <svg
          viewBox="0 0 24 24"
          fill="none"
          stroke="currentColor"
          stroke-width="2"
          stroke-linecap="round"
          stroke-linejoin="round"
          class="size-3"
          aria-hidden="true"
        >
          <path d="M3 14v-2a9 9 0 0 1 18 0v2M3 14h3a2 2 0 0 1 2 2v3a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-5Zm18 0h-3a2 2 0 0 0-2 2v3a2 2 0 0 0 2 2h1a2 2 0 0 0 2-2v-5Z" />
        </svg>
        Fone
      </button>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  # The cap under the knob has room for one word ("Filtro"); the accessible name
  # spells out which deck it belongs to, since every deck repeats the same three.
  attr :aria_label, :string, default: nil
  attr :response, :string, default: nil
  attr :accent, :string, required: true
  attr :min, :integer, required: true
  attr :max, :integer, required: true
  attr :value, :integer, default: 0
  attr :bipolar, :boolean, default: false
  attr :unit, :string, default: ""
  attr :size, :integer, default: 46
  attr :title, :string, default: nil

  # Knob giratório: o <input type=range> por baixo continua sendo o MODELO
  # (o hook lê/escreve .value, o foco navega, o engine reseta no load);
  # o hook `initKnobs` desenha o arco (conic-gradient) e o ponteiro a partir do
  # valor e traduz o arraste vertical / roda / duplo clique em mudanças de valor.
  defp knob(assigns) do
    ~H"""
    <div
      class="dj-knob flex select-none flex-col items-center gap-1"
      data-knob
      data-accent={@accent}
      data-bipolar={to_string(@bipolar)}
      data-unit={@unit}
    >
      <div
        class="dj-knob-dial relative"
        style={"width:var(--knob-size, #{@size}px);height:var(--knob-size, #{@size}px)"}
        title={@title}
      >
        <div class="dj-knob-face absolute inset-0 rounded-full"></div>
        <div
          class="dj-knob-hub absolute rounded-full border border-white/12 bg-input"
          style="inset:5px"
        >
        </div>
        <div class="dj-knob-rotor pointer-events-none absolute inset-0">
          <span
            class="absolute left-1/2 top-[3px] h-[30%] w-[2px] -translate-x-1/2 rounded-full"
            style={"background:#{@accent}"}
          ></span>
        </div>
        <span class="dj-knob-num pointer-events-none absolute inset-0 flex items-center justify-center font-mono text-[8px] font-bold text-ink-secondary"></span>
        <input
          id={@id}
          type="range"
          min={@min}
          max={@max}
          value={@value}
          step="1"
          aria-label={@aria_label || @label}
          aria-controls={@response}
          aria-valuetext={if @response, do: "Filtro aberto"}
          aria-keyshortcuts={if @response, do: "0"}
          aria-description={if @response, do: "A tecla 0 volta o filtro ao centro."}
          class="dj-knob-native absolute inset-0 size-full cursor-ns-resize opacity-0"
        />
      </div>
      <span class="text-[8px] font-bold uppercase tracking-wider text-ink-faint">{@label}</span>
    </div>
    """
  end

  # First sung instant to the last one. The entry floors and the exit rounds up to
  # the second, so the reading never promises silence before the singer is done.
  defp voice_span([], _duration_ms), do: nil

  defp voice_span(lines, duration_ms) do
    from = lines |> Enum.map(& &1["ms"]) |> Enum.min()

    case lines |> Enum.map(&(&1["voice_end_ms"] || &1["end_ms"])) |> Enum.reject(&is_nil/1) do
      [] ->
        %{text: format_ms(from), title: "A voz entra em #{format_ms(from)}."}

      ends ->
        to = ceil(Enum.max(ends) / 1000) * 1000

        tail =
          if duration_ms && duration_ms > to,
            do: ", #{format_ms(duration_ms - to)} de final sem voz"

        %{
          text: "#{format_ms(from)}–#{format_ms(to)}",
          title: "A voz entra em #{format_ms(from)} e para em #{format_ms(to)}#{tail}."
        }
    end
  end
end
