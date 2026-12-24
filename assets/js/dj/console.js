import {createEngine} from "./engine.js"
import {activateHeadphones, headphoneOutput, separateOutputs, unlockOutputNames, watchRoomOutput} from "./outputs.js"
import {mountCrossfader} from "./crossfader.js"
import {paintDeckStatus, paintLoopRegion, paintPitchWait, paintTempoTarget, syncFeedback} from "./deck_status.js"
import {paintFilter, paintTransitionEcho} from "./effect_feedback.js"
import {tripVersionPath, tripTransportLabel, tripTransitionLabel} from "./trip_identity.js"
import {cueChorus} from "./chorus_entry.js"
import {HOT_CUE_PADS, hotCues} from "./hot_cues.js"
import {loopLength, mountLoopControls} from "./loop_controls.js"
import {mountPadModes} from "./pad_modes.js"
import {mountRehearsal} from "./rehearsal_panel.js"
import {libraryReady, mountSourceWorkspace} from "./source_workspace.js"
import {mountQueueEdit} from "./queue_edit.js"
import {mountBoothKeyboard} from "./booth_keyboard.js"
import {markPlanned, mountHandoff} from "./booth_tools.js"
import {lyricStepDeck, needleMs, stepLine} from "./lyric_step.js"
import {wireJogDrag} from "./jog_drag.js"
import {mountPassageScore} from "./passage_score_view.js"
import {scorePassage} from "./passage_score.js"
import {countdownTime, listeningMs, passageClock} from "./passage_clock.js"
import {mountShowTimeline, mountShowHistory} from "./show_timeline.js"
import {createPlacar, effectScorer, passageLance} from "./placar.js"
import {mountPlacar} from "./placar_view.js"
import {mountPauta} from "./pauta_view.js"
import {mountRecordMap} from "./record_map.js"
import {loadPeaks, mountDeckWave} from "./waveform.js"
import {mountProfileDraw} from "./fx_profile_panel.js"
import {gridPhase, mountFxBooth} from "./fx_booth.js"
import {lineSpans} from "./lyrics_lane.js"
import {foldLyrics, followLyricRow, markLyricsToggle} from "./lyrics_motion.js"

const ACCENTS = {a: "#8b7bf0", b: "#2d9cff"}
const WAVE_WINDOW_S = 16
const waveWindow = (deck) => WAVE_WINDOW_S * deck.playbackRate
const FIRE_ERRORS = {
  no_audible: "nada no ar — dê play primeiro",
  empty_target: "o outro deck está vazio",
  target_loading: "o outro deck ainda está carregando",
  room_unavailable: "escolha a saída da pista para retomar",
  passage_reserved: "confirme ou desarme a passagem ensaiada",
  deck_held: "solte o CUE ou o jog antes da transição",
  target_error: "a faixa do outro deck falhou — carregue outra",
  too_fast: "calma — uma transição acabou de disparar",
}
// Cada knob de FX é o modelo (range escondido) de um knob giratório no
// deck: set() aplica no engine, min/max/reset são o alcance. O painel de
// knobs físicos os dirige por baixo (ver applyFxKnob / initKnobs).
const FX_KNOBS = {
  "dj-filter-a": {label: "Filtro A", min: -100, max: 100, reset: 0, set: (h, v) => h.engine.setFilter("a", v / 100)},
  "dj-echofx-a": {label: "Eco A", min: 0, max: 100, reset: 0, set: (h, v) => h.engine.setEchoSend("a", v / 100)},
  "dj-tom-a": {label: "Tom A", min: -100, max: 100, reset: 0, set: (h, v) => h.engine.setTone("a", v / 100)},
  "dj-filter-b": {label: "Filtro B", min: -100, max: 100, reset: 0, set: (h, v) => h.engine.setFilter("b", v / 100)},
  "dj-echofx-b": {label: "Eco B", min: 0, max: 100, reset: 0, set: (h, v) => h.engine.setEchoSend("b", v / 100)},
  "dj-tom-b": {label: "Tom B", min: -100, max: 100, reset: 0, set: (h, v) => h.engine.setTone("b", v / 100)},
  "dj-punch": {label: "Punch", min: 0, max: 100, reset: 0, set: (h, v) => h.engine.setPunch(v / 100)},
}
// Foco Efeitos (pad 3 do Sampler): o browse escolhe o DECK (esquerda A,
// direita B) e os três knobs FÍSICOS de level viram Filtro/Eco/Tom desse
// deck — level A → Filtro, level B → Eco, cue gain → Tom. O volume saiu
// dos knobs de level (fica no talo; a mixagem é no crossfader).
const FX_DECK = {
  a: {filtro: "dj-filter-a", eco: "dj-echofx-a", tom: "dj-tom-a"},
  b: {filtro: "dj-filter-b", eco: "dj-echofx-b", tom: "dj-tom-b"},
}
const byId = (id) => document.getElementById(id)
const paintText = (element, value) => {
  if (element && element.textContent !== value) element.textContent = value
}
const fmt = (ms) => {
  if (ms == null || !isFinite(ms)) return "0:00"
  const t = Math.max(Math.floor(ms / 1000), 0)
  return `${Math.floor(t / 60)}:${String(t % 60).padStart(2, "0")}`
}

const SET_LOOP_KEY = "beatgrid:set-loop"

