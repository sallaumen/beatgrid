import {announceOnAir} from "./on_air.js"
import {createEngine} from "./engine.js"
import {mountDeckFace} from "./deck_face.js"
import {mountOutputs} from "./outputs.js"
import {mountCrossfader} from "./crossfader.js"
import {paintTransitionEcho} from "./effect_feedback.js"
import {mountKnobs} from "./knobs.js"
import {mountScratchPanel} from "./scratch_panel.js"
import {mountTrip} from "./trip_screen.js"
import {cueChorus} from "./chorus_entry.js"
import {loopLength} from "./loop_controls.js"
import {mountPadModes} from "./pad_modes.js"
import {mountRehearsal} from "./rehearsal_panel.js"
import {mountController} from "./controller.js"
import {mountSourceWorkspace} from "./source_workspace.js"
import {mountQueueEdit} from "./queue_edit.js"
import {mountBoothKeyboard} from "./booth_keyboard.js"
import {mountBoothKeys} from "./booth_keys.js"
import {markPlanned, mountHandoff} from "./booth_tools.js"
import {lyricStepDeck, needleMs, stepLine} from "./lyric_step.js"
import {mountPassageScore} from "./passage_score_view.js"
import {scorePassage} from "./passage_score.js"
import {boothCountdown} from "./passage_clock.js"
import {mountShowTimeline, mountShowHistory} from "./show_timeline.js"
import {createPlacar, effectScorer, passageLance} from "./placar.js"
import {mountPlacar} from "./placar_view.js"
import {mountPauta} from "./pauta_view.js"
import {mountRecordMap} from "./record_map.js"
import {loadPeaks, mountDeckWave} from "./waveform.js"
import {mountProfileDraw} from "./fx_profile_panel.js"
import {gridPhase, mountFxBooth} from "./fx_booth.js"
import {fmt} from "./paint.js"
import {createReserve} from "./reserve.js"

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
const byId = (id) => document.getElementById(id)

const SET_LOOP_KEY = "beatgrid:set-loop"

