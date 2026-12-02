// The booth side of the one-click effects: the FX row on each deck, the jog
// ring, what the wave draws, and the copilot (Auto). The engine owns timing
// and sound (one_click_fx.js); this module only asks it to arm, listens to
// what it reports, and paints from the same plan. Nothing here schedules audio.

import {AUTO_LEVELS, AUTO_LEVEL_ORDER, DEFAULT_AUTO_LEVEL, finaleSpot, nextAutoSpot, ringReading, suggestions,
  throwShapes} from "./fx_visuals.js"
import {FX_BLOCKS, findSpot, sizeSpot} from "./one_click_fx.js"

const DECKS = ["a", "b"]
const REFUSED_MS = 600
const COPILOT_MS = 400 // a timer, not rAF: Auto keeps its rules with the tab in the background
const HOLD_MS = 280 // a press this long opens the block picker instead of arming

const FEED_MS = 6_000 // the feed line by the pads fades after this

const REASONS = {
  parado: "toque o deck para armar",
  "sem-bpm": "faixa sem BPM — marque o BPM na página da faixa",
  "sem-ponto": "não cabe uma frase inteira até o fim da faixa",
  "sem-linha": "nenhuma linha cantada nos próximos 16 tempos",
}

// The rest each throw needs after a line, as the engine counts it (one_click_fx.js minGapMs).
const NEEDS = {eco: "1 tempo", pingpong: "1 tempo", salao: "1,5 s"}