export const DjConsole = {
  mounted() {
    this.setId = this.el.dataset.setId || null
    this.tracks = {a: null, b: null}
    this.waves = {a: null, b: null}
    this.jogDrags = []
    this.reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)")
    this.paintCrossfader = mountCrossfader(
      byId("dj-mixer"), pos => this.engine.setCrossfader(pos)
    )
    this.mediaReadouts = {a: byId("dj-media-status-a"), b: byId("dj-media-status-b")}
    this.pitchWaitLabels = {a: byId("dj-pitch-wait-a"), b: byId("dj-pitch-wait-b")}
    this.hint = null
    this.pendingHint = null
    this.cueAudio = byId("dj-cue-audio")
    this.cueRouteVersion = 0
    this.audioOutputs = []
    this.cursorTrackId = null
    this.railTab = this.el.dataset.railTab
    // Foco de seção da controladora: pads MANUAL escolhem ONDE o browse
    // navega e o cue level ajusta. "lista" = comportamento clássico;
    // "efeitos" carrega o DECK focado (a/b) que o browse alterna.
    this.focus = {section: "lista", index: 0, deck: "a"}
    // Scratch: padrão escolhido no painel + deck que está sendo arranhado.
    this.scratchPattern = "baby"
    this.scratchDeck = null

    this.showHistory = mountShowHistory(byId("dj-show-history"), byId("dj-show-history-count"), fmt)
    let placarStorage = null
    try {
      placarStorage = window.sessionStorage
    } catch { /* a private window may refuse storage: the Placar lives for this page */ }
    this.placar = mountPlacar({root: byId("dj-placar"), saldoBadge: byId("dj-placar-badge"), toggle: byId("dj-placar-toggle"),
      placar: createPlacar({storage: placarStorage}),
      onAir: () => this.engine?.programDeck() != null})
    this.scoreEffect = effectScorer()
    const masterPeak = byId("dj-master-peak")
    this.engine = createEngine({
      deckElA: byId("dj-audio-a"),
      deckElB: byId("dj-audio-b"),
      callbacks: {
        deckStarted: ({deck, trackId}) => {
          this.onAir(trackId)
          this.placar?.start()
          this.pushEvent("deck_started", {deck, track_id: trackId})
          window.dispatchEvent(new CustomEvent("beatgrid:playing", {detail: {source: "dj-console"}}))
        },
        showSettled: event => this.showHistory.gesture(event),
        transitionStarted: event => {
          const {fromTrackId, toTrackId, setId, type, deck, mode, origin, atMs, postponed} = event
          this.rehearsal?.stop()
          this.hint = null
          this.onAir(toTrackId)
          this.pushEvent("transition_started", {
            from_track_id: fromTrackId, to_track_id: toTrackId, type, deck,
            origin, postponed, at_ms: atMs, set_id: setId,
          })
          const tag = origin === "rehearsal" ? " (ensaio)" : mode === "manual" ? " (manual)" : ""
          const name = origin === "rehearsal" ? this.rehearsal.name(type, true) : type.toUpperCase()
          const button = this.fireBtns?.find(btn => btn.dataset.djFire === type)
          this.handoff.start(event)
          this.showHistory.transition(event, origin === "rehearsal" ? name : button?.textContent.trim() || name)
          this.log(`transição ${name}${tag} → deck ${deck.toUpperCase()}`)
          if (origin === "rehearsal") {
            const arrival = `${name} na pista · deck ${deck.toUpperCase()}`
            byId("dj-passage-arrival").textContent = arrival
            this.toast(arrival)
          } else this.toast(`${mode === "auto" ? "AUTO: " : "▶ "}${name} → deck ${deck.toUpperCase()}`)
          window.dispatchEvent(new CustomEvent("beatgrid:playing", {detail: {source: "dj-console"}}))
        },
        programPeak: db => {
          if (db === null) {
            masterPeak.textContent = ""
          } else {
            const reading = db === 0 ? "> 0" : `+${db.toLocaleString("pt-BR", {minimumFractionDigits: 1})}`
            masterPeak.textContent = `Pico na pista ${reading} dBTP`
          }
        },
        programScore: ({data, kind, mode, names}) => {
          const button = this.fireBtns.find(btn => btn.dataset.djFire === kind)
          const type = kind === "blend" ? "Crossfade" : (button?.textContent.trim() || "Troca")
          const from = names.from || "Deck " + names.fromDeck.toUpperCase()
          const into = names.into || "Deck " + names.toDeck.toUpperCase()
          const pair = type + (mode === "auto" ? " em AUTO" : " manual") + " · " + from + " → " + into
          const descriptive = kind !== "cut" && kind !== "blend"
          const result = data ? scorePassage({...data, descriptive}) :
            {score: null, descriptive, metrics: [], summary: "O trecho da pista não foi medido por inteiro."}
          this.programScore.show(result, {reference: {pair}, effect: type})
          const lance = this.placar?.add(passageLance(result, {name: type, from, to: into}))
          if (lance) this.log(`placar ${lance.points > 0 ? "+" : ""}${lance.points} · ${lance.reason}`)
        },
        roomScore: ({data, reference}) => this.roomScore.show(data ? scorePassage(data) :
          {score: null, metrics: [], summary: "O trecho da pista não foi medido por inteiro."}, {reference}),
        dropUnavailable: () => this.notice("O efeito não ficou pronto. A faixa entrou em corte."),
        handAway: ({control}) => this.notice(control === "crossfader"
          ? "Leve o crossfader da controladora até a posição da tela para assumir a mixagem."
          : `Leve o pitch da controladora até a posição do deck ${control.toUpperCase()} para assumir.`),
        entryRefused: ({deck}) => this.notice(`O deck ${deck.toUpperCase()} não começou a tocar. Tente a passagem de novo.`),
        transitionCancelled: ({trackId, deck}) => {
          this.handoff.clear()
          this.showHistory.cancelled(trackId)
          this.onAir(trackId)
          this.pushEvent("transition_cancelled", {track_id: trackId, deck})
          this.notice(`✕ transição cancelada — deck ${deck.toUpperCase()} de volta ao ar`)
        },
        transitionSqueezed: ({type, factor}) => {
          this.toast(`${type.toUpperCase()} encurtada pra caber no fim da faixa (${Math.round(factor * 100)}%)`)
        },
        planDowngraded: ({planned}) => {
          this.notice(`⚠ ${planned.toUpperCase()} não coube — a faixa acabou antes: corte seco`)
        },
        trackEnded: ({trackId}) => {
          this.hint = null
          this.lastPlayedId = null
          this.pushEvent("track_ended", {track_id: trackId})
          this.log("fim do set")
        },
        deckError: ({deck, trackId, wasPlaying}) => {
          this.pushEvent("deck_error", {deck, track_id: trackId, was_playing: wasPlaying})
          this.log(`⚠ erro no deck ${deck.toUpperCase()} — pulando a faixa`)
        },
        xfadePos: ({pos}) => {
          const v = Math.round(pos * 100)
          this.paintCrossfader(pos)
          // The scratch panel mirrors the same crossfader (patterns chop it).
          const sx = byId("dj-scratch-xfader")
          if (sx && Number(sx.value) !== v) sx.value = v
        },
        scratchPulseUnavailable: () => this.log("Scratch sem pulso confirmado · entrada por corte"),
        scratchReference: ({measured, bpm}) => this.log(measured
          ? `Scratch no pulso do áudio · ${Math.round(bpm)} BPM`
          : bpm ? `Scratch no toque · ${Math.round(bpm)} BPM da faixa` : "Scratch no toque · andamento de referência"),
        scratchEnded: ({deck}) => {
          // The engine tore the scratch down (load/transition took over)
          // — un-light the pad so it never lies about being held.
          if (this.scratchDeck === deck) {
            const pad = byId("dj-scratch-pad")
            if (pad) pad.dataset.on = "false"
            this.scratchDeck = null
          }
        },
        echoState: event => {
          paintTransitionEcho(byId("dj-echo-light"), event)
          if (event.on) this.log(`eco ligado — delay ${event.delayMs}ms`)
        },
        // Um deck acabou de silenciar: é a hora de armar a dica que estava
        // esperando (dirigido a evento — funciona com a aba em segundo plano),
        // reprocessar uma carga recusada, e avisar o servidor se a sala
        // ficou em silêncio (o quiet mode não pode ficar preso ligado).
        deckFreed: () => {
          if (this.pendingHint) this.armHint(this.pendingHint)
          if (this.pendingLoad) this.retryPendingLoad()
          if (!this.engine.sessionDeck()) {
            this.pushEvent("console_idle", {})
          }
        },
        durationChanged: ({deck}) => {
          if (this.tracks[deck]) this.renderMarkers(deck, this.tracks[deck])
          paintLoopRegion(byId(`dj-loopregion-${deck}`), this.engine.decks[deck])
        },
        loopTooLong: ({deck, beats}) => {
          const length = beats === 1 ? "1 tempo" : `${beats} tempos`
          this.notice(`O loop de ${length} passa do fim da faixa no deck ${deck.toUpperCase()}.`)
        },
        loopState: ({deck, on}) => {
          this.loopControls?.[deck]?.sync()
          const player = this.engine.decks[deck]
          paintLoopRegion(byId(`dj-loopregion-${deck}`), player)
          if (on) this.log(`loop ${loopLength(player.loop).label} no deck ${deck.toUpperCase()}`)
        },
        punchApplied: ({level}) => {
          byId("dj-punch").value = Math.round(level * 100)
          this.renderKnobById("dj-punch")
        },
        mixApplied: ({deck, mix}) => {
          byId(`dj-level-${deck}`).value = Math.round(mix.level * 100)
          byId(`dj-vinil-${deck}`).dataset.on = String(mix.vinyl)
          byId(`dj-pitch-${deck}`).value = (mix.rate - 0.8) * 250
          for (const [key, value] of [["filter", mix.filter], ["tom", mix.tone], ["echofx", mix.echo ?? 0]]) {
            const id = `dj-${key}-${deck}`
            byId(id).value = Math.round(value * 100)
            this.renderKnobById(id)
          }
        },
        oneClickFx: (event) => {
          this.fxBooth?.event(event)
          // fxBooth.event marked the button with who armed it (Auto or a hand).
          const origin = event.origin ?? byId(`dj-throw-${event.deck}-${event.kind}`)?.dataset.origin
          const title = this.tracks[event.deck]?.title || "Deck " + event.deck.toUpperCase()
          // Only a hand throw that rang to its end is a lance (placar.js effectScorer).
          const lance = this.placar?.add(this.scoreEffect({...event, origin}, {title, positionMs: event.startMs}))
          if (lance) this.log(`placar +${lance.points} · ${lance.reason}`)
        },
        fxReset: ({deck}) => {
          // Filtro/Eco/Tom voltam ao centro (0) e redesenham.
          for (const id of [`dj-filter-${deck}`, `dj-echofx-${deck}`, `dj-tom-${deck}`]) {
            const el = byId(id)
            if (el) el.value = 0
            this.renderKnobById(id)
          }
          const vinil = byId(`dj-vinil-${deck}`)
          if (vinil) vinil.dataset.on = "false"
          // resetChain devolve o fader do deck para 1 — o slider tem
          // que acompanhar, senão o próximo play "estoura" sem aviso.
          const level = byId(`dj-level-${deck}`)
          if (level) level.value = 100
        },
        pflState: ({a, b}) => {
          byId("dj-pfl-a")?.setAttribute("aria-pressed", String(a))
          byId("dj-pfl-b")?.setAttribute("aria-pressed", String(b))
          window.dispatchEvent(new CustomEvent("dj:pfl-led", {detail: {a, b}}))
          this.log(`fone: deck A ${a ? "ligado" : "desligado"} · deck B ${b ? "ligado" : "desligado"}`)
        },
        roomOutputSuspended: () => this.notice("Áudio da pista suspenso. Confira a saída principal da mesa."),
        cueMode: ({mode, maxChannels}) => {
          this.cueModeNow = mode
          const el = byId("dj-cue-mode")
          if (el) {
            el.textContent =
              mode === "quad"
                ? `saída com ${maxChannels} canais — som na 1/2, fone na 3/4 (a saída de fone da controladora)`
                : `saída estéreo — em “Listar saídas”, mova a mesa para a controladora ou ligue um fone avulso`
          }
          // Em quad o cue JÁ sai nos canais 3/4 — o fone avulso é
          // desligado e escondido para nunca dobrar (nem vazar o cue
          // nos canais principais de algum dispositivo).
          const quad = mode === "quad"
          const cueSel = byId("dj-cue-device")
          const cueLab = byId("dj-cue-device-label")
          if (cueSel) {
            if (quad) {
              cueSel.classList.add("hidden")
              if (cueLab) cueLab.classList.add("hidden")
              this.disconnectHeadphones()
              cueSel.value = ""
            } else if (this.audioOutputs.length) {
              cueSel.classList.remove("hidden")
              if (cueLab) cueLab.classList.remove("hidden")
            }
          }
        },
      },
    })

    // O engine nasce com AUTO desligado; o servidor renderizou a verdade
    // no atributo — sem isso, montar com AUTO "ligado" seria mentira.
    this.engine.setAuto(this.el.dataset.auto === "true")

    // Comprimento das transições: slider + número (segundos, quebrado ok),
    // guardado no navegador. stopPropagation evita fechar o <details>.
    const tlen = byId("dj-tlen")
    const tnum = byId("dj-tlen-num")
    // Exposto como método: o cue level (foco em Transições) também ajusta.
    this.applyLen = (v) => {
      const s = this.engine.setTransitionLength(Number(v))
      if (isFinite(s)) {
        if (tlen) tlen.value = s
        if (tnum) tnum.value = s.toFixed(1)
        try {
          localStorage.setItem("dj-tlen", s)
        } catch (_e) {
          // modo privado / storage cheio — segue sem persistir
        }
      }
    }
    if (tlen && tnum) {
      let saved = 8
      try {
        const raw = parseFloat(localStorage.getItem("dj-tlen"))
        if (isFinite(raw)) saved = raw
      } catch (_e) {
        // idem
      }
      this.applyLen(saved)
      tlen.addEventListener("input", (e) => this.applyLen(e.target.value))
      tnum.addEventListener("change", (e) => this.applyLen(e.target.value))
      for (const el of [tlen, tnum]) {
        el.addEventListener("click", (e) => e.stopPropagation())
        el.addEventListener("pointerdown", (e) => e.stopPropagation())
        el.addEventListener("keydown", (e) => e.stopPropagation())
      }
    }

    // Depuração no console do navegador (e testes sem controladora).
    const passageGlance = byId("dj-passage-glance")
    this.showTimeline = mountShowTimeline(byId("dj-show-timeline"), this.engine, fmt)
    this.programScore = mountPassageScore(byId("dj-program-score"), passageGlance)
    this.roomScore = mountPassageScore(byId("dj-room-score"), passageGlance)
    this.rehearsal = mountRehearsal({
      root: byId("dj-rehearsal"), engine: this.engine, tracks: this.tracks, waves: this.waves,
      hint: () => this.hint,
      waitingForNext: () => !!this.pendingHint || (!!this.setId && this.engine.awaitingNextLoad()),
      hasPhones: () => {
        if (this.movingOutput || this.roomOutput?.missing) return false
        if (this.engine.cueMode().mode === "quad") return true
        const device = byId("dj-cue-device").value
        return !!device && this.cueAudio.sinkId === device && !this.cueAudio.paused &&
          this.cueAudio.srcObject === this.engine.cueStream() &&
          separateOutputs(this.engine.ctx.sinkId, device, this.audioOutputs)
      },
    })
    window.__djEngine = this.engine

    this.handleEvent("dj_load", (payload) => {
      if (payload.autoplay && payload.set_id !== this.setId) return
      if (!this.applyLoad(payload)) {
        // Deck ainda audível (ex.: soltando a rampa de uma transição
        // quando o entrante deu erro): a carga fica na fila e entra
        // assim que o deck liberar — nunca "recusada" com silêncio.
        if (payload.autoplay) {
          this.pendingLoad = payload
          this.log(`deck ${payload.deck.toUpperCase()} ainda no ar — carga na fila`)
        } else {
          this.notice(`Deck ${payload.deck.toUpperCase()} ocupado. Pause a faixa ou solte o controle antes de carregar.`)
        }
      }
    })
    this.handleEvent("dj_set", ({id}) => {
      if (id !== this.setId) {
        this.showHistory.clear()
        this.engine.disarmPassage()
        this.engine.clearPassageReadings()
        this.programScore.clear()
        this.roomScore.clear()
      }
      this.setId = id
      if (this.pendingLoad?.autoplay && this.pendingLoad.set_id !== id) {
        this.pendingLoad = null
      }
    })
    this.handleEvent("dj_markers", ({track_id, markers, opening}) => {
      this.engine.updateShowMarkers(track_id, markers)
      for (const request of [this.pendingLoad, this.pendingHint, this.hint]) {
        if (request?.track.id === track_id) Object.assign(request.track, {markers, opening})
      }
      for (const d of ["a", "b"]) {
        const track = this.tracks[d]
        if (track?.id !== track_id) continue
        // A refreshed decision describes the next load, never seek the live platter.
        Object.assign(track, {markers, opening})
        this.renderMarkers(d, track)
      }
    })
    this.handleEvent("dj_grid", ({recording_id, bpm, beats}) => {
      const pending = [this.pendingLoad, this.pendingHint, this.hint].map(request => request?.track)
      for (const track of [...pending, this.tracks.a, this.tracks.b]) {
        if (!track || (track.recording_id || track.id) !== recording_id) continue
        if (!(track.bpm > 0) && bpm > 0) track.bpm = bpm
        if (!track.beats?.length && beats?.length) track.beats = beats
        this.engine.supplyTempo(track.id, track.bpm)
      }
    })
    this.handleEvent("dj_lyrics", ({track_id, lyrics, transcribed}) => {
      for (const request of [this.pendingLoad, this.pendingHint, this.hint]) {
        if (request?.track.id === track_id) Object.assign(request.track, {lyrics, transcribed})
      }
      for (const d of ["a", "b"]) {
        const track = this.tracks[d]
        if (track?.id !== track_id) continue
        Object.assign(track, {lyrics, transcribed})
        this.renderMarkers(d, track)
        markLyricsToggle(byId(`dj-lyrics-${d}`))
      }
    })
    this.handleEvent("dj_eject", ({deck}) => {
      if (!this.engine.eject(deck)) {
        this.log(`deck ${deck.toUpperCase()} está no ar — não dá para ejetar`)
        return
      }
      if (this.engine.snapshot().activeDeck === deck && !this.engine.sessionDeck()) this.lastPlayedId = null
      this.tracks[deck] = null
      this.waves[deck] = null
      if (this.pendingLoad && this.pendingLoad.deck === deck) this.pendingLoad = null
      this.clearDeckStatics(deck)
      this.pushEvent("deck_ejected", {deck})
      this.log(`deck ${deck.toUpperCase()} ejetado`)
    })
    this.handleEvent("dj_hint", (hint) => this.armHint(hint))
    this.handleEvent("dj_hint_clear", () => {
      this.hint = null
      this.pendingHint = null
      this.engine.clearHint()
    })
    this.handleEvent("dj_auto", ({on}) => {
      this.engine.setAuto(on)
      this.log(on ? "AUTO ligado" : "AUTO desligado")
      // O toast confirma o estado REAL só quando foi a tecla A que
      // pediu — o dj_auto do mount/resync não vira aviso fantasma.
      if (this._autoKeyAt && performance.now() - this._autoKeyAt < 2500) {
        this._autoKeyAt = null
        this.toast(on ? "AUTO ligado" : "AUTO desligado")
      }
    })
    this.handleEvent("dj_loop", ({on}) => {
      try {
        this.loopStorage?.setItem(SET_LOOP_KEY, on ? "on" : "off")
      } catch { /* refused storage: the choice lasts this page */ }
      this.log(on ? "repetir set ligado" : "repetir set desligado")
    })
    this.handleEvent("dj_stop", () => {
      this.engine.stopAll()
      this.programScore.clear()
      this.roomScore.clear()
      this.lastPlayedId = null
      this.hint = null
      this.pendingHint = null
      this.pendingLoad = null
    })

    this.recordMaps = {}
    this.waveViews = {}
    for (const d of ["a", "b"]) {
      const deck = this.engine.decks[d]
      const seekTo = ms => this.engine.cueTo(d, ms)
      this.waveViews[d] = mountDeckWave(byId(`dj-wave-${d}`), deck, seekTo)
      this.recordMaps[d] = mountRecordMap(byId(`dj-strip-${d}`), deck, seekTo, ACCENTS[d])
    }
    this.sizeWaves = () => {
      const dpr = window.devicePixelRatio || 1
      for (const d of ["a", "b"]) {
        this.waveViews[d].resize(dpr)
        this.recordMaps[d].resize(dpr)
      }
    }
    this.sizeWaves()
    this.waveResize = new ResizeObserver(this.sizeWaves)
    for (const d of ["a", "b"]) {
      this.waveResize.observe(byId(`dj-wave-${d}`))
      this.waveResize.observe(byId(`dj-strip-${d}`).querySelector("canvas"))
    }
    window.addEventListener("resize", this.sizeWaves)
    for (const d of ["a", "b"]) {
      byId(`dj-play-${d}`).addEventListener("click", () => this.engine.playPause(d))
      byId(`dj-pfl-${d}`).addEventListener("click", () => this.engine.togglePfl(d))
      this.wireCue(d)
      byId(`dj-sync-${d}`).addEventListener("click", () => this.applySync(d))
      byId(`dj-pitch-${d}`).addEventListener("input", (e) =>
        this.applyPitch(d, Number(e.target.value) / 100)
      )
      byId(`dj-level-${d}`).addEventListener("input", (e) =>
        this.engine.setDeckLevel(d, Number(e.target.value) / 100)
      )
      // Lyric lines are server-rendered inside the deck face; a click cues a stopped deck.
      byId(`dj-deck-${d}`).addEventListener("click", (e) => {
        const toggle = e.target.closest(".booth-deck-lyrics > summary")
        if (toggle?.parentElement.open) {
          e.preventDefault()
          foldLyrics(toggle.parentElement)
        }
        const line = e.target.closest("[data-lyric-ms]")
        if (!line) return
        if (this.engine.decks[d].audible()) {
          this.notice(`Deck ${d.toUpperCase()} no ar: a letra só posiciona um deck parado.`)
          return
        }
        this.engine.cueTo(d, Number(line.dataset.lyricMs))
      })
      // Escape folds the open list and hands focus back to its toggle.
      byId(`dj-deck-${d}`).addEventListener("keydown", (e) => {
        const list = e.key === "Escape" && e.target.closest?.(".booth-deck-lyrics[open]")
        if (!list) return
        e.preventDefault()
        list.open = false
        list.querySelector("summary").focus({preventScroll: true})
      })
      for (let n = 1; n <= HOT_CUE_PADS; n++) {
        byId(`dj-pad-${d}-${n}`).addEventListener("click", (e) => {
          const ms = e.currentTarget.dataset.ms
          if (ms != null && ms !== "") this.engine.cueTo(d, Number(ms))
        })
      }
      // Marcar: a new cue where the needle stands, saved on the track (and on its pads).
      byId(`dj-markcue-${d}`).addEventListener("click", () => {
        const deck = this.engine.decks[d]
        if (!this.tracks[d] || deck.trackId == null) return
        const ms = Math.round((this.engine.scratchPosSec(d) ?? deck.platterTime()) * 1000)
        this.pushEvent("mark_cue", {deck: d, ms})
      })
      // Filtro/eco: o <input> é o modelo do knob (initKnobs). Só o listener
      // de "input" (engine) fica aqui; o duplo-clique de reset é do knob.
      byId(`dj-filter-${d}`).addEventListener("input", (e) =>
        this.engine.setFilter(d, Number(e.target.value) / 100)
      )
      byId(`dj-echofx-${d}`).addEventListener("input", (e) =>
        this.engine.setEchoSend(d, Number(e.target.value) / 100)
      )
      byId(`dj-tom-${d}`).addEventListener("input", (e) =>
        this.engine.setTone(d, Number(e.target.value) / 100)
      )
      byId(`dj-vinil-${d}`).addEventListener("click", (e) => {
        const on = e.currentTarget.dataset.on !== "true"
        e.currentTarget.dataset.on = on ? "true" : "false"
        this.engine.setVinylMode(d, on)
        this.log(on ? `vinil ligado no deck ${d.toUpperCase()}` : `vinil desligado no deck ${d.toUpperCase()}`)
      })
      this.jogDrags.push(wireJogDrag(byId(`dj-jog-${d}`), this.engine, d))
    }
    // Eco voz / Salão / Rádio, the jog ring and Auto: fx_booth.js.
    let padStorage = null
    try {
      padStorage = window.localStorage
    } catch { /* a private window may refuse storage */ }
    const seeds = mountProfileDraw(byId("dj-fx-repeat"), padStorage, window.__djFxSeed)
    const profileSet = {
      read: () => ({id: this.el.dataset.fxSetId, profile: this.el.dataset.fxSetProfile}),
      save: async (id, profile) => (await this.pushEvent("save_fx_profile", {set_id: id, profile})).ok
    }
    this.fxBooth = mountFxBooth({engine: this.engine, doc: document, track: d => this.tracks[d],
      accents: ACCENTS, log: msg => this.log(msg), notice: msg => this.notice(msg), seeds, profileSet})
    this.pautas = Object.fromEntries(["a", "b"].map(d =>
      [d, mountPauta({root: byId(`dj-pauta-${d}`), d, fx: this.fxBooth})]))
    this.loopControls = Object.fromEntries(["a", "b"].map(d =>
      [d, mountLoopControls({doc: document, engine: this.engine, d, notice: msg => this.notice(msg)})]))
    this.padModes = mountPadModes({doc: document, storage: padStorage})
    // Repetir set: ligado salvo se o DJ desligou neste navegador. O servidor
    // decide a próxima faixa, então a escolha guardada vai a ele no mount.
    this.loopStorage = padStorage
    this.pushEvent("set_loop", {on: this.storedLoop()})
    byId("dj-punch").addEventListener("input", (e) =>
      this.engine.setPunch(Number(e.target.value) / 100)
    )
    // Curva do crossfader: Suave (equal-power, pra mixar) ↔ Seco (corte
    // pra scratch — o deck cortado silencia rápido ao sair da beira). Só
    // afeta o crossfader manual; as transições disparadas seguem suaves.
    // Persistida no localStorage; reaplica no mount.
    const curveBtn = byId("dj-xfader-curve")
    if (curveBtn) {
      const applyCurve = (sharp) => {
        curveBtn.dataset.on = sharp ? "true" : "false"
        curveBtn.textContent = sharp ? "Seca" : "Suave"
        curveBtn.setAttribute("aria-label", sharp ? "Curva do crossfader: seca" : "Curva do crossfader: suave")
        this.engine.setCrossfaderCurve(sharp ? "sharp" : "smooth")
      }
      applyCurve(localStorage.getItem("dj-xfader-curve") === "sharp")
      curveBtn.addEventListener("click", () => {
        const sharp = curveBtn.dataset.on !== "true"
        localStorage.setItem("dj-xfader-curve", sharp ? "sharp" : "smooth")
        applyCurve(sharp)
        this.log(sharp ? "crossfader: corte seco (scratch)" : "crossfader: curva suave")
      })
    }

    // The transitions palette: fire NOW, from the crossfader's deck
    // into the other one. Same protocol as AUTO — the server just
    // hears transition_started and advances the pointer.
    this.fireBtns = Array.from(document.querySelectorAll("#dj-transitions [data-dj-fire]"))
    this.handoff = mountHandoff(this.fireBtns,
      document.querySelector('label[for="dj-xfader"]'), byId("dj-tdir-wrap").firstElementChild)
    for (const btn of this.fireBtns) {
      btn.addEventListener("click", () => {
        const res = this.engine.fireManual(btn.dataset.djFire)
        if (!res.ok) this.notice(FIRE_ERRORS[res.reason] || "transição indisponível")
      })
    }

    // Filtro/eco/punch agora são knobs giratórios; o <input type=range>
    // por baixo continua o modelo (engine, foco, reset no load intactos).
    this.initKnobs()
    this.wireScratchPanel()

    // Saídas de áudio: "principal" move a mesa inteira (ctx.setSinkId —
    // na controladora de 4 canais o fone passa a sair na 3/4); o "fone
    // avulso" toca o stream do cue em outro dispositivo (só em estéreo).
    const mainSink = () => {
      const id = this.engine.ctx.sinkId
      return id === "default" ? "" : id || ""
    }
    const fillDevices = (sel, devs, placeholder) => {
      const selected = sel.value
      sel.innerHTML = ""
      const none = document.createElement("option")
      none.value = ""
      none.textContent = placeholder
      sel.appendChild(none)
      for (const d of devs) {
        const o = document.createElement("option")
        o.value = d.deviceId
        o.textContent = d.label || `Saída ${sel.children.length}`
        sel.appendChild(o)
      }
      if (devs.some(d => d.deviceId === selected)) sel.value = selected
      else if (selected && sel.id === "dj-cue-device") this.disconnectHeadphones()
    }
    this.outputEvents = new AbortController()
    const {signal} = this.outputEvents
    this.roomOutput = watchRoomOutput(this.engine.ctx, available => {
      this.pushEvent("room_output", {available})
      this.engine.setRoomOutputAvailable(available)
      if (!available) {
        this.disconnectHeadphones(true)
        this.notice("Saída da pista interrompida. Escolha onde retomar em Controladora & fone.")
      } else this.retryPendingLoad()
    })
    signal.addEventListener("abort", () => this.roomOutput.choice(), {once: true})
    const paintRoom = (main, devs) => {
      fillDevices(main, devs.filter(d => d.deviceId !== "default"), "Padrão do sistema")
      const lost = this.roomOutput.missing
      const feedback = byId("dj-out-recovery")
      let message = ""
      if (lost) {
        const name = lost.label || "A saída anterior"
        message = devs.some(d => d.deviceId === lost.deviceId)
          ? name + " está na lista. Escolha a saída da pista para retomar."
          : name + " está indisponível. Escolha a saída da pista para retomar."
        const prompt = document.createElement("option")
        prompt.textContent = "Escolha a saída da pista"
        prompt.disabled = true
        main.appendChild(prompt)
        main.selectedIndex = main.children.length - 1
      } else main.value = mainSink()
      if (feedback.textContent !== message) feedback.textContent = message
    }
    let listVersion = 0
    const refreshDevices = async (announce) => {
      const version = ++listVersion
      let devs = [], listed = false
      try {
        devs = (await navigator.mediaDevices.enumerateDevices()).filter(
          (d) => d.kind === "audiooutput" && d.deviceId
        )
        listed = true
      } catch (_e) {
        // fica vazio e avisamos abaixo
      }
      if (version !== listVersion || signal.aborted) return
      this.audioOutputs = devs
      const phones = byId("dj-cue-device")
      if (listed && !this.movingOutput) this.roomOutput.observe(devs)
      const lost = this.roomOutput.missing
      const previous = this.confirmedHeadphone
      if (!lost && previous && !separateOutputs(this.engine.ctx.sinkId, previous, devs)) this.confirmedHeadphone = null
      if (!lost && this.confirmedHeadphone && phones.value && !devs.some(d => d.deviceId === phones.value)) {
        phones.value = previous
        this.notice("A nova saída ficou indisponível. Tentando o fone anterior.")
      }
      if (!lost) this.checkHeadphoneOutput(this.engine.ctx.sinkId)
      const main = byId("dj-out-device")
      paintRoom(main, devs)
      main.disabled = typeof this.engine.ctx.setSinkId !== "function" || this.movingOutput
      if (main.disabled && !this.movingOutput && this.cueModeNow !== "quad") {
        byId("dj-cue-mode").textContent = "Para usar a controladora, escolha a saída principal nos ajustes de som do sistema."
      }
      if (!lost || listed) fillDevices(phones, devs, "— saída do fone —")
      phones.disabled = Boolean(lost || this.movingOutput)
      if (!phones.disabled && phones.value && !this.cueAudio.srcObject) this.routeHeadphones(phones)
      for (const id of ["dj-out-device", "dj-out-device-label"]) {
        byId(id).classList.toggle("hidden", !devs.length && !lost)
      }
      for (const id of ["dj-cue-device", "dj-cue-device-label"]) {
        byId(id).classList.toggle("hidden", !devs.length || this.cueModeNow === "quad")
      }
      if (announce) {
        if (!devs.length) this.log("nenhuma saída listável — permita o microfone para liberar a lista")
        else this.log(devs.length === 1 ? "1 saída de áudio encontrada" : `${devs.length} saídas de áudio encontradas`)
      }
    }
    byId("dj-cue-pick").addEventListener("click", async () => {
      if (!navigator.mediaDevices || !navigator.mediaDevices.enumerateDevices) {
        this.log("este navegador não expõe as saídas de áudio")
        return
      }
      await unlockOutputNames(navigator.mediaDevices)
      if (!signal.aborted) await refreshDevices(true)
    })
    const devicesChanged = event => {
      this.rehearsal.stop()
      if (!listVersion || (event.type === "sinkchange" && this.movingOutput)) return
      const state = this.engine.ctx.state
      if (event.type === "devicechange" && ["suspended", "interrupted"].includes(state) && this.engine.sessionDeck()) {
        this.roomOutput.interrupt()
      }
      // Mute now and revalidate the previous sink against the next inventory.
      this.disconnectHeadphones(true)
      this.audioOutputs = []
      refreshDevices(false)
    }
    navigator.mediaDevices?.addEventListener("devicechange", devicesChanged, {signal})
    this.engine.ctx.addEventListener("sinkchange", devicesChanged, {signal})
    this.engine.ctx.addEventListener("error", event => {
      if (this.movingOutput) return
      this.roomOutput.interrupt()
      if (this.roomOutput.missing) devicesChanged(event)
    }, {signal})
    byId("dj-out-device").addEventListener("change", async (e) => {
      const select = e.currentTarget
      if (select.disabled) return
      const phones = byId("dj-cue-device")
      const destination = select.value, request = this.roomOutput.choice()
      this.rehearsal.stop()
      this.movingOutput = true
      select.disabled = true
      phones.disabled = true
      // Keep the proven selection until the browser accepts the move.
      if (phones.value && (phones.value !== this.confirmedHeadphone ||
          !separateOutputs(select.value, phones.value, this.audioOutputs))) {
        this.disconnectHeadphones(true)
      }
      let moved
      try {
        moved = await this.engine.setOutputDevice(destination)
      } catch (_err) {
        this.notice("Não foi possível mover a mesa para essa saída.")
      } finally {
        this.movingOutput = false
        select.disabled = false
        phones.disabled = Boolean(this.roomOutput.missing)
      }
      if (signal.aborted) return
      if (this.roomOutput.missing) paintRoom(select, this.audioOutputs)
      if (moved) {
        const restored = await this.roomOutput.selected(destination, request)
        if (signal.aborted) return
        if (restored) this.log(moved.mode === "quad" ? "mesa na nova saída — fone pelos canais 3/4" : "mesa na nova saída (estéreo)")
        else if (this.roomOutput.missing && !this.movingOutput && mainSink() === destination) {
          this.notice("A pista continua interrompida. Tente de novo ou escolha outra saída.")
        }
      }
      if (!this.movingOutput) await refreshDevices(false)
    })
    byId("dj-cue-device").addEventListener("change", (e) => this.routeHeadphones(e.target))

    this.onMidi = (e) => this.applyMidi(e.detail)
    window.addEventListener("dj:midi", this.onMidi)

    // A controladora conectou (talvez no meio da sessão): manda o
    // estado real do PFL para os LEDs não mentirem.
    this.onPflSync = () =>
      window.dispatchEvent(
        new CustomEvent("dj:pfl-led", {detail: this.engine.pflState()})
      )
    window.addEventListener("dj:pfl-sync", this.onPflSync)

    // Exclusão mútua com o player global: uma única fonte audível.
    this.onForeignPlay = (e) => {
      if (e.detail.source !== "dj-console") {
        this.rehearsal.stop()
        this.engine.pauseAll()
      }
    }
    window.addEventListener("beatgrid:playing", this.onForeignPlay)

    this.sourceWorkspace = mountSourceWorkspace(this.el.closest("#dj-booth"))
    this.queueEdit = mountQueueEdit(this.el.closest("#dj-booth"), (event, payload, reply) =>
      this.pushEvent(event, payload, reply)
    )
    this.onChorusCue = e => {
      const button = e.target.closest("[data-chorus-cue]")
      if (!button) return
      const id = button.closest("[data-chorus-recording]").dataset.chorusRecording
      const value = button.dataset.chorusCue
      const hint = this.pendingHint || this.pendingLoad ? null : this.hint
      const result = cueChorus(this.engine, hint, id, value === "reset" ? null : Number(value))
      if (result.error) return this.notice(result.error)
      this.toast(`Deck ${result.deck.toUpperCase()} posicionado em ${fmt(result.ms)}`)
    }
    this.el.closest("#dj-booth").addEventListener("click", this.onChorusCue)
    this.releaseKeyboard = mountBoothKeyboard(this, byId("dj-rehearse-dialog"))

    // Modo Viagem: mesmo engine, tela limpa — os botões gigantes chamam
    // as MESMAS ações do teclado (o botão de adiar salta 15s; a tecla W
    // continua fina, +1s). Delegado no document: o toggle vive em DOM
    // do LiveView e um patch derrubaria um listener direto.
    this.onTripClick = (e) => {
      const trip = byId("dj-trip")
      if (!trip) return
      if (e.target.closest("#dj-trip-toggle")) {
        if (!trip.open) {
          this.clearToast("dj-toast")
          trip.showModal()
        }
        return
      }
      const btn = e.target.closest("[data-trip]")
      if (!btn) return
      const act = btn.dataset.trip
      if (act === "off") trip.close()
      else if (act === "fire") this.actFire()
      else if (act === "postpone") this.actPostpone(15_000)
      else if (act === "cancel") this.actCancel()
      else if (act === "auto") this.actAuto()
    }
    document.addEventListener("click", this.onTripClick)
    this.tripDialog = byId("dj-trip")
    this.onTripClose = () => this.clearToast("trip-toast")
    this.tripDialog.addEventListener("close", this.onTripClose)

    // Loop de pintura: SÓ espelha a UI — o áudio nunca depende dele.
    const masterRms = byId("dj-master-rms")
    let nextReading = 0
    const tick = now => {
      this.raf = requestAnimationFrame(tick)
      const levels = this.engine.levels()
      this.setMeter("dj-meter-a", levels.a)
      this.setMeter("dj-meter-m", levels.master)
      this.setMeter("dj-meter-b", levels.b)
      if (now >= nextReading) {
        let db = "—"
        if (this.engine.ctx.state === "running") {
          db = levels.master > 0 ? String(Math.round(20 * Math.log10(levels.master))) : "−∞"
        }
        if (masterRms.textContent !== db) masterRms.textContent = db
        nextReading = now + 250
      }
      this.paintDeck("a")
      this.paintDeck("b")
      this.paintWaves()
      this.rehearsal.update()
      const handoff = this.handoff.active ? this.engine.snapshot() : null
      if (handoff && !handoff.transitioning) this.handoff.clear()
      this.paintCountdown(handoff)
      this.paintTrip()
      this.paintTransitions()
      this.paintScratchTarget()
      if (this.pendingHint) this.armHint(this.pendingHint)
    }
    this.raf = requestAnimationFrame(tick)
  },

  reconnected() {
    // Report the surviving transport and the last queue acknowledged by this tab.
    const snap = this.engine.snapshot()
    const deck = this.engine.sessionDeck()
    const paused = snap.activeDeck
    const pausedSource = !deck && this.lastPlayedId && snap[paused]?.trackId === this.lastPlayedId
    const armed = this.hint
    const manualHint = (deck || pausedSource) && armed?.planned_track_id &&
      armed.track.id !== armed.planned_track_id && snap[armed.deck]?.trackId === armed.track.id
      ? {deck: armed.deck, track_id: armed.track.id, planned_track_id: armed.planned_track_id,
         source_track_id: armed.source_track_id, set_id: armed.set_id}
      : null
    const next = armed || this.pendingHint
    this.pushEvent("console_resync", {
      room_available: !this.roomOutput?.missing,
      deck,
      decks: {a: snap.a.trackId, b: snap.b.trackId},
      paused_deck: pausedSource ? paused : null,
      manual_hint: manualHint,
      has_hint: !!next,
      armed: next ? {source_track_id: next.source_track_id, planned_track_id: next.planned_track_id} : null,
      playing_track_id: snap.breather?.fromTrackId ?? (deck ? snap[deck].trackId : null),
      auto: snap.auto,
      loop: this.storedLoop(),
      set_id: this.setId || null,
    })
  },

  destroyed() {
    cancelAnimationFrame(this.raf)
    this.fxBooth?.destroy()
    this.placar?.destroy()
    for (const pauta of Object.values(this.pautas || {})) pauta.destroy()
    this.padModes?.destroy()
    for (const strip of Object.values(this.loopControls || {})) strip.destroy()
    this.showTimeline.destroy()
    this.programScore.destroy()
    this.roomScore.destroy()
    this.rehearsal.destroy()
    this.outputEvents.abort()
    this.disconnectHeadphones()
    this.waveResize.disconnect()
    window.removeEventListener("resize", this.sizeWaves)
    this.waveViews.a.destroy()
    this.waveViews.b.destroy()
    this.recordMaps.a.destroy()
    this.recordMaps.b.destroy()
    window.removeEventListener("dj:midi", this.onMidi)
    window.removeEventListener("dj:pfl-sync", this.onPflSync)
    window.removeEventListener("beatgrid:playing", this.onForeignPlay)
    this.releaseKeyboard()
    this.sourceWorkspace.destroy()
    this.queueEdit.destroy()
    this.el.closest("#dj-booth")?.removeEventListener("click", this.onChorusCue)
    document.removeEventListener("click", this.onTripClick)
    this.tripDialog.removeEventListener("close", this.onTripClose)
    clearTimeout(this._toastTimer)
    // End a scratch drag in flight and drop the pad's global listener so
    // neither leaks across a LiveView reconnect.
    for (const release of this.jogDrags) release()
    if (this._padWinUp) window.removeEventListener("mouseup", this._padWinUp)
    if (window.__djEngine === this.engine) window.__djEngine = null
    this.engine.destroy()
  },

  // Ações compartilhadas entre o teclado e os botões do modo viagem.
  // Sucesso de fire/cancel vira toast nos callbacks do engine — aqui
  // só as recusas avisam.
  actFire() {
    const res = this.engine.fireHint()
    if (!res.ok) this.notice(res.reason === "no_hint" ? "sem próxima armada para disparar" : FIRE_ERRORS[res.reason] || "transição indisponível")
  },

  actPostpone(ms) {
    if (this.engine.passage()) return this.toast("A passagem segue o ponto ensaiado.")
    // No silêncio do respiro, W estende o agradecimento da pista.
    const state = this.engine.snapshot()
    if (state.breather || state.breatherTail) {
      const seconds = Math.ceil(this.engine.postponeFire(ms) / 1000)
      this.toast(state.breatherTail
        ? `Respiro de ${seconds}s ao fim da faixa`
        : `Respiro esticado — próxima em ${seconds}s`)
      return
    }
    const fp = this.engine.postponeFire(ms)
    if (fp == null) {
      this.toast("sem próxima armada para adiar")
      return
    }
    // Só toast (sem log): o repeat do teclado inundaria o histórico.
    const snap = this.engine.snapshot()
    const rem = snap.activeDeck ? fp - snap[snap.activeDeck].posMs : 0
    const total = Math.round(snap.postponeMs / 1000)
    this.toast(`⏳ adiada +${total}s${rem > 0 ? ` — dispara em ${fmt(rem)}` : ""}`)
  },

  actCancel() {
    if (this.engine.passage()) {
      this.engine.disarmPassage()
      this.toast("Passagem desarmada.")
      return
    }
    if (!this.engine.cancelTransition().ok) this.notice("nada para cancelar")
  },

  storedLoop() {
    try {
      return this.loopStorage?.getItem(SET_LOOP_KEY) !== "off"
    } catch {
      return true
    }
  },

  actAuto() {
    this._autoKeyAt = performance.now()
    this.pushEvent("toggle_auto", {})
  },

  // , and . walk a stopped deck's needle through its sung lines: the same cue
  // path as clicking a line, and the same refusal on air.
  actLyricStep(dir) {
    const target = lyricStepDeck(["a", "b"].map(d => ({
      id: d,
      lines: this.tracks[d]?.lyrics,
      audible: this.engine.decks[d].audible(),
      open: !!byId(`dj-lyrics-${d}`)?.open,
    })))
    const d = target.deck
    if (target.refusal === "none") return this.notice("Nenhum deck com letra para percorrer.")
    if (target.refusal === "on_air")
      return this.notice(`Deck ${d.toUpperCase()} no ar: a letra só posiciona um deck parado.`)
    if (target.refusal) return this.notice("Dois decks parados: abra a letra do deck que quer posicionar.")
    const line = stepLine(this.tracks[d].lyrics, needleMs(this.engine.decks[d]), dir)
    if (!line)
      return this.notice(`Deck ${d.toUpperCase()}: não há linha cantada ${dir > 0 ? "depois" : "antes"} da agulha.`)
    this.engine.cueTo(d, line.ms)
  },

  // A pílula de notificação sobre o console: um aviso por vez, some
  // sozinha — a resposta imediata dos atalhos (o log guarda a história).
  toast(msg) {
    const inTrip = byId("dj-trip")?.open
    const el = byId(inTrip ? "trip-toast" : "dj-toast")
    if (!el) return
    // A native modal is a separate top layer. Publish to its status
    // region OR the console's, never to both.
    this.clearToast(inTrip ? "dj-toast" : "trip-toast")
    el.textContent = msg
    el.dataset.show = "true"
    clearTimeout(this._toastTimer)
    this._toastTimer = setTimeout(() => {
      el.dataset.show = "false"
    }, 2800)
  },

  clearToast(id) {
    const el = byId(id)
    if (!el) return
    el.dataset.show = "false"
    if (el.textContent) el.textContent = ""
  },

  notice(msg) {
    this.log(msg)
    this.toast(msg)
  },

  log(msg) {
    const log = byId("dj-log")
    if (!log) return
    const at = new Date()
    const line = document.createElement("p")
    line.textContent =
      `${String(at.getHours()).padStart(2, "0")}:${String(at.getMinutes()).padStart(2, "0")} · ${msg}`
    log.prepend(line)
    while (log.children.length > 14) log.lastChild.remove()
  },

  armHint(hint) {
    const deck = this.engine.armHint(hint)
    if (deck === null) {
      if (this.pendingHint === hint) this.pendingHint = null
      return
    }
    if (deck === false) {
      // O deck ocioso ainda solta a cauda da transição anterior — o loop
      // de pintura tenta de novo até ele liberar.
      this.pendingHint = hint
      return
    }
    this.pendingHint = null
    this.hint = {...hint, deck}
    hint.track.launchMs = Math.round(this.engine.decks[deck].platterTime() * 1000)
    this.tracks[deck] = hint.track
    this.renderDeckStatics(deck, hint.track)
    this.loadWave(deck, hint.track)
    this.pushEvent("hint_armed", {deck, track_id: hint.track.id})
    this.log(`próxima armada no deck ${deck.toUpperCase()}: ${hint.track.title}`)
  },

  // Executa uma carga vinda do servidor; false = deck ainda audível.
  applyLoad({deck, track, autoplay, at_ms}) {
    const loaded = this.engine.loadDeck(deck, track, {autoplay, atMs: at_ms || 0})
    if (loaded === "unchanged") return true
    if (!loaded) return false
    if (this.pendingLoad?.deck === deck) this.pendingLoad = null
    if (!autoplay) {
      if (this.engine.snapshot().activeDeck === deck && !this.engine.sessionDeck() && track.id !== this.lastPlayedId) this.lastPlayedId = null
      let replaced = null
      const idle = this.engine.snapshot().activeDeck === "a" ? "b" : "a"
      const hint = this.pendingHint && deck === idle ? this.pendingHint : this.hint
      if (hint && deck === idle && (hint === this.pendingHint || hint.deck === deck)) {
        replaced = hint.track.id
        const transition = hint.transition && {...hint.transition, to_ms: null}
        this.hint = {...hint, deck, track, transition}
        if (this.pendingHint) this.engine.armHint(this.hint)
        this.pendingHint = null
      }
      this.pushEvent("deck_loaded", {deck, track_id: track.id, replaced_hint_id: replaced})
    }
    track.launchMs = at_ms ?? 0
    this.tracks[deck] = track
    this.renderDeckStatics(deck, track)
    this.loadWave(deck, track)
    this.log(`deck ${deck.toUpperCase()} ← ${track.title}`)
    return true
  },

  // A record that takes the floor answers whatever load was waiting to fill the silence.
  onAir(trackId) {
    this.lastPlayedId = trackId
    this.pendingLoad = null
  },

  retryPendingLoad() {
    const pending = this.pendingLoad
    if (!pending) return
    if (pending.autoplay && pending.set_id !== this.setId) {
      this.pendingLoad = null
      return
    }
    this.applyLoad(pending)
  },

  clearDeckStatics(d) {
    byId(`dj-opening-${d}`).hidden = true
    this.loopControls[d].loaded(false)
    byId(`dj-markcue-${d}`).disabled = true
    this.setVinyl(d, null)
    const marks = byId(`dj-marks-${d}`)
    if (marks) marks.innerHTML = ""
    for (let n = 1; n <= HOT_CUE_PADS; n++) {
      const pad = byId(`dj-pad-${d}-${n}`)
      const lab = byId(`dj-padlab-${d}-${n}`)
      if (pad) {
        pad.disabled = true
        delete pad.dataset.ms
        pad.title = `Hot cue ${n}`
        pad.style.borderColor = ""
        pad.style.color = ""
      }
      if (lab) lab.textContent = "—"
    }
    const bpmEl = byId(`dj-jogbpm-${d}`)
    if (bpmEl) bpmEl.textContent = ""
  },

  // Decodifica e guarda o envelope de picos; se o deck trocar de faixa
  // no meio, o resultado é descartado (o cache fica para a volta).
  loadWave(deck, track) {
    const source = this.engine.decks[deck]
    const load = source.loadToken
    const current = () => source.loadToken === load && this.tracks[deck]?.id === track.id
    this.waves[deck] = null
    loadPeaks(track.id, track.src, this.engine.ctx)
      .then((entry) => {
        if (current()) this.waves[deck] = entry
      })
      .catch(error => {
        if (error.name === "AbortError" || !current()) return
        this.waves[deck] = {failed: true}
        this.log(`sem forma de onda para ${track.title}`)
      })
  },

  paintWaves() {
    // O ponto de disparo do AUTO entra na onda do deck ATIVO — dá pra
    // VER o corte chegando, não só o countdown.
    const snap = this.engine.snapshot()
    this.showTimeline.paint(snap)
    // Only the scrolling canvas disappears. Keep the overview and lyric
    // navigation on the live platter even while the desk is covered.
    const showWave = !document.hidden && !this.tripDialog.open && !this.sourceWorkspace.inSources()
    const fireMs = showWave && snap.auto ? this.engine.firePointMs() : null
    const lyricsBand = showWave && ["a", "b"].some(d => this.tracks[d]?.lyrics?.length)
    for (const d of ["a", "b"]) {
      const deck = this.engine.decks[d]
      const track = this.tracks[d]
      const markers = track?.visibleMarkers ?? track?.markers
      const wave = this.waves[d]
      const failed = wave && wave.failed
      // Follow the scratch read-head so the wave scrolls WITH the scratch
      // (the media clock is frozen while scratching — the wave looked stuck).
      const scratchS = this.engine.scratchPosSec(d)
      const position = scratchS ?? deck.platterTime()
      this.recordMaps[d].paint(wave, position)
      if (showWave) this.waveViews[d].draw({
        entry: failed ? null : wave,
        posS: position,
        playing: deck.audible() || scratchS != null,
        accent: ACCENTS[d],
        windowS: waveWindow(deck),
        bpm: deck.bpm,
        gridPhaseMs: gridPhase(track),
        launchMs: track?.opening ? track.launchMs : null,
        reviewMs: track?.opening?.confidence === "review" ? track.opening.suggested_ms : null,
        markers,
        lyrics: track?.lyrics,
        lyricsBand,
        ...this.fxBooth?.wave(d, position * 1000, failed ? null : wave),
        loop: this.engine.loopState(d),
        fireMs: d === snap.activeDeck ? fireMs : null,
        label:
          track && failed
            ? `sem forma de onda para ${track.title}`
            : track
              ? `decodificando ${track.title}…`
              : "",
      })
      // Holding Cue to audition a line is not going on air: keep the list open.
      this.followLyrics(d, position, deck.audible() && deck.cueState !== "preview")
    }
  },

  // The lyric list is a stopped-deck tool: it marks the line under the needle,
  // keeps it in view, and folds away when the deck goes on air so it never
  // covers the countdown. LiveView patches drop aria-current, so read the DOM.
  followLyrics(d, posS, audible) {
    const list = byId(`dj-lyrics-${d}`)
    this.wasAudible ||= {}
    const started = audible && !this.wasAudible[d]
    this.wasAudible[d] = audible
    if (!list) return
    if (started && list.open) {
      if (list.contains(document.activeElement)) list.querySelector("summary").focus({preventScroll: true})
      foldLyrics(list)
      markLyricsToggle(list)
      this.log(`Deck ${d.toUpperCase()} no ar: letra recolhida.`)
    }
    if (!list.open) return
    const ms = posS * 1000
    let current = null
    for (const line of list.querySelectorAll("[data-lyric-ms]")) {
      if (Number(line.dataset.lyricMs) > ms) break
      current = line
    }
    const marked = list.querySelector("[aria-current]")
    if (marked === current) return
    marked?.removeAttribute("aria-current")
    if (!current) return
    current.setAttribute("aria-current", "true")
    followLyricRow(current, marked)
  },

  // Keyboard E / S / R (booth_keyboard.js): one-click effects, Shift for the other deck.
  actThrow(kind, other) {
    this.fxBooth?.key(kind, other)
  },

  // Keyboard N: Auto's next effect on that deck leaves the roteiro, or comes back.
  actSkipFx(other) {
    if (this.fxBooth) this.pautas?.[this.fxBooth.keyDeck(other)].skipNext()
  },

  // The spinning vinyl label: album art if present, else initials on the
  // track's stable gradient (matching every other cover in the app).
  setVinyl(d, track) {
    const face = byId(`dj-vinyl-face-${d}`)
    const img = byId(`dj-vinyl-img-${d}`)
    if (!face || !img) return
    if (!track) {
      face.textContent = ""
      face.style.background = "linear-gradient(135deg,#1a1c24,#0e0f15)"
      img.removeAttribute("src")
      img.style.display = "none"
      return
    }
    face.textContent = track.initials || "♪"
    if (track.art_a && track.art_b) {
      face.style.background = `linear-gradient(135deg,${track.art_a},${track.art_b})`
    }
    if (track.cover) {
      img.onerror = () => (img.style.display = "none") // fall back to initials
      img.src = track.cover
      img.style.display = "block"
    } else {
      img.removeAttribute("src")
      img.style.display = "none"
    }
  },

  renderDeckStatics(d, track) {
    this.loopControls[d].loaded(true)
    byId(`dj-markcue-${d}`).disabled = false
    this.setVinyl(d, track)
    this.renderMarkers(d, track)
    const bpmEl = byId(`dj-jogbpm-${d}`)
    if (bpmEl) bpmEl.textContent = track.bpm ? `${Math.round(track.bpm)}` : ""
    const pitch = byId(`dj-pitch-${d}`)
    if (pitch) pitch.value = 50
    const plab = byId(`dj-pitchlab-${d}`)
    if (plab) plab.textContent = "0.0%"
  },

  renderMarkers(d, track) {
    const link = byId(`dj-opening-${d}`)
    const point = track.opening
    // Hide superseded analysis on both waveforms, keeping the actual cues intact.
    track.visibleMarkers = point
      ? (track.markers || []).filter(m => m.type !== "intro" || m.source !== "auto" ||
          (point.confidence === "review" && m.ms === point.suggested_ms))
      : (track.markers || [])
    link.hidden = !point
    if (point) {
      const planned = track.launchMs !== point.start_ms
      const seconds = (track.launchMs / 1000).toLocaleString("pt-BR")
      link.textContent = planned ? `Entrada · ${seconds} s` : point.summary
      link.title = (planned ? "Ponto desta carga." : point.description) + " Ajustar entrada na ficha."
      link.href = `/track/${track.recording_id || track.id}#track-markers`
      link.dataset.review = String(!planned && point.confidence === "review")
    }
    const marks = byId(`dj-marks-${d}`)
    const duration = this.engine.decks[d].el.duration
    const dur = Number.isFinite(duration) ? duration * 1000 : 0
    const COLORS = {cue: "#ffb020", intro: "#5ad1a0", outro: "#ff5d6c", vocal: "#a594f5"}
    if (marks) {
      marks.innerHTML = ""
      if (point && dur && track.launchMs > 0 && track.launchMs < dur) {
        const head = document.createElement("div")
        head.className = "dj-opening-region"
        head.style.width = (track.launchMs / dur * 100) + "%"
        marks.appendChild(head)
      }
      track.visibleMarkers.forEach((m) => {
        if (!dur || m.ms < 0 || m.ms >= dur) return
        const tick = document.createElement("div")
        tick.style.cssText =
          `position:absolute;top:0;bottom:0;left:${(m.ms / dur) * 100}%;` +
          `width:2px;background:${COLORS[m.type] || COLORS.cue}`
        if (m.type === "intro" && point?.confidence === "review" && m.ms === point.suggested_ms) {
          tick.style.background = "none"
          tick.style.borderLeft = "2px dashed var(--amber)"
        }
        marks.appendChild(tick)
      })
      // Where the voice is: each sung span as a faint bar under the cue ticks.
      for (const {fromMs, toMs} of lineSpans(track.lyrics, dur)) {
        if (!dur || fromMs < 0 || fromMs >= dur) continue
        const tick = document.createElement("div")
        tick.style.cssText =
          `position:absolute;bottom:0;height:3px;left:${(fromMs / dur) * 100}%;` +
          `width:max(1px, ${((toMs - fromMs) / dur) * 100}%);background:var(--color-ink-faint)`
        marks.appendChild(tick)
      }
    }
    const pads = hotCues(track.markers, dur)
    for (let n = 1; n <= HOT_CUE_PADS; n++) {
      const pad = byId(`dj-pad-${d}-${n}`)
      const lab = byId(`dj-padlab-${d}-${n}`)
      if (!pad || !lab) continue
      const m = pads[n - 1]
      if (m) {
        pad.disabled = false
        pad.dataset.ms = m.ms
        pad.style.borderColor = "#ffb02055"
        pad.style.color = "#ffb020"
        lab.textContent = m.label || fmt(m.ms)
        pad.title = `Hot cue ${n} · ${lab.textContent}`
      } else {
        pad.disabled = true
        delete pad.dataset.ms
        pad.title = `Hot cue ${n}`
        pad.style.borderColor = ""
        pad.style.color = ""
        lab.textContent = "—"
      }
    }
  },

  disconnectHeadphones(keepChoice = false) {
    if (!keepChoice) this.confirmedHeadphone = null
    this.rehearsal?.stop()
    this.cueRouteVersion++
    this.cueAudio.pause()
    this.cueAudio.srcObject = null
  },

  checkHeadphoneOutput(mainId) {
    const select = byId("dj-cue-device")
    if (!select.value || separateOutputs(mainId, select.value, this.audioOutputs)) return true
    this.disconnectHeadphones()
    select.value = ""
    this.log("Fone avulso desligado. Escolha duas saídas de áudio distintas e identificadas.")
    return false
  },

  routeHeadphones(select) {
    if (this.roomOutput?.missing) return
    const main = this.engine.ctx.sinkId
    let device = headphoneOutput(main, select.value, this.audioOutputs)
    if (select.value && !device) {
      device = headphoneOutput(main, this.confirmedHeadphone, this.audioOutputs)
      select.value = device || ""
      this.notice("Escolha o fone pelo nome, em uma saída separada da pista.")
      if (device && !this.cueAudio.paused && this.cueAudio.srcObject && this.cueAudio.sinkId === device) return
    }
    this.disconnectHeadphones(Boolean(device))
    if (!device || this.movingOutput || this.cueModeNow === "quad") return
    select.value = device
    const version = this.cueRouteVersion
    // Drivers may finish a sink switch after a second selection. Switch
    // in order, with the cue bus muted until the latest sink is ready.
    this.cueRouting = (this.cueRouting || Promise.resolve()).then(async () => {
      if (version !== this.cueRouteVersion) return
      const allowed = id => version === this.cueRouteVersion && !this.movingOutput && !this.roomOutput?.missing &&
        this.cueModeNow !== "quad" && separateOutputs(this.engine.ctx.sinkId, id, this.audioOutputs)
      const actual = await activateHeadphones(
        this.cueAudio, this.engine.cueStream(), device, this.confirmedHeadphone, allowed
      )
      if (version !== this.cueRouteVersion) return
      this.confirmedHeadphone = actual
      select.value = actual || ""
      if (actual === device) this.log("fone ativo na saída escolhida")
      else if (actual) this.notice("A troca falhou. O fone voltou à saída anterior.")
      else this.notice("Não foi possível ativar a saída do fone.")
    })
  },

  wireCue(deck) {
    const button = byId(`dj-cue-${deck}`)
    let down = false
    const press = () => {
      if (!down) this.engine.cueButton(deck, true)
      down = true
    }
    const release = () => {
      if (down) this.engine.cueButton(deck, false)
      down = false
    }
    button.addEventListener("pointerdown", (e) => {
      if (e.button !== 0) return
      // WebKit blurs a keyboard-focused button on mouse down, releasing Cue immediately.
      if (document.activeElement === button) e.preventDefault()
      button.setPointerCapture(e.pointerId)
      press()
    })
    button.addEventListener("pointerup", release)
    button.addEventListener("pointercancel", release)
    button.addEventListener("lostpointercapture", release)
    button.addEventListener("keydown", (e) => {
      if (e.key !== " " && e.key !== "Enter") return
      e.preventDefault()
      if (!e.repeat) press()
    })
    button.addEventListener("keyup", (e) => {
      if (e.key !== " " && e.key !== "Enter") return
      e.preventDefault()
      release()
    })
    button.addEventListener("blur", release)
    button.addEventListener("click", (e) => {
      if (e.detail === 0) { press(); release() }
    })
  },

  applyPitch(d, v, midiStep = 0) {
    // v ∈ [0,1] → rate ∈ [0.80, 1.20] = ±20% (bem lento a bem rápido).
    const rate = 0.8 + v * 0.4
    this.engine.setRate(d, rate, midiStep * 0.4)
    const lab = byId(`dj-pitchlab-${d}`)
    if (lab) lab.textContent = `${((this.engine.decks[d].baseRate - 1) * 100).toFixed(1)}%`
  },

  applySync(d) {
    const deck = this.engine.decks[d]
    const other = this.engine.decks[d === "a" ? "b" : "a"]
    const matched = this.engine.sync(d)
    if (!(deck.bpm > 0 && other.bpm > 0)) {
      this.notice("O SYNC precisa de uma faixa com BPM em cada deck.")
      return
    }
    const message = syncFeedback(deck, other, matched)
    if (matched) this.log(message)
    else this.notice(message)
  },

  setMeter(id, level) {
    const el = byId(id)
    if (el) el.style.height = `${Math.min(Math.round(level * 140), 100)}%`
  },

  paintDeck(d) {
    const deck = this.engine.decks[d]
    const track = this.tracks[d]
    const dur = deck.el.duration
      ? deck.el.duration * 1000
      : (track && track.duration_ms) || 0
    const scratchPosition = this.engine.scratchPosSec(d)
    paintDeckStatus(this.mediaReadouts[d], deck, scratchPosition)
    paintPitchWait(this.pitchWaitLabels[d], deck)
    const posS = scratchPosition ?? deck.platterTime()
    const pos = posS * 1000
    const elapsed = byId(`dj-el-${d}`)
    const rem = byId(`dj-rem-${d}`)
    paintText(elapsed, fmt(pos))
    paintText(rem, `−${fmt(Math.max(dur - pos, 0))}`)
    // BPM efetivo AO VIVO (muda com pitch/sync/bend) + o alvo do outro
    // deck, para casar tempos na mão vendo os dois números.
    const bpmEl = byId(`dj-jogbpm-${d}`)
    if (bpmEl && track && track.bpm) {
      paintText(bpmEl, (track.bpm * deck.playbackRate).toFixed(1))
    }
    const target = byId(`dj-target-${d}`)
    if (target) paintTempoTarget(target, deck, this.engine.decks[d === "a" ? "b" : "a"])
    this.fxBooth?.paint(d, pos)
    this.loopControls?.[d].paint(pos)
    this.pautas?.[d].paint(pos)
    const ring = byId(`dj-jogring-${d}`)
    if (ring) {
      const deg = dur ? (pos / dur) * 360 : 0
      ring.style.background =
        `conic-gradient(${ACCENTS[d]} ${deg}deg, rgba(255,255,255,.06) 0deg)`
    }
    // The vinyl label spins with the audio: the media position when
    // playing, the scratch read-head when scratching (so the disquinho
    // turns back and forth WITH the scratch, as one thing). ~1.8 s/rev.
    const vinyl = byId(`dj-vinyl-${d}`)
    if (vinyl && !this.reducedMotion.matches) {
      const deg = ((posS / 1.8) * 360) % 360
      vinyl.style.transform = `translate(-50%,-50%) rotate(${deg}deg)`
    }
    const cue = byId(`dj-cue-${d}`)
    const held = String(!!deck.cueState)
    if (cue.ariaPressed !== held) cue.ariaPressed = held
    // Play latches a Cue preview. Pause only becomes available after that handoff.
    const play = byId(`dj-play-${d}`)
    const playing = deck.audible() && deck.cueState !== "preview"
    if (play.ariaPressed !== String(playing)) {
      play.ariaPressed = String(playing)
      const icon = byId(`dj-playicon-${d}`)
      icon.classList.toggle("hero-play-solid", !playing)
      icon.classList.toggle("hero-pause-solid", playing)
    }
    // O pitch na tela segue o baseRate real — SYNC (botão, MIDI ou o
    // auto-sync do xfade/grave) nunca mais deixa o fader mentindo.
    const pitchLab = byId(`dj-pitchlab-${d}`)
    paintText(pitchLab, `${((deck.baseRate - 1) * 100).toFixed(1)}%`)
    const pitchEl = byId(`dj-pitch-${d}`)
    const position = ((deck.baseRate - 0.8) / 0.4) * 100
    if (pitchEl && Math.abs(pitchEl.valueAsNumber - position) > 0.125) pitchEl.value = position
  },

  // UI mirror of the manual-fire palette: which direction a click would
  // take (crossfader decides "no ar"), and whether firing makes sense.
  paintTransitions() {
    const from = this.engine.audibleDeck()
    const to = from ? (from === "a" ? "b" : "a") : null
    const ready = !!(from && this.tracks[to])
    const chip = byId("dj-tdir")
    const label = ready ? `${from.toUpperCase()} ▸ ${to.toUpperCase()}`
      : from ? `Carregue ${to.toUpperCase()}` : "Dê play"
    if (chip && chip.textContent !== label) {
      chip.textContent = label
      chip.style.color = ready ? ACCENTS[from] : ""
      chip.previousElementSibling.hidden = !ready
    }
    const disabled = !ready || !!this.engine.passage()
    for (const btn of this.fireBtns || []) {
      if (btn.disabled !== disabled) btn.disabled = disabled
    }
    markPlanned(this.fireBtns || [], this.hint?.transition?.type)
  },

  // O mesmo texto vale pro card do mixer e pro overlay da viagem.
  paintCountdown(snapshot) {
    const {text, color, label, time} = this.countdownState(snapshot)
    const clock = byId("dj-passage-clock")
    if (clock.hidden !== !time) clock.hidden = !time
    if (time) {
      const arrival = byId("dj-passage-arrival")
      if (arrival.textContent) arrival.textContent = ""
      if (clock.firstElementChild.textContent !== label) clock.firstElementChild.textContent = label
      if (clock.lastElementChild.textContent !== time) clock.lastElementChild.textContent = time
    }
    for (const id of ["dj-countdown", "trip-countdown"]) {
      const el = byId(id)
      if (el) {
        if (el.textContent !== text) el.textContent = text
        el.style.color = color
      }
    }
  },

  countdownState(snapshot) {
    const hint = this.hint
    const passage = this.engine.passage()
    if (passage) {
      if (this.roomOutput?.missing) return {text: "Passagem guardada · escolha a saída da pista", color: ""}
      const clock = passageClock(passage, this.engine.decks[passage.pair.from], this.engine.ctx.state)
      return {...clock, color: ""}
    }
    const snap = snapshot || this.engine.snapshot()
    // O silêncio do agradecimento vem ANTES de tudo: não há hint nem
    // deck tocando aqui — e é exatamente isso que a tela deve dizer.
    if (snap.waitingForNext || (snap.breather?.remainingMs === 0 && !snap.hintReady)) {
      return {text: "Carregando a próxima faixa…", color: "#ffb020"}
    }
    if (snap.breatherTail) return {text: "Fim da faixa · respiro a seguir", color: "#ffb020"}
    if (snap.breather) {
      const s = Math.ceil(snap.breather.remainingMs / 1000)
      return {text: `Respiro · próxima em ${s}s`, color: "#ffb020"}
    }
    const active = snap.activeDeck
    if (!hint || !active || !snap[active].playing) return {text: "—", color: ""}
    if (!snap.auto) return {text: "manual", color: ""}
    // Entrada SEQ: não há blend planejado — a faixa toca até o fim e
    // corta. Dizer QUANDO, em vez de um "—" mudo.
    if (!hint.transition) {
      const left = listeningMs(this.engine.decks[active], snap[active].durMs - snap[active].posMs)
      return {
        text: left > 0 ? `Corte no fim em ${countdownTime(left)}` : "Corte no fim",
        color: left <= 10_000 ? "#ffb020" : "",
      }
    }
    // O deck da próxima ainda não está pronto: o AUTO não vai disparar
    // o blend — avisar em vez de prometer um countdown que não vale.
    if (!snap.hintReady) return {text: "Carregando o outro deck…", color: "#ffb020"}
    // A verdade do ENGINE (re-clamp + adiamentos), não o número do
    // servidor — os dois divergem em arquivos com duração VBR mentirosa.
    const fireMs = this.engine.firePointMs()
    if (!Number.isFinite(fireMs)) return {text: "Aguardando o fim", color: ""}
    const remaining = listeningMs(this.engine.decks[active], fireMs - snap[active].posMs)
    // Fronteira de respiro: a música vai até o FIM e a pista agradece —
    // o countdown avisa o caráter da chegada, não só o quando.
    if (hint.transition["breather"]) {
      return {
        text: remaining > 0 ? `Respiro em ${countdownTime(remaining)}` : "Respiro",
        color: "#ffb020",
      }
    }
    return {
      text: remaining > 0 ? `em ${countdownTime(remaining)}` : "agora",
      color: remaining <= 10_000 ? "#ff5d6c" : remaining <= 30_000 ? "#ffb020" : "",
    }
  },

  paintTrip() {
    const trip = byId("dj-trip")
    if (!trip?.open) return
    const snap = this.engine.snapshot()
    const active = snap.activeDeck
    const track = active && this.tracks[active]
    const next = this.hint && this.hint.track
    const candidates = [this.tracks.a, this.tracks.b, next]
    this.setTripText("trip-transport-label", tripTransportLabel(snap, active && this.engine.decks[active]))
    this.setTripText("trip-title", track ? track.title : "—")
    this.setTripText("trip-artist", (track && track.artist) || "")
    this.setTripText("trip-version", tripVersionPath(track, candidates))
    this.setTripText(
      "trip-pos",
      active && snap[active].durMs
        ? `${fmt(snap[active].posMs)} / ${fmt(snap[active].durMs)}`
        : ""
    )
    this.setTripText("trip-next", next ? next.title : "Sem próxima armada")
    this.setTripText("trip-next-artist", (next && next.artist) || "")
    this.setTripText("trip-next-version", tripVersionPath(next, candidates))
    this.setTripText("trip-next-transition", tripTransitionLabel(this.hint))
    const auto = byId("trip-auto")
    if (auto) {
      const text = snap.auto ? "AUTO: ligado" : "AUTO: desligado"
      if (auto.textContent !== text) auto.textContent = text
      auto.style.color = snap.auto ? "#ffb020" : ""
    }
  },

  // textContent num rAF: só escreve quando muda (evita relayout à toa).
  setTripText(id, text) {
    const el = byId(id)
    if (el && el.textContent !== text) el.textContent = text
  },

  applyMidi(a) {
    switch (a.type) {
      case "play":
        if (a.pressed) this.engine.playPause(a.deck)
        break
      case "cue":
        this.engine.cueButton(a.deck, a.pressed)
        break
      case "sync":
        if (a.pressed) this.applySync(a.deck)
        break
      case "pitch":
        this.applyPitch(a.deck, a.value, 1 / 126)
        break
      case "level": {
        // Volume saiu dos knobs de level (fica no talo; a mixagem é no
        // crossfader). No foco Efeitos eles viram FX do deck focado:
        // level A → Filtro, level B → Eco. Fora dele, inertes.
        if (this.focus.section === "efeitos") {
          const map = FX_DECK[this.focus.deck]
          this.applyFxKnob(a.deck === "a" ? map.filtro : map.eco, a.value)
        }
        break
      }
      case "crossfader":
        this.engine.setCrossfader(a.value, 1 / 127)
        break
      case "master_gain":
        this.engine.setMasterLevel(a.value * 1.2)
        break
      case "pfl":
        if (a.pressed) this.engine.togglePfl(a.deck)
        break
      case "cue_gain":
        this.applyCueKnob(a.value)
        break
      case "hotcue": {
        if (!a.pressed) break
        const pad = byId(`dj-pad-${a.deck}-${a.index}`)
        if (pad && pad.dataset.ms) this.engine.cueTo(a.deck, Number(pad.dataset.ms))
        break
      }
      case "autoloop":
        if (a.pressed) this.engine.beatLoop(a.deck, [1, 2, 4, 8][a.index - 1])
        break
      case "focus":
        // Pads SAMPLER: 1 Biblioteca · 2 Fila · 3 Efeitos · 4 Transições.
        if (a.pressed) {
          const target = [
            ["lista", "biblioteca"],
            ["lista", "fila"],
            ["efeitos", null],
            ["transicoes", null],
          ][a.index - 1]
          if (target) this.setFocusSection(target[0], target[1])
        }
        break
      case "jog_touch":
        this.engine.jogTouch(a.deck, a.pressed, a.inputTime)
        break
      case "jog_turn":
        this.engine.jogTurn(a.deck, a.delta, a.inputTime)
        break
      case "browse":
        if (a.delta === 0) break
        this.revealControllerShelf(this.focus.section)
        if (this.focus.section === "lista") this.moveCursor(a.delta)
        else this.moveFocus(a.delta)
        break
      case "browse_press":
        // Ação do foco: na lista alterna Fila ↔ Biblioteca; nos efeitos
        // alterna/zera o item; nas transições DISPARA a focada.
        if (a.pressed) {
          if (this.focus.section === "lista") this.revealControllerShelf("lista")
          this.focusAction()
        }
        break
      case "load_a":
        if (a.pressed) this.loadCursor("a")
        break
      case "load_b":
        if (a.pressed) this.loadCursor("b")
        break
    }
  },

  // ── knobs giratórios (filtro/eco por deck + punch) ─────────────────
  // O range escondido é o modelo; arraste vertical / roda / duplo clique
  // mudam o .value e disparam "input" (o listener existente chama o
  // engine; o render redesenha). Mudanças programáticas (foco/cue/reset)
  // chamam renderKnobById para redesenhar sem re-disparar o engine.
  initKnobs() {
    for (const knob of this.el.querySelectorAll("[data-knob]")) {
      const input = knob.querySelector(".dj-knob-native")
      if (!input) continue
      const span = () => Number(input.max) - Number(input.min)
      const commit = (v) => {
        const nv = Math.max(Number(input.min), Math.min(Number(input.max), Math.round(v)))
        if (String(nv) !== input.value) {
          input.value = nv
          input.dispatchEvent(new Event("input", {bubbles: true}))
        }
      }
      input.addEventListener("input", () => this.renderKnob(knob, input))
      let pointer = null, startY = 0, startVal = 0
      input.addEventListener("pointerdown", (e) => {
        if (e.button !== 0 || pointer !== null) return
        input.setPointerCapture(e.pointerId)
        pointer = e.pointerId
        startY = e.clientY
        startVal = Number(input.value)
        e.preventDefault()
      })
      input.addEventListener("pointermove", (e) => {
        if (e.pointerId === pointer) commit(startVal + ((startY - e.clientY) / 150) * span())
      })
      const release = (e) => {
        if (e.pointerId === pointer) pointer = null
      }
      for (const type of ["pointerup", "pointercancel", "lostpointercapture"]) {
        input.addEventListener(type, release)
      }
      input.addEventListener(
        "wheel",
        (e) => {
          e.preventDefault()
          commit(Number(input.value) + (e.deltaY < 0 ? 1 : -1) * (span() / 40))
        },
        {passive: false}
      )
      input.addEventListener("dblclick", () => {
        const bip = knob.dataset.bipolar === "true"
        commit(bip ? (Number(input.min) + Number(input.max)) / 2 : Number(input.min))
      })
      if (input.getAttribute("aria-keyshortcuts") === "0") {
        input.addEventListener("keydown", e => {
          if (e.key !== "0" || e.ctrlKey || e.altKey || e.metaKey || e.shiftKey) return
          e.preventDefault()
          e.stopPropagation()
          commit(0)
        })
      }
      this.renderKnob(knob, input)
    }
  },

  renderKnob(knob, input) {
    input = input || knob.querySelector(".dj-knob-native")
    if (!input) return
    const min = Number(input.min), max = Number(input.max), val = Number(input.value)
    const t = max > min ? (val - min) / (max - min) : 0
    const sweep = 270
    const accent = knob.dataset.accent || "#8b7bf0"
    const track = "rgba(255,255,255,.08)"
    const face = knob.querySelector(".dj-knob-face")
    const rotor = knob.querySelector(".dj-knob-rotor")
    const num = knob.querySelector(".dj-knob-num")
    if (face && knob.dataset.bipolar === "true") {
      const c = sweep / 2, v = t * sweep
      const lo = Math.min(c, v), hi = Math.max(c, v)
      face.style.background = `conic-gradient(from -135deg, ${track} 0deg ${lo}deg, ${accent} ${lo}deg ${hi}deg, ${track} ${hi}deg ${sweep}deg, transparent ${sweep}deg)`
    } else if (face) {
      const v = t * sweep
      face.style.background = `conic-gradient(from -135deg, ${accent} 0deg ${v}deg, ${track} ${v}deg ${sweep}deg, transparent ${sweep}deg)`
    }
    if (rotor) rotor.style.transform = `rotate(${-135 + t * sweep}deg)`
    if (num) num.textContent = `${val}${knob.dataset.unit || ""}`
    const response = input.getAttribute("aria-controls")
    if (response) paintFilter(input, byId(response))
  },

  renderKnobById(id) {
    const input = byId(id)
    const knob = input && input.closest("[data-knob]")
    if (knob) this.renderKnob(knob, input)
  },

  // ── scratch: drag the on-screen platter (mouse = touch), or hold the
  // panel pad to auto-scratch the idle deck; speed bar + crossfader ride ──
  scratchTarget() {
    const air = this.engine.audibleDeck && this.engine.audibleDeck()
    if (air) return air === "a" ? "b" : "a"
    if (this.engine.decks.b.trackId != null) return "b"
    if (this.engine.decks.a.trackId != null) return "a"
    return "b"
  },

  wireScratchPanel() {
    for (const btn of document.querySelectorAll("[data-dj-scratch-pat]")) {
      btn.addEventListener("click", () => {
        this.scratchPattern = btn.dataset.djScratchPat
        for (const b of document.querySelectorAll("[data-dj-scratch-pat]")) {
          b.dataset.on = b === btn ? "true" : "false"
        }
      })
    }
    const rate = byId("dj-scratch-rate")
    if (rate) {
      rate.addEventListener("input", (e) => {
        const r = Number(e.target.value)
        const cycles = ["½", "1", "2", "4"][r - 1]
        byId("dj-scratch-division").value = cycles
        rate.setAttribute("aria-valuetext", `${cycles} ${r <= 2 ? "ciclo" : "ciclos"} por batida`)
        this.engine.setAutoScratchRate("a", r)
        this.engine.setAutoScratchRate("b", r)
      })
    }
    const pad = byId("dj-scratch-pad")
    if (pad) {
      const start = (e) => {
        e.preventDefault()
        if (pad.dataset.on === "true") return
        this.engine.resume()
        const d = this.scratchTarget()
        const res = this.engine.startAutoScratch(d, this.scratchPattern)
        if (!res.ok) {
          const why = {empty: "deck sem faixa", not_ready: "aguarde a faixa carregar", held: "solte o prato primeiro"}[res.reason]
          this.log(`scratch: ${why || "indisponível"}`)
          return
        }
        this.scratchDeck = d
        pad.dataset.on = "true"
      }
      const end = () => {
        if (pad.dataset.on !== "true") return
        pad.dataset.on = "false"
        if (this.scratchDeck) this.engine.stopAutoScratch(this.scratchDeck)
        this.scratchDeck = null
      }
      pad.addEventListener("mousedown", start)
      window.addEventListener("mouseup", end)
      this._padWinUp = end // removed in destroyed() so it doesn't pile up
    }
    const sx = byId("dj-scratch-xfader")
    if (sx) {
      sx.addEventListener("input", (e) => this.engine.setCrossfader(Number(e.target.value) / 100))
      sx.addEventListener("pointerup", (e) => e.target.blur())
    }
  },

  paintScratchTarget() {
    const el = byId("dj-scratch-target")
    if (!el) return
    const d = this.scratchTarget()
    paintText(el, this.engine.decks[d].trackId != null ? `Deck ${d.toUpperCase()}` : "—")
  },

  moveCursor(delta) {
    if (this.railTab === "biblioteca" && !libraryReady()) return this.clearCursor()
    const rows = this.entryRows()
    if (!rows.length || !delta) return
    const index = rows.findIndex(row => row.dataset.trackId === this.cursorTrackId)
    const next = Math.min(Math.max(index + delta, 0), rows.length - 1)
    const row = rows[next]
    if (index === next && this.railTab === "biblioteca") {
      const resume = () => {
        if (this.pendingBrowse !== resume) return
        this.pendingBrowse = null
        if (row.isConnected && row.dataset.trackId === this.cursorTrackId) this.moveCursor(delta)
      }
      if (row.parentElement.requestLibraryPage?.(delta > 0, resume)) {
        this.pendingBrowse = resume
        return
      }
    }
    this.pendingBrowse = null
    this.cursorTrackId = row.dataset.trackId
    this.applyCursorOutline(rows)
    row.scrollIntoView({block: "nearest"})
  },

  entryRows() {
    const library = this.railTab === "biblioteca"
    const scope = byId(library ? "dj-lib-list" : "dj-queue-list")
    // The old rows can still be mounted while a new search is debouncing.
    if (!scope || (library && scope.dataset.query !== byId("dj-lib-query")?.value)) return []
    return Array.from(scope.querySelectorAll("[data-dj-entry]"))
  },

  applyCursorOutline(rows) {
    for (const row of rows) {
      row.style.outline = row.dataset.trackId === this.cursorTrackId ? "1px solid #ffb020" : ""
    }
  },

  clearCursor() {
    this.pendingBrowse = null
    this.cursorTrackId = null
    for (const row of document.querySelectorAll("[data-dj-entry]")) row.style.outline = ""
  },

  selectRail(tab) {
    if (tab !== this.railTab) this.clearCursor()
    this.railTab = tab
    this.requestedRail = tab
    this.pushEvent("rail_tab", {tab})
  },

  updated() {
    this.fxBooth?.refreshSet()
    const tab = this.el.dataset.railTab
    if (this.requestedRail === tab) this.requestedRail = null
    if (!this.requestedRail && tab !== this.railTab) {
      this.railTab = tab
      this.clearCursor()
    }
    const rows = this.entryRows()
    if (!rows.some(row => row.dataset.trackId === this.cursorTrackId)) this.cursorTrackId = null
    this.applyCursorOutline(rows)
  },

  loadCursor(deck) {
    if (this.railTab === "biblioteca" && !libraryReady()) {
      return this.notice("Aguarde a biblioteca atualizar e escolha a faixa antes do LOAD.")
    }
    const row = this.entryRows().find(r => r.dataset.trackId === this.cursorTrackId)
    // A track found only by its lyrics loads parked on the verse its row shows;
    // one found by its title loads at the start, as the DJ asked for the song.
    if (!row || this.pendingBrowse || (this.railTab === "biblioteca" && !row.getClientRects().length)) {
      return this.notice("Gire o browse para escolher uma faixa antes do LOAD.")
    }
    this.pushEvent("load_deck", {deck, track_id: row.dataset.trackId, at_ms: row.dataset.lyricMs})
  },

  // ── foco de seção (controladora sem trackpad) ──────────────────────

  // Os elementos destacados pelo foco atual: no Efeitos são os três
  // knobs (Filtro/Eco/Tom) do deck focado; nas Transições, os botões.
  focusRing() {
    if (this.focus.section === "efeitos") {
      const map = FX_DECK[this.focus.deck]
      return [map.filtro, map.eco, map.tom].map(byId).filter(Boolean)
    }
    if (this.focus.section === "transicoes") return this.fireBtns || []
    return []
  },

  // On a short desktop the sources and tools move to a collapsed
  // shelf. Reveal it before controller navigation, without taking
  // the keyboard focus from the DJ or opening it on transport events.
  revealControllerShelf(section) {
    if (section === "efeitos" || section === "transicoes") this.sourceWorkspace.showDesk()
    if (section !== "lista" && section !== "transicoes") return
    const toggle = byId("dj-workspace-expand")
    if (!toggle?.getClientRects().length) return
    toggle.setAttribute("aria-expanded", "true")
    if (section === "transicoes") byId("dj-details-trans").open = true
  },

  setFocusSection(name, railTab) {
    this.revealControllerShelf(name)
    this.clearFocusOutline()
    // Saindo da lista para efeitos/transições não há rail_tab nem patch do
    // servidor para limpar o cursor — apaga a marca das linhas na mão.
    if (name !== "lista") {
      this.clearCursor()
    }
    this.focus = {section: name, index: 0, deck: this.focus.deck || "a"}
    if (railTab) this.selectRail(railTab)
    // Efeitos agora moram nos decks (knobs sempre visíveis); só as
    // transições ainda ficam num <details> que pode estar fechado.
    if (name === "transicoes") {
      const d = byId("dj-details-trans")
      if (d) d.open = true
    }
    this.applyFocusOutline()
    const how =
      name === "efeitos"
        ? `deck ${this.focus.deck.toUpperCase()} — browse troca A↔B, os knobs de level viram Filtro/Eco/Tom`
        : "browse navega, cue level ajusta"
    const label = {
      lista: railTab === "biblioteca" ? "Biblioteca" : "Fila do set",
      efeitos: "Efeitos",
      transicoes: "Transições",
    }[name]
    this.log(`foco: ${label} — ${how}`)
  },

  moveFocus(delta) {
    // Efeitos: o browse escolhe o DECK (esquerda A, direita B) em vez de
    // andar item a item.
    if (this.focus.section === "efeitos") {
      const deck = delta < 0 ? "a" : "b"
      if (deck !== this.focus.deck) {
        this.clearFocusOutline()
        this.focus.deck = deck
        this.applyFocusOutline()
        this.log(`Efeitos → deck ${deck.toUpperCase()}`)
      }
      return
    }
    const ring = this.focusRing()
    if (!ring.length) return
    this.focus.index = Math.min(
      Math.max(this.focus.index + Math.sign(delta), 0),
      ring.length - 1
    )
    this.applyFocusOutline()
  },

  // Os inputs dos knobs são invisíveis (opacity 0) — o contorno de foco vai
  // no invólucro [data-knob] para aparecer em volta do botão giratório.
  focusTarget(el) {
    return (el && el.closest("[data-knob]")) || el
  },

  applyFocusOutline() {
    const ring = this.focusRing()
    // Efeitos destaca o DECK inteiro (os três knobs); as Transições
    // destacam só o botão no índice.
    const all = this.focus.section === "efeitos"
    ring.forEach((el, i) => {
      const on = all || i === this.focus.index
      const t = this.focusTarget(el)
      t.style.outline = on ? "2px solid #ffb020" : ""
      t.style.outlineOffset = on ? "2px" : ""
    })
    const focused = this.focusTarget(ring[all ? 0 : this.focus.index])
    if (focused) focused.scrollIntoView({block: "nearest"})
  },

  clearFocusOutline() {
    for (const el of this.focusRing()) {
      const t = this.focusTarget(el)
      t.style.outline = ""
      t.style.outlineOffset = ""
    }
  },

  // Aplica um valor 0..1 num knob de FX pelo id: mexe no range (modelo),
  // chama o engine e redesenha o knob. Ponte comum de MIDI e cue.
  applyFxKnob(knobId, v) {
    const spec = FX_KNOBS[knobId]
    const el = knobId && byId(knobId)
    if (!spec || !el) return
    const value = Math.round(spec.min + v * (spec.max - spec.min))
    el.value = value
    spec.set(this, value)
    this.renderKnobById(knobId)
  },

  // Apertar o knob do browse = "ação" do foco.
  focusAction() {
    if (this.focus.section === "lista") {
      this.selectRail(this.railTab === "fila" ? "biblioteca" : "fila")
      return
    }
    if (this.focus.section === "transicoes") {
      const btn = (this.fireBtns || [])[this.focus.index]
      if (btn && !btn.disabled) btn.click()
      else this.log("transição indisponível — nada no ar ou deck vazio")
      return
    }
    // Efeitos: zera Filtro/Eco/Tom do deck focado.
    const map = FX_DECK[this.focus.deck]
    for (const id of [map.filtro, map.eco, map.tom]) {
      this.applyFxKnob(id, (0 - FX_KNOBS[id].min) / (FX_KNOBS[id].max - FX_KNOBS[id].min))
    }
    this.log(`Efeitos do deck ${this.focus.deck.toUpperCase()} zerados`)
  },

  // Cue level: volume do fone quando o foco está na lista; comprimento
  // nas transições; TOM do deck focado nos efeitos.
  applyCueKnob(v) {
    if (this.focus.section === "lista") {
      this.engine.setCueLevel(v * 1.2)
      return
    }
    if (this.focus.section === "transicoes") {
      this.applyLen(1.5 + v * (20 - 1.5))
      return
    }
    this.applyFxKnob(FX_DECK[this.focus.deck].tom, v)
  },
}