export const DjConsole = {
  mounted() {
    this.setId = this.el.dataset.setId || null
    this.tracks = {a: null, b: null}
    this.played = new Set()
    this.waves = {a: null, b: null}
    this.paintCrossfader = mountCrossfader(
      byId("dj-mixer"), pos => this.engine.setCrossfader(pos)
    )
    this.hint = null
    this.pendingHint = null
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
          const name = origin === "rehearsal" ? this.rehearsal.name(type, true) : this.transitionName(type)
          this.handoff.start(event)
          this.showHistory.transition(event, name)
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
          const type = kind === "blend" ? "Crossfade" : this.transitionName(kind)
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
          this.toast(`${this.transitionName(type)}: transição encurtada pra caber no fim da faixa (${Math.round(factor * 100)}%)`)
        },
        planDowngraded: ({planned}) => {
          this.notice(`⚠ ${this.transitionName(planned)} não coube — a faixa acabou antes: corte seco`)
        },
        trackEnded: ({trackId}) => {
          this.hint = null
          this.lastPlayedId = null
          this.pushEvent("track_ended", {track_id: trackId})
          this.log("fim do set")
          this.playReserve(trackId)
        },
        deckError: ({deck, trackId, wasPlaying}) => {
          this.pushEvent("deck_error", {deck, track_id: trackId, was_playing: wasPlaying})
          this.log(`⚠ erro no deck ${deck.toUpperCase()} — pulando a faixa`)
          if (this.online) return
          if (wasPlaying) this.playReserve(trackId, true)
          else if (this.hint?.deck === deck) {
            // The server's address failed, not the copy that is here.
            if (this.hint.track.src?.startsWith("blob:")) this.reserve.drop(trackId)
            this.hint = null
            this.engine.clearHint()
            this.armReserve()
          }
        },
        xfadePos: ({pos}) => {
          this.paintCrossfader(pos)
          this.scratch?.crossfade(pos)
        },
        scratchPulseUnavailable: () => this.log("Scratch sem pulso confirmado · entrada por corte"),
        scratchReference: ({measured, bpm}) => this.log(measured
          ? `Scratch no pulso do áudio · ${Math.round(bpm)} BPM`
          : bpm ? `Scratch no toque · ${Math.round(bpm)} BPM da faixa` : "Scratch no toque · andamento de referência"),
        scratchEnded: ({deck}) => this.scratch?.ended(deck),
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
          this.faces[deck].durationChanged(this.tracks[deck])
        },
        loopTooLong: ({deck, beats}) => {
          const length = beats === 1 ? "1 tempo" : `${beats} tempos`
          this.notice(`O loop de ${length} passa do fim da faixa no deck ${deck.toUpperCase()}.`)
        },
        loopState: ({deck, on}) => {
          this.faces?.[deck].loopChanged()
          if (on) this.log(`loop ${loopLength(this.engine.decks[deck].loop).label} no deck ${deck.toUpperCase()}`)
        },
        punchApplied: ({level}) => this.knobs.show("dj-punch", Math.round(level * 100)),
        mixApplied: ({deck, mix}) => {
          this.faces[deck].showMix(mix)
          for (const [key, value] of [["filter", mix.filter], ["tom", mix.tone], ["echofx", mix.echo ?? 0]]) {
            this.knobs.show(`dj-${key}-${deck}`, Math.round(value * 100))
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
          for (const key of ["filter", "echofx", "tom"]) this.knobs.show(`dj-${key}-${deck}`, 0)
          // The chain reset puts the deck fader back at 1: the slider follows, or the next
          // play would jump in level without warning.
          this.faces[deck].showMix({level: 1, vinyl: false})
        },
        pflState: ({a, b}) => {
          byId("dj-pfl-a")?.setAttribute("aria-pressed", String(a))
          byId("dj-pfl-b")?.setAttribute("aria-pressed", String(b))
          window.dispatchEvent(new CustomEvent("dj:pfl-led", {detail: {a, b}}))
          this.log(`fone: deck A ${a ? "ligado" : "desligado"} · deck B ${b ? "ligado" : "desligado"}`)
        },
        roomOutputSuspended: () => this.notice("Áudio da pista suspenso. Confira a saída principal da mesa."),
        cueMode: event => this.outputs?.cueMode(event),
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
      hasPhones: () => this.outputs.phonesReady(),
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
        this.played.clear()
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
        this.faces[d].markers(track)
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
        this.faces[d].markers(track)
        this.faces[d].lyricsArrived()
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
      this.faces[deck].cleared()
      this.pushEvent("deck_ejected", {deck})
      this.log(`deck ${deck.toUpperCase()} ejetado`)
    })
    this.online = true
    // With no server every message is refused. The resync reports the state later.
    const push = this.pushEvent.bind(this)
    this.pushEvent = (...message) => {
      const sent = push(...message)
      sent?.catch(() => {})
      return sent
    }
    this.reserve = createReserve({
      inUse: url => ["a", "b"].some(d => this.engine.decks[d].el.src === url),
      onChange: () => this.paintReserve(),
    })
    this.handleEvent("dj_reserve", ({hints}) => this.reserve.set(hints))
    // The two transport buttons the server answers. The resync reports what they did.
    this.onOfflineClick = event => {
      const command = !this.online && event.target.closest?.("[phx-click]")?.getAttribute("phx-click")
      if (command !== "toggle_auto" && command !== "stop_all") return
      event.preventDefault()
      event.stopPropagation()
      if (command === "stop_all") this.stopBooth()
      else this.actAuto()
    }
    this.booth = this.el.closest("#dj-booth")
    this.booth.addEventListener("click", this.onOfflineClick, true)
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
    this.handleEvent("dj_stop", () => this.stopBooth())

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
    const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)")
    this.faces = Object.fromEntries(["a", "b"].map(d => [d, mountDeckFace({
      doc: document, d, engine: this.engine, accent: ACCENTS[d], reducedMotion, track: () => this.tracks[d],
      markCue: ms => this.pushEvent("mark_cue", {deck: d, ms}), log: msg => this.log(msg), notice: msg => this.notice(msg),
    })]))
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
      accents: ACCENTS, log: msg => this.log(msg), seeds, profileSet})
    this.pautas = Object.fromEntries(["a", "b"].map(d =>
      [d, mountPauta({root: byId(`dj-pauta-${d}`), d, fx: this.fxBooth})]))
    this.padModes = mountPadModes({doc: document, storage: padStorage})
    // Repetir set: ligado salvo se o DJ desligou neste navegador. O servidor
    // decide a próxima faixa, então a escolha guardada vai a ele no mount.
    this.loopStorage = padStorage
    this.pushEvent("set_loop", {on: this.storedLoop()})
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

    const {engine} = this
    this.knobs = mountKnobs({doc: document, root: this.el, drive: {
      "dj-filter-a": v => engine.setFilter("a", v), "dj-filter-b": v => engine.setFilter("b", v),
      "dj-echofx-a": v => engine.setEchoSend("a", v), "dj-echofx-b": v => engine.setEchoSend("b", v),
      "dj-tom-a": v => engine.setTone("a", v), "dj-tom-b": v => engine.setTone("b", v),
      "dj-punch": v => engine.setPunch(v),
    }})
    this.scratch = mountScratchPanel({doc: document, win: window, engine, log: msg => this.log(msg)})

    this.outputs = mountOutputs({
      doc: document, engine: this.engine, log: msg => this.log(msg), notice: msg => this.notice(msg),
      stopRehearsal: () => this.rehearsal.stop(),
      onRoom: available => {
        this.pushEvent("room_output", {available})
        this.engine.setRoomOutputAvailable(available)
        if (available) this.retryPendingLoad()
      },
    })

    // Exclusão mútua com o player global: uma única fonte audível.
    this.onForeignPlay = (e) => {
      if (e.detail.source !== "dj-console") {
        this.rehearsal.stop()
        this.engine.pauseAll()
      }
    }
    window.addEventListener("beatgrid:playing", this.onForeignPlay)
    this.onKeptBooth = () => this.notice("A cabine está tocando. Pause os decks para voltar à página anterior.")
    window.addEventListener("beatgrid:kept-booth", this.onKeptBooth)

    this.sourceWorkspace = mountSourceWorkspace(this.el.closest("#dj-booth"))
    this.controller = mountController({
      doc: document, win: window, engine, knobs: this.knobs, fireButtons: this.fireBtns, workspace: this.sourceWorkspace,
      desk: {sync: d => this.faces[d].sync(), pitch: (d, v, step) => this.faces[d].pitch(v, step), length: s => this.applyLen(s)},
      push: (event, payload) => this.pushEvent(event, payload), railTab: this.el.dataset.railTab,
      log: msg => this.log(msg), notice: msg => this.notice(msg),
    })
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
    this.keys = mountBoothKeys(document, () => this.fxBooth?.keyDeck() ?? "a")
    this.releaseKeyboard = mountBoothKeyboard(this, byId("dj-rehearse-dialog"))

    this.trip = mountTrip({
      doc: document, engine: this.engine, accents: ACCENTS, clearToast: id => this.clearToast(id),
      actions: {
        fire: () => this.actFire(), postpone: () => this.actPostpone(15_000),
        cancel: () => this.actCancel(), auto: () => this.actAuto(),
      },
    })

    this.stopAnnouncing = announceOnAir(() => [this.engine.snapshot(), this.tracks])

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
      for (const d of ["a", "b"]) {
        const ms = this.faces[d].paint()
        this.fxBooth.paint(d, ms)
        this.pautas[d].paint(ms)
      }
      this.paintWaves()
      this.rehearsal.update()
      const handoff = this.handoff.active ? this.engine.snapshot() : null
      if (handoff && !handoff.transitioning) this.handoff.clear()
      this.paintCountdown(handoff)
      this.trip.paint({tracks: this.tracks, hint: this.hint, waves: this.waves})
      this.paintTransitions()
      this.scratch.paint()
      if (this.pendingHint) this.armHint(this.pendingHint)
    }
    this.raf = requestAnimationFrame(tick)
  },

  // The server went away. The queue it planned goes on from this browser.
  disconnected() {
    if (!this.online) return
    this.online = false
    this.log("sem servidor: a cabine segue pela reserva")
    this.paintReserve()
    this.releaseUnloaded()
    this.armReserve()
  },

  // A record the server armed and never finished sending is armed again from the copy here.
  releaseUnloaded() {
    if (!this.lastPlayedId || !this.reserve.after(this.lastPlayedId)) return
    this.pendingHint = null
    const deck = this.hint && this.engine.decks[this.hint.deck]
    if (!deck || deck.audible() || (deck.ready() && !deck.el.error)) return
    this.hint = null
    this.engine.clearHint()
  },

  stopBooth() {
    this.engine.stopAll()
    this.programScore.clear()
    this.roomScore.clear()
    this.lastPlayedId = this.hint = this.pendingHint = this.pendingLoad = this.ranDry = null
    this.paintReserve()
  },

  // What the server does after each start: the next record goes to the idle deck.
  armReserve() {
    if (this.online || this.hint || this.pendingHint || !this.lastPlayedId) return
    const hint = this.reserve.after(this.lastPlayedId)
    if (hint) this.armHint(hint)
  },

  // A record ended or failed with nothing armed. As with a server, only Auto goes on alone after
  // an ending, and a failure on air is always covered.
  playReserve(trackId, failed = false) {
    const {auto, activeDeck} = this.engine.snapshot()
    if (this.online || !(auto || failed)) return
    const next = this.reserve.after(trackId)
    if (!next) {
      this.ranDry = {deck: activeDeck || "a", track_id: trackId, failed}
      this.lastPlayedId = null
      return
    }
    this.hint = this.pendingHint = null
    const load = {deck: activeDeck === "a" ? "b" : "a", track: next.track, autoplay: true,
      at_ms: next.transition?.to_ms ?? next.track.opening?.start_ms ?? 0, set_id: this.setId}
    if (!this.applyLoad(load)) this.pendingLoad = load
  },

  // The server wrote the Próxima card and cannot correct it now. Its next render takes it back.
  nameNext(deck, {track, transition_label}) {
    const card = byId("dj-next-card")
    if (!card) return
    const text = {deck: `Próxima · Deck ${deck.toUpperCase()}`, title: track.title, artist: track.artist || "—"}
    for (const el of card.querySelectorAll("[data-next]")) el.textContent = text[el.dataset.next]
    const kind = byId("dj-next-kind")
    if (kind) kind.textContent = transition_label || ""
    byId("dj-next-voices-glance")?.remove()
  },

  paintReserve() {
    const el = byId("dj-reserve")
    if (!el) return
    const {records, ms} = this.lastPlayedId ? this.reserve.ahead(this.lastPlayedId) : {records: 0, ms: 0}
    const size = records && `${records} ${records === 1 ? "música" : "músicas"}, ${Math.round(ms / 60_000)} min`
    const text = this.online ? (size ? `Reserva: ${size}` : "") : `Sem servidor · ${size || "reserva no fim"}`
    if (el.textContent !== text) el.textContent = text
    el.dataset.offline = String(!this.online)
  },

  reconnected() {
    this.online = true
    this.paintReserve()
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
      room_available: !this.outputs.roomMissing,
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
      played: [...this.played],
      ended: snap.auto || this.ranDry?.failed ? this.ranDry : null,
    })
    this.ranDry = null
  },

  destroyed() {
    cancelAnimationFrame(this.raf)
    this.stopAnnouncing()
    this.reserve.destroy()
    this.booth.removeEventListener("click", this.onOfflineClick, true)
    this.fxBooth?.destroy()
    this.placar?.destroy()
    for (const pauta of Object.values(this.pautas || {})) pauta.destroy()
    this.padModes?.destroy()
    this.showTimeline.destroy()
    this.programScore.destroy()
    this.roomScore.destroy()
    this.rehearsal.destroy()
    this.outputs.destroy()
    this.waveResize.disconnect()
    window.removeEventListener("resize", this.sizeWaves)
    this.waveViews.a.destroy()
    this.waveViews.b.destroy()
    this.recordMaps.a.destroy()
    this.recordMaps.b.destroy()
    this.controller.destroy()
    window.removeEventListener("beatgrid:playing", this.onForeignPlay)
    window.removeEventListener("beatgrid:kept-booth", this.onKeptBooth)
    this.releaseKeyboard()
    this.keys.destroy()
    this.sourceWorkspace.destroy()
    this.queueEdit.destroy()
    this.el.closest("#dj-booth")?.removeEventListener("click", this.onChorusCue)
    this.trip.destroy()
    clearTimeout(this._toastTimer)
    // Ends a scratch drag in flight, so it cannot outlive the page.
    for (const face of Object.values(this.faces)) face.destroy()
    this.scratch.destroy()
    this.knobs.destroy()
    if (window.__djEngine === this.engine) window.__djEngine = null
    this.engine.destroy()
  },

  // Ações compartilhadas entre o teclado e os botões do modo viagem.
  // Sucesso de fire/cancel vira toast nos callbacks do engine — aqui
  // só as recusas avisam.
  actFire() {
    const res = this.engine.fireHint()
    // With a set open and both decks empty, "the next one" is the first.
    const start = !res.ok && !this.tracks.a && !this.tracks.b &&
      document.querySelector('[phx-click="play_set"]:enabled')
    if (start) return start.click()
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
    if (!this.online) {
      const on = !this.engine.snapshot().auto
      this.engine.setAuto(on)
      this.notice(on ? "AUTO ligado" : "AUTO desligado")
      return
    }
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

  // The DJ reads the name on the pad that fires it, never the engine's id.
  transitionName(type) {
    const pad = this.fireBtns?.find(btn => btn.dataset.djFire === type)
    return pad?.textContent.trim() || "Troca"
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
    this.faces[deck].loaded(hint.track)
    this.loadWave(deck, hint.track)
    this.pushEvent("hint_armed", {deck, track_id: hint.track.id})
    if (!this.online) this.nameNext(deck, hint)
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
    this.faces[deck].loaded(track)
    this.loadWave(deck, track)
    this.log(`deck ${deck.toUpperCase()} ← ${track.title}`)
    return true
  },

  // A record that takes the floor answers whatever load was waiting to fill the silence.
  onAir(trackId) {
    this.lastPlayedId = trackId
    this.played.add(trackId)
    this.pendingLoad = this.ranDry = null
    if (!this.online) {
      // Nobody else drops a hint that follows another record: PLAY on the armed deck, or X.
      if (this.hint?.source_track_id !== trackId) this.hint = null
      if (this.pendingHint?.source_track_id !== trackId) this.pendingHint = null
    }
    this.armReserve()
    this.paintReserve()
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
    const showWave = !document.hidden && !this.trip.open && !this.sourceWorkspace.inSources()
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
      this.faces[d].followLyrics(position, deck.audible() && deck.cueState !== "preview")
    }
  },

  // Keyboard E / S / R (booth_keyboard.js): one-click effects, Shift for the other deck.
  actThrow(kind, other) {
    this.fxBooth?.key(kind, other)
  },

  // Keyboard N: Auto's next effect on that deck leaves the roteiro, or comes back.
  actSkipFx(other) {
    if (this.fxBooth) this.pautas?.[this.fxBooth.keyDeck(other)].skipNext()
  },

  setMeter(id, level) {
    const el = byId(id)
    if (el) el.style.height = `${Math.min(Math.round(level * 140), 100)}%`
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
    const {text, color, label, time} = boothCountdown({
      hint: this.hint, engine: this.engine, roomMissing: this.outputs.roomMissing, snapshot,
    })
    const clock = byId("dj-passage-clock")
    if (clock.hidden !== !time) clock.hidden = !time
    if (time) {
      const arrival = byId("dj-passage-arrival")
      if (arrival.textContent) arrival.textContent = ""
      if (clock.firstElementChild.textContent !== label) clock.firstElementChild.textContent = label
      if (clock.lastElementChild.textContent !== time) clock.lastElementChild.textContent = time
    }
    const card = byId("dj-countdown")
    if (card) {
      if (card.textContent !== text) card.textContent = text
      card.style.color = color
    }
    this.trip.countdown(text, color)
  },

  updated() {
    this.fxBooth?.refreshSet()
    this.controller.patched(this.el.dataset.railTab)
  },
}