function clock(ms) {
  const s = Math.max(0, Math.floor(ms / 1000))
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`
}

function safeStorage() {
  try {
    return globalThis.localStorage ?? null
  } catch {
    return null // a private window may refuse storage: Auto then starts off every time
  }
}

const autoKey = d => `beatgrid:fx-auto:${d}`
const LEVEL_KEY = "beatgrid:fx-auto-level" // one sensitivity for the night, both decks

// "2 tempos", "1,5 tempo": the rest a level asks for, as the DJ reads it.
function beatsText(beats) {
  return `${String(beats).replace(".", ",")} ${beats >= 2 ? "tempos" : "tempo"}`
}

// The phase of the beat ruler the wave draws: the intro marker, else the first non-outro mark.
export function gridPhase(track) {
  const intro = track?.markers?.find(m => m.type === "intro") ||
    track?.markers?.find(m => m.type !== "outro" && m.type !== "vocal")
  return intro ? intro.ms : 0
}

// A deck's length is null until decode when the track has no stored duration; a
// default parameter only covers undefined, so say "unknown" explicitly.
const lengthMs = deck => deck.durationMs ?? Infinity

// track(d) returns the deck's loaded track payload; accents maps deck → colour.
// storage remembers Auto per deck between sessions (localStorage in the booth).
export function mountFxBooth({engine, doc, track, accents, log, notice, timers = globalThis, storage = safeStorage()}) {
  const byId = id => doc.getElementById(id)
  const live = {a: {}, b: {}} // deck → kind → the engine's last event (with its plan)
  const pilots = Object.fromEntries(DECKS.map(d => [d, {on: false, load: null, used: 0, lastIndex: -1, armed: null, spent: false, finale: false}]))
  const marks = {a: null, b: null} // cached suggestion marks per deck
  const rings = Object.fromEntries(DECKS.map(d => {
    const ring = byId(`dj-fxring-${d}`)
    return [d, ring && {ring, marks: [...ring.querySelectorAll("[data-mark]")], tail: ring.querySelector("[data-tail]")}]
  }))
  const aborts = new AbortController()
  let level = DEFAULT_AUTO_LEVEL
  try {
    const stored = storage?.getItem(LEVEL_KEY)
    if (AUTO_LEVELS[stored]) level = stored
  } catch { /* refused storage: the default level */ }
  const rules = () => AUTO_LEVELS[level]

  // The feed line under the deck's pads: what an effect did, or why it did not.
  // It fades on its own; the booth's event log keeps the history.
  function say(d, text, tone = "info") {
    log(`deck ${d.toUpperCase()} · ${text}`)
    const el = byId(`dj-fxfeed-${d}`)
    if (!el) return
    el.textContent = text
    el.dataset.tone = tone
    el.dataset.show = "true"
    timers.clearTimeout(el._hide)
    el._hide = timers.setTimeout(() => {
      el.dataset.show = "false"
    }, FEED_MS)
  }

  // Why a throw found no spot, in the DJ's terms, and where the next usable rest is.
  function refusal(d, kind, reason) {
    if (reason !== "sem-vao") return REASONS[reason] || reason
    const deck = engine.decks[d], loaded = track(d)
    const beat = 60_000 / deck.bpm
    const fits = mark => kind === "salao" ? mark.beats * beat >= 1_500 : mark.beats >= 1
    const next = suggestions(loaded?.lyrics || [], deck.bpm, lengthMs(deck))
      .find(mark => mark.atMs > deck.positionMs() && fits(mark))
    const why = `nenhuma linha deixa ${NEEDS[kind] || "1 tempo"} de pausa nos próximos 32 tempos`
    return next ? `${why} · a próxima pausa que serve é em ${clock(next.atMs)}` : `${why} · nenhuma até o fim da faixa`
  }

  const labelOf = button => button.dataset.name || button.getAttribute("aria-label")

  // beats: the block the DJ picked; without it the engine takes the recommended one.
  function fire(d, button, beats = null) {
    const loaded = track(d)
    const context = {lyrics: loaded?.lyrics || [], gridPhaseMs: gridPhase(loaded)}
    if (beats) context.beats = beats
    const result = engine.oneClickFx(d, button.dataset.throw, context)
    if (result.ok) {
      if (result.state === "off") say(d, `${labelOf(button)} cancelado`)
      return
    }
    say(d, `${labelOf(button)}: ${refusal(d, button.dataset.throw, result.reason)}`, "refused")
    button.dataset.state = "refused"
    timers.clearTimeout(button._refused)
    button._refused = timers.setTimeout(() => {
      if (button.dataset.state === "refused") button.dataset.state = "off"
    }, REFUSED_MS)
  }

  // The FX bank label reads Auto's budget while it rides the song; the button's name says it too.
  function paintPilot(d) {
    const {on, used} = pilots[d]
    const label = byId(`dj-copilot-count-${d}`)
    if (label) {
      label.textContent = on ? `${used}/${rules().budget}` : "FX"
      label.dataset.on = String(on)
    }
    const button = byId(`dj-copilot-${d}`)
    button?.setAttribute("aria-label", `Copiloto de efeitos do deck ${d.toUpperCase()}${on ? `, ${used} de ${rules().budget} usados` : ""}`)
  }

  // The sensitivity control on each deck shows the one level both decks share.
  function paintLevel() {
    const {label} = rules()
    for (const d of DECKS) {
      const button = byId(`dj-autolevel-${d}`)
      if (!button) continue
      button.dataset.level = level
      const value = button.querySelector?.("[data-level-value]")
      if (value) value.textContent = label
      button.setAttribute("aria-label", `Sensibilidade do Auto: ${label}. Toque para mudar.`)
    }
  }

  function cycleLevel(d) {
    level = AUTO_LEVEL_ORDER[(AUTO_LEVEL_ORDER.indexOf(level) + 1) % AUTO_LEVEL_ORDER.length]
    try {
      storage?.setItem(LEVEL_KEY, level)
    } catch { /* storage refused: the level still holds for this session */ }
    paintLevel()
    for (const deck of DECKS) paintPilot(deck)
    const {label, budget, minGapBeats} = rules()
    const loaded = track(d), spots = pilots[d].on && loaded?.lyrics?.length ? autoSpots(d) : null
    const here = spots == null ? "" : ` · ${spots} ${spots === 1 ? "respiro" : "respiros"} nesta faixa`
    say(d, `Sensibilidade do Auto: ${label} · até ${budget} por faixa, respiro de ${beatsText(minGapBeats)}${here}`, "auto")
    for (const deck of DECKS) if (deck !== d && pilots[deck].on) explainPilot(deck)
  }

  // How many rests of this record Auto may take at the current level.
  function autoSpots(d) {
    const deck = engine.decks[d]
    return suggestions(track(d)?.lyrics || [], deck.bpm, lengthMs(deck), level).filter(mark => mark.auto).length
  }

  // Why Auto will (or cannot) act on this record: said once when it is switched on
  // and on every load while on, so a silent Auto is never a mystery.
  function explainPilot(d) {
    const loaded = track(d), name = `Auto do deck ${d.toUpperCase()}`
    if (!loaded) return
    if (!loaded.lyrics?.length) return say(d, `${name}: faixa sem letra transcrita, nada para o Auto seguir`, "refused")
    const spots = autoSpots(d)
    const rest = beatsText(rules().minGapBeats), sense = `sensibilidade ${rules().label.toLowerCase()}`
    if (spots === 0) say(d, `${name}: nenhuma linha desta letra deixa ${rest} de respiro (${sense})`, "refused")
    else say(d, `${name}: ${spots} ${spots === 1 ? "respiro" : "respiros"} de ${rest} ou mais nesta faixa (${sense})`, "auto")
  }

  function togglePilot(d, button) {
    const pilot = pilots[d]
    pilot.on = !pilot.on
    button.setAttribute("aria-pressed", String(pilot.on))
    try {
      storage?.setItem(autoKey(d), pilot.on ? "on" : "off")
    } catch { /* storage full or refused: the choice still holds for this session */ }
    paintPilot(d)
    log(`copiloto ${pilot.on ? "ligado" : "desligado"} no deck ${d.toUpperCase()}`)
    if (pilot.on) explainPilot(d)
  }

  // The breather's classic, part of its choreography (Auto or not): echo on the voice of
  // the end. Once per load, on the deck on air, when the next boundary is a breather.
  function runFinale(d, pilot, deck, loaded, snap) {
    if (pilot.finale || !snap.breatherNext || snap.activeDeck !== d) return false
    const spot = finaleSpot({lines: loaded.lyrics, bpm: deck.bpm, positionMs: deck.positionMs(), durationMs: lengthMs(deck)})
    if (!spot) return false
    // Choreography, not one of Auto's three: marked as automatic, never billed. Marked
    // before the call, because the engine reports "armed" synchronously inside it.
    pilot.finaleArmed = true
    const result = engine.oneClickFx(d, "eco", {lyrics: [spot.line], gridPhaseMs: gridPhase(loaded)})
    // A refused finale stays available; Auto keeps its turn meanwhile.
    if (!result.ok) {
      pilot.finaleArmed = false
      return false
    }
    pilot.finale = true
    log(`respiro: eco na voz do fim · “${spot.line.label}”`)
    return true
  }

  function runPilots() {
    const snap = engine.snapshot()
    for (const d of DECKS) {
      const pilot = pilots[d], deck = engine.decks[d], loaded = track(d)
      // A new load — even of the same record — gives the song its budget back.
      if (pilot.load !== deck.loadToken) {
        Object.assign(pilot, {load: deck.loadToken, used: 0, lastIndex: -1, armed: null, spent: false, finale: false, finaleArmed: false})
        paintPilot(d)
        if (pilot.on) explainPilot(d)
      }
      if (!loaded?.lyrics?.length || !deck.audible() || Object.keys(live[d]).length) continue
      if (runFinale(d, pilot, deck, loaded, snap) || !pilot.on) continue
      const next = nextAutoSpot({lines: loaded.lyrics, bpm: deck.bpm, positionMs: deck.positionMs(), level,
        used: pilot.used, lastIndex: pilot.lastIndex, durationMs: lengthMs(deck)})
      if (!next) continue
      pilot.armed = next.kind
      pilot.lastIndex = next.index
      const result = engine.oneClickFx(d, next.kind, {lyrics: [next.line], gridPhaseMs: gridPhase(loaded)})
      const thrown = byId(`dj-throw-${d}-${next.kind}`)
      const name = thrown ? labelOf(thrown) : next.kind
      if (!result.ok) {
        pilot.armed = null
        say(d, `Auto pulou ${name} em “${next.line.label}”: ${refusal(d, next.kind, result.reason)}`, "refused")
        continue
      }
      say(d, `Auto armou ${name} · “${next.line.label}”`, "auto")
      paintPilot(d)
    }
  }

  // The block picker: hold a throw (or ArrowUp on it) to choose how many beats it lasts.
  // The recommended block is the one the engine would take for the spot it would pick now.
  const pickers = Object.fromEntries(DECKS.map(d => [d, {el: byId(`dj-blocks-${d}`), button: null, hold: null, held: false}]))

  function recommended(d, kind) {
    const deck = engine.decks[d], loaded = track(d)
    if (!(deck.bpm > 0)) return null
    const durationMs = lengthMs(deck)
    const spot = findSpot(kind, {positionMs: deck.positionMs(), bpm: deck.bpm, durationMs,
      gridPhaseMs: gridPhase(loaded), lyrics: loaded?.lyrics || []})
    return spot && sizeSpot(spot, {bpm: deck.bpm, durationMs}).recommendedBeats
  }

  function openPicker(d, button, focus = false) {
    const picker = pickers[d]
    if (!picker.el) return
    const best = recommended(d, button.dataset.throw)
    picker.button = button
    picker.el.dataset.kind = button.dataset.throw
    const title = picker.el.querySelector("[data-blocks-title]")
    if (title) title.textContent = button.textContent.trim()
    const cells = [...picker.el.querySelectorAll("[data-beats]")]
    for (const cell of cells) {
      const isBest = Number(cell.dataset.beats) === best
      cell.dataset.recommended = String(isBest)
      cell.setAttribute("aria-label", `${cell.dataset.beats} ${cell.dataset.beats === "1" ? "tempo" : "tempos"}${isBest ? ", sugerido" : ""}`)
    }
    picker.el.hidden = false
    button.setAttribute("aria-expanded", "true")
    if (focus) (cells.find(cell => cell.dataset.recommended === "true") || cells[0])?.focus?.()
  }

  function closePicker(d, refocus = false) {
    const picker = pickers[d]
    if (!picker.el || picker.el.hidden) return
    picker.el.hidden = true
    picker.held = false
    picker.button?.setAttribute("aria-expanded", "false")
    if (refocus) picker.button?.focus?.()
    picker.button = null
  }

  function pick(d, beats) {
    const button = pickers[d].button
    closePicker(d, true)
    if (button && FX_BLOCKS.includes(beats)) fire(d, button, beats)
  }

  for (const d of DECKS) {
    const picker = pickers[d]
    for (const button of byId(`dj-throws-${d}`)?.querySelectorAll("[data-throw]") || []) {
      const opts = {signal: aborts.signal}
      button.addEventListener("pointerdown", e => {
        // Only a press on a resting throw picks a block; armed or sounding, a press cancels.
        if (e.button !== 0 || button.dataset.state === "armed" || button.dataset.state === "on") return
        // Touch captures the pointer to the button; release it so lifting over a block picks that block.
        if (button.hasPointerCapture?.(e.pointerId)) button.releasePointerCapture(e.pointerId)
        picker.held = false
        timers.clearTimeout(picker.hold)
        picker.hold = timers.setTimeout(() => {
          picker.held = true
          openPicker(d, button)
        }, HOLD_MS)
      }, opts)
      for (const name of ["pointerup", "pointercancel", "pointerleave"]) {
        button.addEventListener(name, () => timers.clearTimeout(picker.hold), opts)
      }
      button.addEventListener("click", () => {
        // The click that ends a hold already opened the picker: it is not a tap.
        if (picker.held) {
          picker.held = false
          return
        }
        closePicker(d)
        fire(d, button)
      }, opts)
      button.addEventListener("keydown", e => {
        if (e.key !== "ArrowUp" || button.dataset.state === "armed" || button.dataset.state === "on") return
        e.preventDefault()
        openPicker(d, button, true)
      }, opts)
    }
    const cells = [...(picker.el?.querySelectorAll("[data-beats]") || [])]
    cells.forEach((cell, i) => {
      const beats = Number(cell.dataset.beats)
      // Lifting a held press over a block picks it; a click (or Enter) on an open picker does too.
      cell.addEventListener("pointerup", () => !picker.el.hidden && pick(d, beats), {signal: aborts.signal})
      cell.addEventListener("click", () => !picker.el.hidden && pick(d, beats), {signal: aborts.signal})
      cell.addEventListener("keydown", e => {
        const step = {ArrowLeft: -1, ArrowRight: 1}[e.key]
        if (step) {
          e.preventDefault()
          cells[(i + step + cells.length) % cells.length].focus?.()
        } else if (e.key === "Escape" || e.key === "ArrowDown") {
          e.preventDefault()
          closePicker(d, true)
        }
      }, {signal: aborts.signal})
    })
    // A press anywhere else closes an open picker without arming anything.
    doc.addEventListener?.("pointerdown", e => {
      if (!picker.el || picker.el.hidden) return
      if (picker.el.contains?.(e.target) || picker.button?.contains?.(e.target)) return
      closePicker(d)
    }, {signal: aborts.signal})
    picker.el?.addEventListener("focusout", e => {
      if (e.relatedTarget && !picker.el.contains?.(e.relatedTarget) && e.relatedTarget !== picker.button) closePicker(d)
    }, {signal: aborts.signal})
    byId(`dj-autolevel-${d}`)?.addEventListener("click", () => cycleLevel(d), {signal: aborts.signal})
    const autoButton = byId(`dj-copilot-${d}`)
    autoButton?.addEventListener("click", e => togglePilot(d, e.currentTarget), {signal: aborts.signal})
    let remembered = null
    try {
      remembered = storage?.getItem(autoKey(d))
    } catch { /* refused storage: start off */ }
    if (remembered === "on" && autoButton) {
      pilots[d].on = true
      autoButton.setAttribute("aria-pressed", "true")
      paintPilot(d)
    }
  }
  paintLevel()
  const pilotTimer = timers.setInterval(runPilots, COPILOT_MS)

  return {
    // Keyboard E / S / R: the deck on air (else the one playing); Shift sends it to the other deck.
    key(kind, other = false) {
      const onAir = engine.snapshot().activeDeck || DECKS.find(d => engine.decks[d].audible()) || "a"
      const d = other ? (onAir === "a" ? "b" : "a") : onAir
      const button = byId(`dj-throw-${d}-${kind}`)
      if (button) fire(d, button)
    },

    // The engine's "oneClickFx" report: armed, on or off, with the spot and its plan.
    event(report) {
      const {deck, kind, state, waitMs, durationMs, label} = report
      const button = byId(`dj-throw-${deck}-${kind}`)
      if (state === "off") delete live[deck][kind]
      // Where the record was when it armed: the wait bar measures from there.
      else live[deck][kind] = {...report, fromMs: state === "armed"
        ? report.startMs - (waitMs || 0) * (engine.decks[deck].playbackRate || 1)
        : live[deck][kind]?.fromMs}
      const pilot = pilots[deck]
      const auto = state !== "off" && (pilot.armed === kind || (kind === "eco" && pilot.finaleArmed))
      // The budget pays for what sounded: a throw cancelled while armed costs nothing.
      if (state === "on" && pilot.armed === kind && !pilot.spent) {
        pilot.used++
        pilot.spent = true
        paintPilot(deck)
        const {budget} = rules()
        if (pilot.used >= budget) say(deck, `Auto: ${budget} de ${budget} efeitos usados nesta faixa`, "auto")
      }
      if (state === "off" && pilot.armed === kind) Object.assign(pilot, {armed: null, spent: false})
      if (state === "off" && kind === "eco") pilot.finaleArmed = false
      if (!button) return
      // Restart the button's animations when a seek re-arms the same effect.
      button.dataset.state = "off"
      void button.offsetWidth
      button.style.setProperty("--throw-progress", "0")
      button.style.setProperty("--throw-ring", `${durationMs || 0}ms`)
      button.dataset.state = state
      button.dataset.origin = auto ? "auto" : "hand"
      button.setAttribute("aria-pressed", String(state !== "off"))
      if (state === "armed" && !auto) say(deck, `${labelOf(button)} armado${label ? ` · “${label}”` : " na batida"}`)
    },

    // The jog as the effect's clock: four marks charge up to the word, then the ring drains.
    paint(d, positionMs) {
      for (const fx of Object.values(live[d])) {
        if (fx.state !== "armed") continue
        const button = byId(`dj-throw-${d}-${fx.kind}`)
        const span = fx.startMs - fx.fromMs
        const progress = span > 0 ? Math.min(1, Math.max(0, (positionMs - fx.fromMs) / span)) : 1
        const value = String(Math.round(progress * 100) / 100)
        if (button && button.style.getPropertyValue?.("--throw-progress") !== value) button.style.setProperty("--throw-progress", value)
      }
      const parts = rings[d]
      if (!parts) return
      const reading = ringReading(Object.values(live[d]), positionMs)
      if (parts.ring.dataset.mode !== reading.mode) parts.ring.dataset.mode = reading.mode
      if (reading.mode === "count") {
        const charged = 5 - Math.max(1, reading.beatsLeft)
        for (const mark of parts.marks) {
          const on = String(Number(mark.dataset.mark) <= charged)
          if (mark.dataset.on !== on) mark.dataset.on = on
        }
      } else if (reading.mode === "tail") {
        parts.tail.style.strokeDashoffset = String(100 * (1 - reading.left))
      }
    },

    // What the deck's wave draws for the effects (entry: the wave's peaks, for the
    // "with the effect" trace). Marks are one array per track and tempo so a parked
    // wave keeps its drawing.
    wave(d, positionMs = null, entry = null) {
      const loaded = track(d), bpm = engine.decks[d].bpm, durationMs = lengthMs(engine.decks[d])
      if (marks[d]?.lyrics !== loaded?.lyrics || marks[d]?.bpm !== bpm || marks[d]?.durationMs !== durationMs ||
        marks[d]?.level !== level) {
        const list = loaded ? suggestions(loaded.lyrics, bpm, durationMs, level) : null
        // Auto's lamps light only while Auto is on; both arrays are built once per track and tempo.
        marks[d] = {lyrics: loaded?.lyrics, bpm, durationMs, level, list, plain: list?.map(mark => ({...mark, auto: false}))}
      }
      return {throwShapes: throwShapes(Object.values(live[d]), accents[d], positionMs, entry),
        suggestions: pilots[d].on ? marks[d].list : marks[d].plain}
    },

    destroy() {
      timers.clearInterval(pilotTimer)
      for (const picker of Object.values(pickers)) timers.clearTimeout(picker.hold)
      aborts.abort()
    },
  }
}
