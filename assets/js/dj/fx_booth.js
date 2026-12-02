// The booth side of the one-click effects: the FX row on each deck, the jog
// ring, what the wave draws, and the copilot (Auto). The engine owns timing
// and sound (one_click_fx.js); this module only asks it to arm, listens to
// what it reports, and paints from the same plan. Nothing here schedules audio.

import {AUTO_LEVELS, AUTO_LEVEL_ORDER, DEFAULT_AUTO_LEVEL, finaleSpot, ringReading, suggestions,
  throwShapes} from "./fx_visuals.js"
import {LAYER, NAMES, pautaItems, planRoteiro} from "./fx_roteiro.js"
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
  const pilots = Object.fromEntries(DECKS.map(d => [d, fresh({on: false})]))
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

  // A pilot per deck: the record's roteiro, what of it is done, what Auto has armed now.
  function fresh(extra = {}) {
    return {load: null, used: 0, plan: [], planKey: null, done: new Set(), skipped: new Set(), armed: new Set(), spent: new Set(),
      finale: false, finaleArmed: false, ...extra}
  }

  // The roteiro of the deck's record at the current level, rebuilt when any input changes.
  function roteiro(d) {
    const pilot = pilots[d], deck = engine.decks[d], loaded = track(d)
    const key = [deck.loadToken, level, deck.bpm, lengthMs(deck)].join("|")
    if (pilot.planKey !== key || pilot.planLyrics !== loaded?.lyrics) {
      pilot.plan = loaded ? planRoteiro({lines: loaded.lyrics || [], markers: loaded.markers || [], bpm: deck.bpm,
        durationMs: lengthMs(deck), level}) : []
      pilot.planKey = key
      pilot.planLyrics = loaded?.lyrics
    }
    return pilot.plan
  }
  const planned = d => roteiro(d).length

  // The FX bank label reads Auto's budget while it rides the song; the button's name says it too.
  function paintPilot(d) {
    const {on, used} = pilots[d]
    const label = byId(`dj-copilot-count-${d}`)
    if (label) {
      label.textContent = on ? `${used}/${planned(d)}` : "FX"
      label.dataset.on = String(on)
    }
    const button = byId(`dj-copilot-${d}`)
    button?.setAttribute("aria-label", `Copiloto de efeitos do deck ${d.toUpperCase()}${on ? `, ${used} de ${planned(d)} do roteiro` : ""}`)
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
    const plan = pilots[d].on && track(d) ? roteiro(d) : null
    const here = plan ? ` · roteiro desta faixa: ${plan.length ? describe(plan) : "vazio"}` : ""
    say(d, `Sensibilidade do Auto: ${label} · até ${budget} por faixa, respiro de ${beatsText(minGapBeats)}${here}`, "auto")
    for (const deck of DECKS) if (deck !== d && pilots[deck].on) explainPilot(deck)
  }

  // "3 na voz e 2 na banda": the roteiro's size, as the feed says it.
  function describe(plan) {
    const voz = plan.filter(m => m.layer === "voz").length, banda = plan.length - voz
    return [voz && `${voz} na voz`, banda && `${banda} na banda`].filter(Boolean).join(" e ")
  }

  // Why Auto will (or cannot) act on this record: said once when it is switched on
  // and on every load while on, so a silent Auto is never a mystery.
  function explainPilot(d) {
    const loaded = track(d), name = `Auto do deck ${d.toUpperCase()}`
    if (!loaded) return
    const plan = roteiro(d), sense = `sensibilidade ${rules().label.toLowerCase()}`
    if (plan.length === 0) {
      const why = loaded.lyrics?.length ? `nenhuma linha desta letra deixa ${beatsText(rules().minGapBeats)} de respiro`
        : "faixa sem letra transcrita nem seções marcadas"
      return say(d, `${name}: ${why} (${sense})`, "refused")
    }
    say(d, `${name}: roteiro com ${describe(plan)} (${sense})`, "auto")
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

  // When a planned move should be armed, from where the needle is (beats ahead):
  // a throw 2-8 beats before its word, a climb as its block starts, the radio at its start.
  function armWindow(move, beat) {
    if (move.kind === "subida") return {from: move.fromMs - 4 * beat, to: move.fromMs - beat}
    if (move.kind === "radio") return {from: move.fromMs - 2 * beat, to: move.landMs - 5 * beat}
    return {from: move.fromMs - 8 * beat, to: move.fromMs - 2 * beat}
  }

  const busy = (d, layer) => Object.keys(live[d]).some(kind => LAYER[kind] === layer)

  function runPilots() {
    const snap = engine.snapshot()
    for (const d of DECKS) {
      const pilot = pilots[d], deck = engine.decks[d], loaded = track(d)
      // A new load — even of the same record — gives the song its roteiro back.
      if (pilot.load !== deck.loadToken) {
        Object.assign(pilot, fresh({on: pilot.on, load: deck.loadToken}))
        paintPilot(d)
        if (pilot.on) explainPilot(d)
      }
      if (!loaded || !deck.audible()) continue
      if (!busy(d, "voz") && !busy(d, "banda") && runFinale(d, pilot, deck, loaded, snap)) continue
      if (!pilot.on) continue
      const beat = 60_000 / deck.bpm, at = deck.positionMs()
      for (const move of roteiro(d)) {
        if (pilot.done.has(move.id) || pilot.skipped.has(move.id)) continue
        const window = armWindow(move, beat)
        if (at > window.to) {
          pilot.done.add(move.id) // the needle passed it (a seek, a late load): not this time
          continue
        }
        if (at < window.from) break // the roteiro is in order: nothing later is due either
        const layered = rules().layered
        if (busy(d, move.layer) || (!layered && Object.keys(live[d]).length)) continue
        pilot.done.add(move.id)
        arm(d, pilot, move, loaded)
      }
    }
  }

  function arm(d, pilot, move, loaded) {
    const lyrics = move.layer === "voz" ? [move.line] : loaded.lyrics || []
    pilot.armed.add(move.kind)
    const result = engine.oneClickFx(d, move.kind, {lyrics, gridPhaseMs: gridPhase(loaded)})
    const where = move.label ? ` · “${move.label}”` : move.kind === "subida" ? " · até a virada" : ""
    if (!result.ok) {
      pilot.armed.delete(move.kind)
      say(d, `Auto pulou ${NAMES[move.kind]}${where}: ${refusal(d, move.kind, result.reason)}`, "refused")
      return
    }
    say(d, `Auto armou ${NAMES[move.kind]}${where}`, "auto")
    paintPilot(d)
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
      const auto = state !== "off" && (pilot.armed.has(kind) || (kind === "eco" && pilot.finaleArmed))
      // The budget pays for what sounded: a throw cancelled while armed costs nothing.
      if (state === "on" && pilot.armed.has(kind) && !pilot.spent.has(kind)) {
        pilot.used++
        pilot.spent.add(kind)
        paintPilot(deck)
        const total = planned(deck)
        if (pilot.used >= total) say(deck, `Auto: roteiro completo nesta faixa (${total} de ${total})`, "auto")
      }
      if (state === "off" && pilot.armed.has(kind)) {
        pilot.armed.delete(kind)
        pilot.spent.delete(kind)
      }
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
      // With Auto on, the roteiro ahead of the needle: each move named where it lands.
      const pilot = pilots[d]
      const plan = pilot.on && loaded ? roteiro(d).map(move => ({kind: move.kind, layer: move.layer, name: NAMES[move.kind],
        fromMs: move.fromMs, landMs: move.landMs, lit: pilot.done.has(move.id) && pilot.armed.has(move.kind) ||
          Boolean(live[d][move.kind] && Math.abs(live[d][move.kind].startMs - move.fromMs) < 1_000)})) : []
      return {throwShapes: throwShapes(Object.values(live[d]), accents[d], positionMs, entry),
        suggestions: pilot.on ? marks[d].list : marks[d].plain, roteiro: plan}
    },

    // The pauta under the deck's pads: the roteiro around the needle, plus a hand's throws.
    pauta(d, positionMs) {
      const pilot = pilots[d], deck = engine.decks[d]
      return {...pautaItems({plan: pilot.on && track(d) ? roteiro(d) : [], done: pilot.done, skipped: pilot.skipped,
        live: live[d], positionMs, bpm: deck.bpm}), on: pilot.on}
    },

    // The DJ takes a move out of the roteiro (or puts it back) before Auto reaches it.
    skip(d, id) {
      const pilot = pilots[d], move = roteiro(d).find(m => m.id === id)
      if (!move || pilot.done.has(id)) return false
      const out = !pilot.skipped.delete(id)
      if (out) pilot.skipped.add(id)
      say(d, `${NAMES[move.kind]}${move.label ? ` em “${move.label}”` : ""} ${out ? "saiu do roteiro" : "voltou ao roteiro"}`, "auto")
      return true
    },

    destroy() {
      timers.clearInterval(pilotTimer)
      for (const picker of Object.values(pickers)) timers.clearTimeout(picker.hold)
      aborts.abort()
    },
  }
}
