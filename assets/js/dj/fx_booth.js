// The booth side of the one-click effects: the FX row on each deck, the jog
// ring, what the wave draws, and the copilot (Auto). The engine owns timing
// and sound (one_click_fx.js); this module only asks it to arm, listens to
// what it reports, and paints from the same plan. Nothing here schedules audio.

import {AUTO_LEVELS, audibleStart, finaleSpot, located, ringReading, suggestions, throwArmWindow, throwShapes} from "./fx_visuals.js"
import {FX_CAPS, profileId, readFxSettings, setOn, setProfile, trackCaps, tunedRules, tuningCount, tuningKey, saveFxSettings} from "./fx_settings.js"
import {findProfile} from "./fx_profiles.js"
import {beatGrid} from "./beat_grid.js"
import {nextProfileBoundary} from "./fx_profile_switch.js"
import {scoreMeasurements, scoreSummary} from "./fx_score.js"
import {mountFxSheet} from "./fx_sheet.js"
import {displayedMoves, heardMove, moveStart, pautaItems, planRoteiro, repeatLength} from "./fx_roteiro.js"
import {lineSpans} from "./lyrics_lane.js"
import {getDeckAudio} from "./waveform.js"
import {FIT_WINDOW_BEATS, FX_BLOCKS, accentsIn, balancedRepeat, canAnswer, calorProfile, clock, findSpot, horizonGain, minGapMs, sizeSpot} from "./one_click_fx.js"

const DECKS = ["a", "b"]
import {harmonicRevision, harmonicRateSafe, preparedHarmonic, prepareHarmonic} from "./fx_harmonic.js"
import {bandPhrase} from "./fx_band.js"
import {suspensionProfile} from "./fx_tonal.js"
import {BEDS, FX_GROUP, FX_NAMES as NAMES, LAYER, SOLO_FX, isSupportFx} from "./fx_traits.js"

const REFUSED_MS = 600
const COPILOT_MS = 400 // a timer, not rAF: Auto keeps its rules with the tab in the background
const MEASURE_MS = 6 // the signal measuring a plan may do in one go on the page's thread
const HOLD_MS = 280 // a press this long opens the block picker instead of arming

const FEED_MS = 6_000 // the feed by the pads leaves after this
const FEED_LONG_MS = 9_000 // two lines of it stay longer
const NOTHING = Object.freeze([]) // no roteiro: Auto off, or no record
const NAME_LIST = new Intl.ListFormat("pt-BR", {type: "conjunction"}) // "Queda do grave, Jato e Phaser"

// The record is still being decoded: a wait, not a refusal.
const WAITING = "aguardando o áudio para avaliar a banda"
const REASONS = {
  parado: "toque o deck para armar",
  "sem-bpm": "faixa sem BPM — marque o BPM na página da faixa",
  "sem-ponto": "não cabe uma frase inteira até o fim da faixa",
  "sem-linha": "nenhuma linha cantada nos próximos 16 tempos",
  transicao: "a transição está com o filtro deste deck",
  ocupado: "este trecho já está com outro efeito ou com o loop",
  "sem-textura": "camada tonal indisponível para este trecho ou tempo",
  "sem-harmonia": "não há harmonia estável em um trecho sem voz",
  "sem-margem": "a faixa não tem margem segura para acrescentar harmônicos",
  "sem-ataque": "sem ataque instrumental medido ou margem de pico",
  "sem-estereo": "sem estéreo útil ou margem de pico para abrir o som",
  "sem-audio": "o áudio da faixa ainda não foi decodificado, ou não há voz no começo da linha",
}

function safeStorage() {
  try {
    return globalThis.localStorage ?? null
  } catch {
    return null // a private window may refuse storage: Auto then starts off every time
  }
}


// "2 tempos", "1,5 tempo": the rest a level asks for, as the DJ reads it.
function beatsText(beats) {
  return `${String(beats).replace(".", ",")} ${beats >= 2 ? "tempos" : "tempo"}`
}

// Where the effects' grid starts: the intro marker, else the first non-outro mark, moved onto
// the beat the analyzer tracked nearest it when the record has its beats (a section marker is
// where a part starts, not where the band strikes).
// The beats the analyzer tracked on the record, for the engine and the roteiro: only when it has them.
export const tracked = track => track?.beats?.length >= 2 ? {beatTimes: track.beats} : {}

export function gridPhase(track) {
  const intro = track?.markers?.find(m => m.type === "intro") ||
    track?.markers?.find(m => m.type !== "outro" && m.type !== "vocal")
  const markMs = intro ? intro.ms : 0
  const beats = track?.beats
  if (!beats?.length) return markMs
  return beats.reduce((best, beat) => Math.abs(beat - markMs) < Math.abs(best - markMs) ? beat : best)
}

// A deck's length is null until decode when the track has no stored duration; a
// default parameter only covers undefined, so say "unknown" explicitly.
const lengthMs = deck => deck.durationMs ?? Infinity

// track(d) returns the deck's loaded track payload; accents maps deck → colour.
// storage remembers Auto's settings between sessions, one for both decks (localStorage in the booth).
// seeds(trackId) gives each load its own remix (the roteiro's seed); a test passes a fixed one.
export function mountFxBooth({engine, doc, track, accents, log, timers = globalThis, storage = safeStorage(),
  seeds = () => Math.floor(Math.random() * 2 ** 32), compose = planRoteiro, profileSet = null, onProfileChange = () => {}}) {
  const byId = id => doc.getElementById(id)
  const live = {a: {}, b: {}} // deck → kind → the engine's last event (with its plan)
  const pilots = Object.fromEntries(DECKS.map(d => [d, fresh()]))
  const marks = {a: null, b: null} // cached suggestion marks per deck
  const rings = Object.fromEntries(DECKS.map(d => {
    const ring = byId(`dj-fxring-${d}`)
    return [d, ring && {ring, marks: [...ring.querySelectorAll("[data-mark]")], tail: ring.querySelector("[data-tail]")}]
  }))
  // The legenda no jog: one plate per layer, named while an effect of that layer sounds.
  const sources = Object.fromEntries(DECKS.map(d => [d, [
    byId(`dj-now-auto-${d}`), byId(`dj-now-hand-${d}`)
  ]]))
  const captions = Object.fromEntries(DECKS.map(d => {
    const el = byId(`dj-fxcaption-${d}`)
    return [d, el && {el, voz: el.querySelector("[data-caption-voz]"), banda: el.querySelector("[data-caption-banda]")}]
  }))
  const aborts = new AbortController()
  const fading = new Set() // elements with a pending feed or refusal timer, cleared on destroy
  let releasing = false // Auto is taking its own armed moves back: not the DJ's hand
  // Auto for the night, both decks: on/off, the starting level and the DJ's tuning (fx_settings.js).
  let settings = readFxSettings(storage), request = null
  // Live edits belong to the engine. Selecting a profile or switching Auto
  // remembers only those choices, never an unconfirmed edit parked in the bank.
  let saved = settings, saveState = "clean"
  const dirty = () => JSON.stringify(settings) !== JSON.stringify(saved)
  function remember(snapshot, explicit) {
    if (!saveFxSettings(storage, snapshot)) {
      saveState = "error"
      return
    }
    saved = snapshot
    saveState = dirty() ? "dirty" : explicit ? "saved" : "clean"
  }
  const pending = () => request?.settings ?? null
  // With no safe phrase left on the record on air, the change of record is the boundary.
  const pendingOnLoad = () => !!request?.air && !Number.isFinite(request.at)
  // The wave reads both every frame. Settings are immutable between writes.
  let rules = tunedRules(settings), settingsKey = tuningKey(settings)

  // The feed under the deck's pads: what an effect did, or why it did not, on two lines
  // at most (the whole text is its title). It leaves on its own; the booth's event log
  // keeps the history. What Auto says twice in one pass (armed the voice and the band,
  // armed one and skipped another) stacks, one line each, instead of the last erasing the first.
  const feeds = {a: {pass: null, text: ""}, b: {pass: null, text: ""}}
  let pass = 0, inPass = false
  function say(d, text, tone = "info", loadNotice = false) {
    log(`deck ${d.toUpperCase()} · ${text}`)
    const el = byId(`dj-fxfeed-${d}`)
    if (!el) return
    const load = engine.decks[d].loadToken, previous = feeds[d]
    // A delayed load notice belongs in the log, but a newer confirmation owns the visible feed.
    if (loadNotice && previous.load === load && el.dataset.show === "true" && previous.text !== text) return
    const stacked = inPass && previous.pass === pass
    const shown = stacked ? `${previous.text}\n${text}` : text
    feeds[d] = {pass: inPass ? pass : null, text, load}
    el.textContent = shown
    el.setAttribute("title", shown.replace("\n", " · "))
    el.dataset.tone = tone
    el.dataset.stack = String(stacked)
    el.dataset.show = "true"
    after(el, stacked || shown.length > 70 ? FEED_LONG_MS : FEED_MS, () => {
      el.dataset.show = "false"
    })
  }

  // One pending timer per element (a newer one replaces it); none outlives destroy().
  function after(el, ms, done) {
    timers.clearTimeout(el._timer)
    fading.add(el)
    el._timer = timers.setTimeout(() => {
      fading.delete(el)
      done()
    }, ms)
  }

  // Why a throw found no spot, in the DJ's terms, and where the next usable rest is.
  function refusal(d, kind, reason) {
    if (reason !== "sem-vao") return REASONS[reason] || reason
    const deck = engine.decks[d], loaded = track(d)
    const next = findSpot(kind, {positionMs: deck.positionMs(), bpm: deck.bpm, durationMs: lengthMs(deck),
      lyrics: loaded?.lyrics || [], nextMeasuredRest: true})
    const beat = 60_000 / deck.bpm, minimum = minGapMs(kind, beat)
    const need = minimum === beat ? "1 tempo" : `${(minimum / 1000).toLocaleString("pt-BR")} s`
    const why = `nenhuma linha deixa ${need} de pausa nos próximos ${FIT_WINDOW_BEATS} tempos`
    return next ? `${why} · a próxima pausa que serve é em ${clock(next.endMs)}` : `${why} · nenhuma até o fim da faixa`
  }

  const labelOf = button => button.dataset.name || button.getAttribute("aria-label")

  // beats: the block the DJ picked; without it the engine takes the recommended one.
  function fire(d, button, beats = null) {
    const loaded = track(d)
    const context = {lyrics: loaded?.lyrics || [], gridPhaseMs: gridPhase(loaded), ...tracked(loaded)}
    if (beats) context.beats = beats
    const result = engine.oneClickFx(d, button.dataset.throw, context)
    if (result.ok) {
      if (result.state === "off") say(d, `${labelOf(button)} cancelado`)
      return
    }
    say(d, `${labelOf(button)}: ${refusal(d, button.dataset.throw, result.reason)}`, "refused")
    button.dataset.state = "refused"
    after(button, REFUSED_MS, () => {
      if (button.dataset.state === "refused") button.dataset.state = "off"
    })
  }

  // A pilot per deck: the record's roteiro and what became of each move, by id.
  //   fired    move ID → effect the engine has sounding or heard on this load (null for the breather's separate finale)
  //   heard    ids whose sound reached the room: "on" precedes it by the landing lead and a silent capture
  //   lost     armed, then taken back by the engine before sounding; said in the feed if its window passes
  //   skipped  the DJ took it out (the pauta chip, or a press on the armed button)
  //   dropped  Auto let it go on this pass (said in the feed); a rewind gives it back
  //   blocked  due now but its layer is taken, by which effect: dropped if the window closes
  //   finale   the breather's echo on the voice of the end, when it applies now
  // Whether a move is still ahead is read from the needle on every tick, never stored:
  // a pre-listen or a seek spends nothing.
  //   seed     this load's remix: the same roteiro all through the load, another on the next
  function fresh(extra = {}, trackId) {
    return {load: null, announceLoad: true, plan: [], planKey: null, versePlayed: false, fired: new Map(), heard: new Set(), lost: new Set(), skipped: new Set(), dropped: new Map(), decisions: [], protectedWindows: [], playedDecision: new Map(),
      blocked: new Map(), comparison: null, finale: null, work: null, whenPlanned: null, seed: seeds(trackId), ...extra}
  }

  // A DJ can read the pauta or skip a move between the load and Auto's next timer tick.
  function currentPilot(d) {
    const pilot = pilots[d], load = engine.decks[d].loadToken
    if (pilot.load !== load) Object.assign(pilot, fresh({load}, engine.decks[d].trackId))
    return pilot
  }

  // Adjustments can move an effect to another anchor. Spend only the slots still left
  // on this load, giving upcoming moves the first choice and leaving any spare for a rewind.
  function remainingPlan(plan, fired, d) {
    if (!fired.size) return plan
    let slots = rules.trackLimit
    const perKind = new Map(Object.entries(trackCaps(rules)))
    for (const move of fired.values()) {
      if (move === null) continue
      const {kind} = move
      if (!isSupportFx(kind)) slots--
      if (perKind.has(kind)) perKind.set(kind, perKind.get(kind) - 1)
    }
    const keep = new Set(fired.keys())
    const deck = engine.decks[d], at = deck.positionMs(), beat = 60_000 / deck.bpm
    const upcoming = [], rewind = []
    for (const move of plan) {
      // Blocks can land after the needle but already be too late to arm.
      const fx = live[d][move.kind]
      if (at <= armWindow(move, beat).to || (fx && fx.moveId === move.id && sameSpot(fx, move))) upcoming.push(move)
      else rewind.push(move)
    }
    for (const move of [...upcoming, ...rewind]) {
      if ((!isSupportFx(move.kind) && slots <= 0) || keep.has(move.id) || perKind.get(move.kind) <= 0) continue
      keep.add(move.id)
      if (!isSupportFx(move.kind)) slots--
      if (perKind.has(move.kind)) perKind.set(move.kind, perKind.get(move.kind) - 1)
    }
    return plan.filter(move => keep.has(move.id))
  }

  function composeRecord(loaded, deck, settings, seed, audio, rateSafe, harmonic, options, probe = (_, fn) => fn) {
    return compose({...options, transcribed: loaded.transcribed,
      answerEligible: audio ? probe("answer", (from, to) => canAnswer(audio, from, to)) : null,
      repeatEligible: audio ? probe("repete", (from, to) => balancedRepeat(audio, from, to)) : null,
      bandPhrase: audio && loaded.transcribed ? (from, to) => bandPhrase(audio, from, to) : null,
      lines: loaded.lyrics || [], markers: loaded.markers || [], bpm: deck.bpm,
      durationMs: lengthMs(deck), level: settings.level, settings, seed, gridPhaseMs: gridPhase(loaded),
      beats: tracked(loaded).beatTimes ?? null, horizonEligible: audio ? probe("horizon", (from, to) => horizonGain(audio, from, to) != null) : null,
      accentEligible: audio ? probe("accent", (from, to) => accentsIn(audio, from, to).length > 0) : null,
      calorEligible: audio ? probe("calor", (from, to) => calorProfile(audio, from, to) != null) : null,
      suspensionEligible: audio ? probe("suspension", (from, to) => suspensionProfile(audio, from, to) != null) : null,
      focoEligible: audio && rateSafe ? (from, to) => harmonic(audio, from, to)?.status === "ready" : null,
      octaveEligible: audio && rateSafe ? (from, to) => harmonic(audio, from, to, "oitava")?.status === "ready" : null})
  }

  const checksBand = r => (r.psyRemix && r.repeteMax) || r.fillMax && (r.beds.some(k => k === "phaser" || k === "jato") ||
    (r.psychedelicHigh && (r.reversoMax || r.horizonteMax)))
  const needsAudio = (r, loaded) => (loaded?.transcribed && tracked(loaded).beatTimes && checksBand(r)) ||
    ["acento", ...SOLO_FX].some(kind => r[FX_CAPS[kind].rule])

  // Compare whole arrangements, including the opening on a record already
  // playing. Never ask currentPilot to adopt a load, nor spend/undo a live slot.
  function compare(preferred, other, advance = false) {
    const available = DECKS.filter(d => track(d))
    const d = [preferred, engine.programDeck(), ...available].find(id => available.includes(id))
    if (!d) return null
    const loaded = track(d), deck = engine.decks[d], pilot = pilots[d], durationMs = lengthMs(deck)
    const view = {d, available, load: deck.loadToken, title: loaded.title, durationMs, at: deck.positionMs(), scores: null}
    if (pilot.load !== deck.loadToken || !Number.isFinite(durationMs) || durationMs <= 0) return view
    if (!(deck.bpm > 0)) return {...view, missingTempo: true}
    const audio = getDeckAudio(deck.trackId), safe = harmonicRateSafe(deck)
    const inputs = [loaded.transcribed, loaded.lyrics, loaded.markers, loaded.beats, deck.bpm, durationMs, audio, harmonicRevision(audio),
      safe, settingsKey, tuningKey(other)]
    if (!pilot.comparison || inputs.some((value, i) => value !== pilot.comparison.inputs[i])) {
      pilot.comparison = {inputs, work: scoreMeasurements()}
    }
    const preview = pilot.comparison
    if (advance) preview.work?.advance()
    if (preview.work && !preview.work.pending()) {
      const scores = [settings, other].map(choice => {
        const pcm = needsAudio(tunedRules(choice), loaded)
        let partial = !!pcm && !audio
        const read = (...args) => {
          const entry = preparedHarmonic(...args)
          if (!entry || entry.status === "pending") partial = true
          return entry
        }
        const plan = composeRecord(loaded, deck, choice, pilot.seed, pcm ? audio : null, safe, read, {}, preview.work.probe)
        return scoreSummary(plan, durationMs, partial)
      })
      if (!preview.work.pending()) {
        preview.scores = scores
        preview.work = null
      }
    }
    return {...view, scores: preview.scores ?? null, measuring: !!preview.work}
  }

  // What a record's signal answered once stays answered: a tuned slider asks the same windows.
  const answers = new WeakMap()
  function remembered(work, audio) {
    if (!answers.has(audio)) answers.set(audio, new Map())
    const known = answers.get(audio)
    return (kind, measure) => {
      const pending = work.probe(kind, (from, to) => {
        const value = measure(from, to)
        known.set(kind + ":" + from + ":" + to, value)
        return value
      })
      return (from, to) => {
        const key = kind + ":" + from + ":" + to
        return known.has(key) ? known.get(key) : pending(from, to)
      }
    }
  }

  // A plan still being measured is announced when it lands, not as the one it replaces.
  function whenPlanned(d, tell) {
    if (settings.on && track(d)) roteiro(d)
    if (pilots[d].work) pilots[d].whenPlanned = tell
    else tell()
  }

  // The roteiro of the deck's record at the current level, rebuilt when any input changes
  // (a marker added mid-song is a new array, like a new transcription).
  function roteiro(d) {
    const pilot = currentPilot(d), deck = engine.decks[d], loaded = track(d)
    const audio = needsAudio(rules, loaded)
      ? getDeckAudio(deck.trackId) : null
    const revision = harmonicRevision(audio), rateSafe = harmonicRateSafe(deck)
    const key = [deck.loadToken, settingsKey, deck.bpm, lengthMs(deck), revision, rateSafe, loaded?.transcribed].join("|")
    if (pilot.planKey !== key || pilot.planLyrics !== loaded?.lyrics || pilot.planMarkers !== loaded?.markers || pilot.planBeats !== loaded?.beats || pilot.planAudio !== audio) {
      const replan = pilot.planKey != null
      const timing = replan && (pilot.planLyrics !== loaded?.lyrics || pilot.planMarkers !== loaded?.markers || pilot.planBeats !== loaded?.beats)
      const heard = replan && (pilot.planAudio !== audio || pilot.planRevision !== revision || pilot.planRateSafe !== rateSafe)
      // A newer change can replace a measuring one before it lands: what is owed adds up.
      pilot.timingDue ||= timing
      pilot.audioDue ||= heard
      pilot.retuning ||= replan && pilot.planTuned !== settingsKey
      timers.clearTimeout(pilot.measuring)
      const work = pilot.work = loaded && audio ? scoreMeasurements() : null
      const tuned = settingsKey
      const draft = () => {
        const options = {decisions: [], protectedWindows: [], versePlayed: pilot.versePlayed}
        return {options, plan: loaded ? composeRecord(loaded, deck, settings, pilot.seed, audio, rateSafe, prepareHarmonic, options,
          work ? remembered(work, audio) : undefined) : []}
      }
      // late: the plan lands between two pilot passes, which then let go of what it dropped.
      const adopt = ({plan, options}, late) => {
        pilot.plan = remainingPlan(plan, pilot.fired, d)
        pilot.decisions = options.decisions
        pilot.protectedWindows = options.protectedWindows
        pilot.work = null
        if (pilot.timingDue) pilot.newTiming = true
        if (pilot.audioDue || (late && replan)) pilot.newAudioPlan = true
        pilot.timingDue = pilot.audioDue = pilot.retuning = false
        const tell = pilot.whenPlanned
        pilot.whenPlanned = null
        if (settings.on) tell?.()
      }
      // Cold signal measurements can take a second on a long record. They never run on a
      // pilot tick or a frame: a little now, the rest in slices between tasks. Until the
      // measured plan lands Auto keeps the one it had, and nothing is said or let go.
      let next = draft()
      if (work?.pending()) {
        work.advance(MEASURE_MS)
        if (!work.pending()) next = draft()
      }
      if (!work?.pending()) adopt(next, false)
      else {
        const measure = () => {
          if (pilot.work !== work || tuned !== settingsKey || deck.loadToken !== pilot.load) return
          try {
            work.advance(MEASURE_MS)
            const ready = work.pending() ? null : draft()
            if (!ready || work.pending()) return void (pilot.measuring = timers.setTimeout(measure, 0))
            adopt(ready, true)
          } catch (error) {
            // A measurement that fails must not leave the record without a roteiro for good.
            pilot.work = null
            pilot.planKey = null
            throw error
          }
        }
        pilot.measuring = timers.setTimeout(measure, 0)
      }
      pilot.planKey = key
      pilot.planTuned = settingsKey
      pilot.planLyrics = loaded?.lyrics
      pilot.planMarkers = loaded?.markers
      pilot.planBeats = loaded?.beats
      pilot.planAudio = audio
      pilot.planRevision = revision
      pilot.planRateSafe = rateSafe
    }
    return pilot.plan
  }

  // What plays by itself on this deck: Auto's roteiro while it is on, and the breather's finale.
  // The same array until the plan or the finale changes: the wave and the pauta ask every frame.
  function script(d) {
    if (!settings.on) return NOTHING
    const pilot = currentPilot(d), {finale} = pilot
    const plan = track(d) ? roteiro(d) : NOTHING
    if (!finale) return plan
    if (pilot.both?.plan !== plan || pilot.both.finale !== finale) pilot.both = {plan, finale, list: [...plan, finale]}
    return pilot.both.list
  }

  const armedMove = (d, id) => Object.values(live[d]).some(fx => fx.moveId === id)
  // A queued profile lands on a quiet booth. A move that would ring across its boundary,
  // and whose arm window closes before it, is armed from neither roteiro.
  const HANDOVER = "a troca de perfil entra nesta frase"
  const handedOver = (d, move, beat) => request?.air === d && !move.finale && move.tailMs >= request.at &&
    armWindow(move, beat).to < request.at
  // Whether Auto can still play a move from where the needle is: the count, the pauta
  // and "Próximo" must promise the same moves the pilot will arm.
  const playable = (d, pilot, move, at, beat) => !pilot.fired.has(move.id) && !pilot.skipped.has(move.id) &&
    !pilot.dropped.has(move.id) && (armedMove(d, move.id) || (at <= armWindow(move, beat).to && !handedOver(d, move, beat)))

  // Auto's count, read fresh: what sounded, over that plus what can still sound from here
  // (ahead of the needle, not taken out, not let go). It can always reach "n de n".
  function count(d, support = false) {
    const pilot = pilots[d], deck = engine.decks[d], beat = 60_000 / deck.bpm, at = deck.positionMs()
    const plan = roteiro(d)
    let used = 0, left = 0
    // A new arrangement can remove a spent anchor. Only a new load resets it.
    for (const move of pilot.fired.values()) {
      if (move !== null && isSupportFx(move.kind) === support) used++
    }
    for (const move of plan) {
      if (isSupportFx(move.kind) === support && playable(d, pilot, move, at, beat)) left++
    }
    return {used, total: used + left}
  }

  // Auto's Repete catches a bar without engaging the transport loop.
  // Name the slice and the total plays separately from the manual controls.
  function repeatPreview(d) {
    if (!track(d)) return ""
    if (!settings.on) return "FX Auto desligado"
    const deck = engine.decks[d], pilot = pilots[d], at = deck.positionMs()
    const repeat = script(d).find(move => move.kind === "repete" && playable(d, pilot, move, at, 60_000 / deck.bpm))
    if (!repeat) return "FX Auto · Sem Repete previsto"
    const when = deck.loop?.on && repeat.fromMs >= deck.loop.endMs ? "após o loop" : `em ${clock(moveStart(repeat))}`
    if (repeat.answer) return `FX Auto · Repete em camada ${when}`
    return `FX Auto · Repete ${repeatLength(repeat.sliceBeats)} ${when}`
  }

  // "FX Auto tocou 1 de 4" over the pauta, at every width.
  function paintPilot(d) {
    const preview = byId(`dj-repeat-preview-${d}`)
    if (preview) {
      const text = repeatPreview(d)
      if (preview.textContent !== text) {
        preview.textContent = text
        preview.title = text
      }
    }
    const {on} = settings, {used, total} = on ? count(d) : {}
    const text = on ? `${used} de ${total}` : ""
    const label = byId(`dj-copilot-count-${d}`)
    if (label) {
      if (label.textContent !== text) label.textContent = text
      if (label.dataset.on !== String(on)) label.dataset.on = String(on)
      const touches = on && count(d, true)
      const title = touches?.total ? `${used} de ${total} lances principais · ${touches.used} de ${touches.total} toques de apoio` : ""
      if (label.getAttribute("title") !== title) label.setAttribute("title", title)
    }
  }

  function profileLabel() {
    const id = profileId(settings)
    return id === "classic" ? `Sensibilidade ${AUTO_LEVELS[settings.level].label}` : `Perfil ${findProfile(id).label}`
  }

  // Follow the needle to the next candidate, never a wall-clock countdown.
  // A seek or a change of deck invalidates the old progress immediately.
  function paintPhrase(air) {
    const opener = byId("dj-fxsheet-toggle")
    if (!opener) return
    const {style} = opener
    const deck = request && engine.decks[air]
    const timed = deck && air === request.air && deck.loadToken === request.load &&
      deck.seekVersion === request.seek && Number.isFinite(request.at) && request.at > request.from
    const ratio = timed ? (deck.positionMs() - request.from) / (request.at - request.from) : null
    const value = ratio == null ? "" : Math.min(1, Math.max(0, ratio)).toFixed(3)
    const description = timed ? `Próxima verificação no deck ${air.toUpperCase()} em ${clock(request.at)} da faixa.` : null
    if (opener.ariaDescription !== description) opener.ariaDescription = description
    const last = style.getPropertyValue("--fx-phrase-progress")
    if (last === value) return
    if (Number(value) > Number(last)) {
      if (!opener.dataset.advancing) opener.dataset.advancing = "true"
    } else delete opener.dataset.advancing
    style.setProperty("--fx-phrase-progress", value)
  }

  function paintTheme(on) {
    paintPhrase(request?.air)
    const theme = doc.documentElement?.dataset
    if (!theme) return
    if (on) theme.fxProfile = profileId(settings)
    else delete theme.fxProfile
    if (on && request) theme.fxPending = profileId(pending())
    else delete theme.fxPending
  }

  function profileDescription() {
    const id = profileId(settings)
    if (id !== "classic") return findProfile(id).description
    if (settings.mix?.budget == null) return AUTO_LEVELS[settings.level].description
    const support = rules.acentoMax ? ` e até ${rules.acentoMax} de apoio` : ""
    return `Até ${rules.trackLimit} efeitos principais${support} por faixa.`
  }

  function paintAuto() {
    paintTheme(settings.on)
    const tuned = tuningCount(settings)
    const toggle = byId("dj-fxauto")
    if (toggle) {
      const waiting = request ? ` Aguardando ${pendingOnLoad() ? "a próxima faixa" : "uma frase segura"} para ${findProfile(profileId(pending())).label}.` : ""
      toggle.setAttribute("aria-pressed", String(settings.on))
      toggle.setAttribute("title", `FX Auto ${settings.on ? "ligado" : "desligado"} nos dois decks. ${profileLabel()}${
        tuned ? ` com ${tuned === 1 ? "1 ajuste seu" : `${tuned} ajustes seus`}` : ""}: ${profileDescription()}${waiting} Toque num efeito da pauta para ver a decisão. A tecla N retira ou devolve o próximo efeito.`)
    }
    sheet?.paint()
  }

  function cancelPending() {
    request = null
    paintAuto()
  }

  // One pending choice per booth. Read both decks' actual reports, including
  // the DJ's armed pads and the full decay, not just the old roteiro's end.
  // A move of Auto's waiting past a loop is not one of them: it cannot sound while the loop
  // holds, and the switch takes it back if the new roteiro does not have it.
  const waitsLoop = (d, fx) => fx.moveId && fx.state === "armed" && engine.decks[d].loop?.on && fx.startMs >= engine.decks[d].loop.endMs
  const busy = () => DECKS.some(d => Object.values(live[d]).some(fx => !waitsLoop(d, fx)))

  function queueProfile(next, air) {
    const deck = engine.decks[air]
    const plan = deck && roteiro(air)
    const loaded = deck && track(air)
    request = {settings: next, air, load: deck?.loadToken, seek: deck?.seekVersion, plan,
      from: deck?.positionMs(), at: deck ? nextProfileBoundary(loaded, deck, gridPhase(loaded), pilots[air].protectedWindows) : Infinity}
  }

  function applySettings(next) {
    // Reselecting the current profile can cancel a request, never save a live draft.
    if (next === settings) return cancelPending()
    if (settings.on && next.on && profileId(next) !== profileId(settings)) {
      const air = engine.programDeck()
      if (air || engine.snapshot().transitioning || busy()) {
        queueProfile(next, air)
        paintAuto()
        return
      }
    }
    commitSettings(next)
  }

  function vocalConflict(d, checkedBoundary) {
    roteiro(d) // refresh protected windows on a new load or updated transcript
    const deck = engine.decks[d], at = deck.positionMs()
    // Only the queued record had a full beat checked at its boundary. A new
    // record or an open second fader can be between two syllables right now.
    const beat = !checkedBoundary && deck.bpm > 0 ? beatGrid({beats: track(d)?.beats, bpm: deck.bpm}).beatMs(at) : 0
    return pilots[d].protectedWindows.some(([start, end]) => at < end && (start <= at || start < at + beat))
  }

  function advanceProfile(air, {transitioning, xfadePos}) {
    if (!request) return
    const deck = engine.decks[air]
    if (transitioning || busy()) {
      if (deck && request.air === air && deck.positionMs() >= request.at) queueProfile(pending(), air)
      return
    }
    if (!deck) return commitSettings(pending())
    const sameRecord = request.air === air && request.load === deck.loadToken
    if (sameRecord) {
      const at = deck.positionMs()
      // A seek, changed analysis or delayed background tick cannot redeem a
      // missed boundary. Wait for a fresh one on this record.
      if (request.seek !== deck.seekVersion || request.plan !== roteiro(air) ||
          at - request.at > COPILOT_MS * (deck.playbackRate || 1) * 2) return queueProfile(pending(), air)
      if (at < request.at) return
    }
    // A change of record is itself a boundary. Check both open faders.
    const other = air === "a" ? "b" : "a"
    const mixed = xfadePos > 0 && xfadePos < 1 && engine.decks[other].audible() && engine.decks[other].controls?.level !== 0
    if (vocalConflict(air, sameRecord) || (mixed && vocalConflict(other, false))) return queueProfile(pending(), air)
    commitSettings(pending())
  }

  function commitSettings(next, editing = false) {
    const before = settings
    const changed = profileId(before) !== profileId(next)
    // A tuning edit belongs to the current profile, even while another waits.
    const waiting = request && !changed && next.on ? profileId(pending()) : null
    request = null
    settings = next
    rules = tunedRules(settings)
    settingsKey = tuningKey(settings)
    if (editing) saveState = dirty() ? "dirty" : "clean"
    else if (changed || before.on !== settings.on) {
      remember(setOn(setProfile(saved, profileId(next)), next.on), false)
    } else remember(settings, false)
    if (waiting) queueProfile(setProfile(settings, waiting), engine.programDeck())
    if (changed) onProfileChange(settings)
    for (const d of DECKS) {
      // Switching Auto off takes back what it held armed or sounding: the feed names it, as a pad's cancel does.
      const held = before.on && !settings.on ? Object.values(live[d]).filter(fx => fx.moveId) : []
      release(d)
      const cut = held.filter(fx => !live[d][fx.kind]).map(fx => NAMES[fx.kind])
      if (cut.length) say(d, `FX Auto desligado: ${NAME_LIST.format(cut)} ${cut.length === 1 ? "cancelado" : "cancelados"}`, "auto")
      paintPilot(d)
    }
    paintAuto()
    if (before.on !== settings.on) {
      log(`copiloto de efeitos ${settings.on ? "ligado" : "desligado"} nos dois decks`)
      if (settings.on) for (const d of DECKS) whenPlanned(d, () => explainPilot(d))
    } else if ((changed || before.level !== settings.level) && settings.on) {
      for (const d of DECKS) {
        if (!track(d)) continue
        whenPlanned(d, () => {
          const {trackLimit, minGapBeats} = rules, plan = roteiro(d)
          const most = Number.isFinite(trackLimit) ? `até ${trackLimit} por faixa` : "remix contínuo"
          say(d, `${profileLabel()} · roteiro desta faixa: ${plan.length ? describe(plan) : "vazio"} · ${most}, respiro de ${beatsText(minGapBeats)}`, "auto")
        })
      }
    }
  }

  function sameSpot(fx, next) {
    const before = fx.planned
    return before && next && next.kind === fx.kind && next.fromMs === before.fromMs &&
      next.answer === before.answer && next.landMs === before.landMs && next.tailMs === before.tailMs && next.protectUntilMs === before.protectUntilMs &&
      next.rest?.fromMs === before.rest?.fromMs && next.rest?.toMs === before.rest?.toMs
  }

  // Whether new timing puts the voice under what is left of a sounding move, by the
  // roteiro's own test: a return answers to the rest it was armed with, which the new plan
  // must still give it whole; any other move stays clear of the protected windows. A verse
  // room was planned over sung lines, vocal cues included, so only a chorus ends it.
  function overVoice(d, fx, next) {
    const {rest} = fx.planned, at = engine.decks[d].positionMs(), {startMs, tailMs} = reservation(fx)
    if (rest && !(next?.rest?.toMs >= rest.toMs)) return true
    const [from, to] = rest ? [Math.max(at, rest.fromMs), rest.toMs] : [Math.max(at, startMs), tailMs]
    if (fx.planned.verse) return pilots[d].protectedWindows.some(([start, end, hook]) => hook && from < end && to > start)
    // A vocal cue the DJ confirmed protects its sixteen beats, as in the planner's measured phrases.
    const beat = 60_000 / engine.decks[d].bpm
    const cues = (track(d)?.markers ?? []).filter(m => m.type === "vocal").map(m => [m.ms, m.ms + 16 * beat])
    return [...pilots[d].protectedWindows, ...cues].some(([start, end]) => from < end && to > start)
  }

  // One moment can call for a different throw or block at another level. Only an
  // unchanged move stays armed; what already sounds rings out, unless new timing
  // (lyrics, beats, a first cue) brings the voice in under it.
  function release(d, timingChanged = false) {
    const plan = script(d), effects = Object.values(live[d])
    const kept = effects.filter(fx => !fx.moveId || fx.state === "on")
    releasing = true
    for (const fx of effects) {
      if (!fx.moveId || (settings.on && fx.state !== "armed" && !timingChanged)) continue
      // An effect the DJ switched off lets go at once, whatever plan is still being measured.
      if (fx.state === "armed" && rules.off.has(fx.kind)) {
        engine.oneClickFx(d, fx.kind, {})
        continue
      }
      const before = fx.planned, next = plan.find(move => move.id === fx.moveId)
      const unchanged = sameSpot(fx, next)
      if (fx.state === "on" && unchanged) continue
      // A move with no record of how it was armed cannot be vouched for: it goes, as an armed one does.
      if (fx.state === "on" && settings.on && before) {
        if (!overVoice(d, fx, next)) continue
        say(d, `${who(before)} encerrou ${NAMES[fx.kind]} antes do fim: a voz entra neste trecho`, "auto")
      }
      const fits = unchanged && !blocker(kept.map(reservation), next)
      if (!fits || next.sliceBeats !== before.sliceBeats || fx.presence !== presence(fx.kind)) {
        engine.oneClickFx(d, fx.kind, {})
        // This spot was already armed. Its regular arm window may have closed while the DJ tuned it.
        if (fits) arm(d, currentPilot(d), next, track(d))
      }
      if (live[d][fx.kind]) kept.push(live[d][fx.kind])
    }
    releasing = false
  }

  // "3 na voz e 2 na banda": the roteiro's size, as the feed says it.
  function describe(plan) {
    const support = plan.filter(m => isSupportFx(m.kind)).length
    const voz = plan.filter(m => m.layer === "voz").length, banda = plan.length - voz - support
    return [voz && `${voz} na voz`, banda && `${banda} na banda`, support && `${support} ${support === 1 ? "toque de apoio" : "toques de apoio"}`].filter(Boolean).join(" e ")
  }

  // Why Auto will (or cannot) act on this record: said once when it is switched on
  // and on every load while on, so a silent Auto is never a mystery.
  function explainPilot(d, loadNotice = false) {
    const loaded = track(d), deck = engine.decks[d], name = "FX Auto"
    if (!loaded) return
    const sense = profileLabel().toLowerCase()
    const explain = (reason, tone) => say(d, `${name}: ${reason}`, tone, loadNotice)
    if (!(deck.bpm > 0)) return explain(REASONS["sem-bpm"], "refused")
    const plan = roteiro(d)
    if (plan.length === 0) {
      const reason = emptyReason(loaded, deck)
      return explain(`${reason} (${sense})`, reason === WAITING ? "auto" : "refused")
    }
    explain(`roteiro com ${describe(plan)} (${sense})`, "auto")
  }

  // Why this record's roteiro is empty at this level: the real cause, not a guess.
  function emptyReason(loaded, deck) {
    const spans = lineSpans(loaded.lyrics || [], lengthMs(deck))
    // Only a level with a band layer looks at the record's sections.
    if (loaded.transcribed && checksBand(rules) && spans.length < 2) {
      if (!tracked(loaded).beatTimes) return "faltam batidas rastreadas para avaliar a banda"
      if (!getDeckAudio(deck.trackId)) return WAITING
      return "nenhuma mudança de banda coube entre os trechos protegidos"
    }
    if (spans.length === 0) return "faixa sem letra transcrita"
    if (!spans.some(located)) return `a letra desta faixa ainda não tem o fim da voz medido em nenhuma linha`
    if (spans.filter(located).every(span => span.gapMs < Math.max(1, rules.minGapBeats) * 60_000 / deck.bpm)) {
      return `nenhuma linha desta letra deixa ${beatsText(Math.max(1, rules.minGapBeats))} de respiro`
    }
    return "nenhum lance foi selecionado com estes ajustes"
  }

  function inspect(d, positionMs, id = null) {
    const deck = engine.decks[d], loaded = track(d), pilot = currentPilot(d)
    const plan = loaded ? roteiro(d) : NOTHING
    const heard = Object.values(live[d])
    const confirmed = new Map(pilot.playedDecision)
    for (const current of heard) if (current.decision) confirmed.set(current.moveId, current.decision)
    const evidence = confirmed.size ? [...pilot.decisions.filter(row => !confirmed.has(row.id)), ...confirmed.values()] : pilot.decisions
    const at = id == null ? evidence.filter(row => row.fromMs <= positionMs && positionMs <= row.toMs) : []
    let rows = id == null ? at : evidence.filter(row => row.id === id)
    const scripted = script(d)
    const moves = id ? scripted.filter(move => move.id === id) :
      scripted.filter(move => move.fromMs <= positionMs && positionMs <= move.tailMs)
    // A breather, a manually fired pedal or a previously armed version can exist outside the current plan.
    rows = [...rows]
    for (const fx of heard) {
      const key = fx.moveId ?? `mao:${fx.kind}`
      if ((id ? key !== id : positionMs < fx.startMs || positionMs > (fx.plan?.tailEndMs ?? fx.endMs)) || rows.some(row => row.id === key)) continue
      rows.push({id: key, kind: fx.kind, atMs: fx.startMs, reason: fx.moveId ? "O motor conservou o lance que já estava armado." : "O DJ acionou o pedal à mão.", alternatives: []})
    }
    for (const move of moves) {
      if (!rows.some(row => row.id === move.id)) rows.push({id: move.id, kind: move.kind, atMs: move.landMs,
        reason: move.finale ? "O Respiro marcou a última frase para um eco de despedida." : "O roteiro marcou este ponto; os motivos do arranjo não estão disponíveis.", alternatives: []})
    }
    let context = null
    if (!loaded) context = "Carregue uma faixa neste deck."
    else if (!(deck.bpm > 0)) context = "A faixa ainda não tem BPM para planejar os lances."
    else if (!settings.on) context = "O FX Auto está desligado."
    else if (engine.snapshot().transitioning) context = "A transição tem prioridade sobre novas entradas de efeitos."
    else if (engine.programDeck() !== d) context = "O FX Auto só dispara no deck que está na pista."
    if (!context && !rows.length) {
      const vocals = pilot.protectedWindows.filter(([start, end]) => start <= positionMs && positionMs < end)
      if (vocals.length) context = vocals.some(([, , hook]) => hook) ? "Refrão protegido neste trecho. O FX Auto reserva os efeitos de banda para fora dele." :
        "Há canto marcado aqui. O FX Auto preserva a voz ao escolher onde entram os efeitos de banda."
      else if (!plan.length) context = emptyReason(loaded, deck)
      else context = "Nenhum candidato registrado neste instante."
    }
    const entries = rows.map(row => {
      const move = moves.find(m => m.id === row.id) ?? scripted.find(m => m.id === row.id)
      const fx = heard.find(fx => (fx.moveId ?? `mao:${fx.kind}`) === row.id)
      const beat = 60_000 / deck.bpm, pastWindow = move && positionMs > armWindow(move, beat).to
      const taken = move && !fx && handedOver(d, move, beat)
      let status
      if (fx) status = fx.state === "on" ? "Soando" : "Armado"
      else if (pilot.fired.has(row.id)) status = "Executado"
      else if (pilot.skipped.has(row.id)) status = "Retirado pelo DJ"
      else if (pilot.dropped.has(row.id)) status = `Não executado · ${pilot.dropped.get(row.id)}`
      else if (taken) status = `Não executado · ${HANDOVER}`
      else if (row.status === "rejected") status = "Ficou de fora"
      else if (!move && settings.on) status = "Fora do roteiro atual"
      else if (pastWindow) status = "Janela passou sem confirmação de execução"
      else status = "Previsto"
      // As skip() does: a move Auto holds armed can still be taken out, a capture that runs cannot.
      // That one is stopped as stop() does, so the two never apply to the same move.
      return {...row, status, kind: fx?.kind ?? row.kind, canStop: fx?.state === "on", canSkip: Boolean(move && !move.finale && (fx ? fx.state === "armed" : !pastWindow && !taken) &&
        !pilot.fired.has(row.id) && !pilot.dropped.has(row.id) && row.status !== "rejected"), skipped: pilot.skipped.has(row.id)}
    })
    return {load: deck.loadToken, atMs: positionMs, context, entries}
  }

  const audioPosition = d => kind => engine.decks[d].fx?.audioPositionMs?.(kind)
  const fxClock = {a: audioPosition("a"), b: audioPosition("b")}
  const soundingNow = (fx, pos) => fx.state === "on" && (fxClock[fx.deck](fx.kind) ?? pos) >= audibleStart(fx)

  // While an effect sounds its name stands in the jog's centre, the voice over the band;
  // it leaves with the effect. The engine reports "on" a little early: the name hits on the word.
  function paintCaption(d, positionMs) {
    const caption = captions[d]
    const sounding = Object.values(live[d]).filter(fx => soundingNow(fx, positionMs))
    for (const fx of sounding) if (fx.moveId) pilots[d].heard.add(fx.moveId)
    const [auto, hand] = sources[d]
    if (auto && hand) {
      const names = automatic => sounding.filter(fx => !!fx.moveId === automatic)
        .map(fx => fx.kind === "repete" && fx.plan?.plays ? `Repete${fx.plan.answerGain ? " em camada" : ""} ×${fx.plan.plays}` : NAMES[fx.kind]).join(" + ")
      for (const [el, text] of [[auto, names(true)], [hand, names(false)]]) {
        if (el.textContent !== text) {
          el.textContent = text
          el.title = text
        }
        if (el.hidden !== !text) el.hidden = !text
      }
    }
    if (!caption) return
    const names = layer => sounding.filter(fx => LAYER[fx.kind] === layer).map(fx => NAMES[fx.kind]).join(" + ")
    const voz = names("voz"), banda = names("banda")
    for (const [plate, text] of [[caption.voz, voz], [caption.banda, voz && banda ? `+ ${banda}` : banda]]) {
      if (!plate) continue
      if (plate.textContent !== text) plate.textContent = text
      if (plate.hidden !== !text) plate.hidden = !text
    }
    if (caption.el.hidden !== !sounding.length) caption.el.hidden = !sounding.length
  }

  // With Auto on the breather can echo the voice of
  // the end, on the deck on air, when the next boundary is a breather. It is a move like
  // the roteiro's — in the pauta ahead of time, said in the feed, the DJ can take it out —
  // and a move the roteiro already has on that line is the voice of the end itself.
  function finaleOf(d, pilot, deck, loaded) {
    const spot = finaleSpot({lines: loaded.lyrics, bpm: deck.bpm, durationMs: lengthMs(deck)})
    if (!spot || roteiro(d).some(move => move.line === spot.line)) return null
    const id = `fim@${spot.index}`
    return pilot.finale?.id === id && pilot.finale.line === spot.line ? pilot.finale
      : {id, layer: "voz", kind: "eco", fromMs: spot.fromMs, landMs: spot.landMs, label: spot.line.label, line: spot.line, finale: true, lush: true,
        rest: {fromMs: Math.max(spot.landMs, spot.line.end_ms ?? spot.landMs),
          toMs: Math.min(lengthMs(deck), spot.landMs + (spot.line.gap_ms ?? Infinity))}}
  }

  // When a planned move should be armed, from where the needle is (beats ahead):
  // a throw 2-8 beats before its word, a band block as it starts, the radio at its start.
  function armWindow(move, beat) {
    // A sung Rádio motif may last less than three beats. Arm the full pickup
    // like a band block. Only the eight-beat intro allows a late entrance.
    if (move.verse || move.radioMotif || BEDS.includes(move.kind)) return {from: move.fromMs - 4 * beat, to: move.fromMs - beat}
    if (move.kind === "radio") return {from: move.fromMs - 2 * beat, to: move.landMs - 5 * beat}
    return throwArmWindow(move.fromMs, beat)
  }

  function reservation({deck, kind, moveId, startMs, plan}) {
    const offset = engine.decks[deck].fx?.loopOffsetMs?.(kind) ?? 0
    return {kind, moveId, startMs: startMs + offset, tailMs: plan.tailEndMs + offset}
  }

  // A physical group cannot be armed twice. Independent groups may
  // prepare ahead, even on Baixa, if their actual windows don't overlap.
  function blocker(effects, move) {
    const owner = effects.find(fx => FX_GROUP[fx.kind] === FX_GROUP[move.kind])
    if (owner) return owner.kind
    let overlap = effects.filter(fx => fx.startMs < move.tailMs && move.fromMs < fx.tailMs)
    if (isSupportFx(move.kind)) {
      const main = overlap.find(fx => fx.kind !== "horizonte")
      if (main) return main.kind
    } else {
      const hand = overlap.find(fx => !fx.moveId && isSupportFx(fx.kind))
      if (hand && move.kind !== "horizonte") return hand.kind
      overlap = overlap.filter(fx => !isSupportFx(fx.kind))
    }
    if (!rules.layered) return overlap[0]?.kind ?? null
    if (overlap.length < rules.atOnce) return null
    for (const fx of overlap) {
      const at = Math.max(move.fromMs, fx.startMs)
      if (overlap.filter(other => other.startMs <= at && at < other.tailMs).length >= rules.atOnce) return fx.kind
    }
    return null
  }

  function runPilots() {
    pass++
    inPass = true // say() stacks what this pass says on one deck
    const snap = engine.snapshot()
    const air = engine.programDeck()
    const onLoad = pendingOnLoad()
    advanceProfile(air, snap)
    if (request) paintPhrase(air)
    // A seek or a missed phrase can change what the request waits for: its line follows.
    if (request && pendingOnLoad() !== onLoad) paintAuto()
    for (const d of DECKS) {
      const pilot = currentPilot(d), deck = engine.decks[d], loaded = track(d)
      if (pilot.announceLoad) {
        if (settings.on && loaded) roteiro(d)
        if (!pilot.work) {
          pilot.announceLoad = false
          if (settings.on) explainPilot(d, true)
        }
      }
      // Only the deck the room hears: a pre-listen in the headphones is not the show.
      const onAir = Boolean(loaded) && air === d
      pilot.finale = settings.on && !rules.off.has("eco") && onAir && snap.breatherNext ? finaleOf(d, pilot, deck, loaded) : null
      // A transition owns both decks (and their filters) until it is over.
      if (settings.on && loaded) roteiro(d)
      if (pilot.newTiming || pilot.newAudioPlan) {
        const timingChanged = pilot.newTiming
        pilot.newTiming = false
        pilot.newAudioPlan = false
        release(d, timingChanged)
      }
      // "on" precedes the sound (a landing lead, a silent capture): note what was heard.
      for (const fx of Object.values(live[d])) if (fx.moveId && soundingNow(fx, deck.positionMs())) pilot.heard.add(fx.moveId)
      if (settings.on && onAir && !snap.transitioning) play(d, pilot, deck, loaded)
      paintPilot(d)
    }
    inPass = false
    sheet?.refreshScore?.()
    sheet?.refreshTotals()
  }

  function play(d, pilot, deck, loaded) {
    const beat = 60_000 / deck.bpm, at = deck.positionMs()
    for (const move of script(d)) {
      const window = armWindow(move, beat)
      if (at < window.from) {
        // Not due yet. After a rewind, what Auto let go on the last pass is back.
        pilot.dropped.delete(move.id)
        pilot.blocked.delete(move.id)
        pilot.lost.delete(move.id)
        continue
      }
      if (pilot.fired.has(move.id) || pilot.skipped.has(move.id) || pilot.dropped.has(move.id)) continue
      if (at > window.to) {
        // The needle passed it (a seek, a late load): nothing to say — unless Auto was
        // waiting on a taken layer the whole time, and that is a drop the DJ must hear of.
        const holder = pilot.blocked.get(move.id)
        if (holder) drop(d, pilot, move, `ocupado, ${NAMES[holder]} ainda soava`)
        // Or it had armed and the engine took it back (the record moved, a late landing).
        // Said once and not held against it: a cue back into its window arms it again.
        else if (pilot.lost.delete(move.id) && !armedMove(d, move.id)) {
          say(d, `${who(move)} pulou ${NAMES[move.kind]}: armou, mas não chegou a soar${where(move)}`, "refused")
        }
        continue
      }
      if (armedMove(d, move.id)) continue
      // Do not start an old arrangement across the requested change, and say what it costs.
      if (request && !move.finale && (request.air !== d || move.tailMs >= request.at || busy())) {
        if (handedOver(d, move, beat)) drop(d, pilot, move, HANDOVER)
        continue
      }
      // Nor from the plan a tuning change is about to replace, while the new one is measured.
      if (pilot.retuning && !move.finale) continue
      const effects = Object.values(live[d]).map(reservation)
      const holder = blocker(effects, move)
      if (holder) pilot.blocked.set(move.id, holder)
      else {
        // A support touch may never occupy a primary move's physical slot.
        const touch = effects.find(fx => fx.kind === "acento")
        if (!isSupportFx(move.kind) && touch?.moveId &&
            touch.startMs < move.tailMs && move.fromMs < touch.tailMs &&
            (move.kind !== "horizonte" || effects.length >= rules.atOnce)) {
          engine.oneClickFx(d, "acento", {})
        }
        arm(d, pilot, move, loaded)
      }
    }
  }

  const who = move => move.finale ? "Respiro" : "FX Auto"
  const where = move => move.label ? ` · “${move.label}”` : ["subida", "repete", "queda"].includes(move.kind) ? " · até a virada" : ""

  // A move Auto will not play on this pass, said where the DJ is looking.
  function drop(d, pilot, move, why) {
    pilot.blocked.delete(move.id)
    pilot.dropped.set(move.id, why)
    say(d, `${who(move)} pulou ${NAMES[move.kind]}: ${why}${where(move)}`, "refused")
  }

  // The engine gets the move itself: its id comes back on every report, and a band move
  // sounds where the roteiro planned it.
  function presence(kind) {
    if (!rules.psychedelicHigh || (kind !== "reverso" && kind !== "horizonte")) return null
    const weight = rules.amount[kind] ?? 1
    return weight > 1 ? "muito" : weight < 1 ? "pouco" : "normal"
  }

  function arm(d, pilot, move, loaded) {
    pilot.blocked.delete(move.id)
    const lyrics = move.rest ? [{...move.line, gap_ms: move.rest.toMs - move.landMs}]
      : move.layer === "voz" ? [move.line] : loaded.lyrics || []
    const strength = presence(move.kind)
    const result = engine.oneClickFx(d, move.kind, {lyrics, gridPhaseMs: gridPhase(loaded), ...tracked(loaded), ...(move.lush ? {lush: true} : {}),
      ...(strength ? {extendedEnvelope: true, presence: strength} : {}),
      move: {id: move.id, fromMs: move.fromMs, landMs: move.landMs, label: move.label,
        ...(move.rest ? {rest: move.rest} : {}), ...(move.verse ? {verse: true, tailMs: move.tailMs} : {}),
        ...(move.protectUntilMs ? {protectUntilMs: move.protectUntilMs} : {}),
        ...(move.answer ? {answer: true} : {}), ...(move.sliceBeats ? {sliceBeats: move.sliceBeats} : {})}})
    if (!result.ok) return drop(d, pilot, move, refusal(d, move.kind, result.reason))
    pilot.lost.delete(move.id)
    say(d, `${who(move)} armou ${NAMES[move.kind]}${where(move)}${move.finale ? " · a voz do fim" : ""}`, "auto")
  }

  // The roteiro as the wave names it ahead of the needle. One array per plan and set of
  // lit moves: the wave asks every frame, and nothing changes between most of them.
  function waveRoteiro(d) {
    const pilot = pilots[d], plan = script(d)
    if (pilot.wave?.plan === plan) return pilot.wave.list
    const reports = Object.values(live[d])
    const active = new Map(reports.map(fx => [fx.moveId, fx]))
    const visible = pilot.skipped.size ? plan.filter(move => !pilot.skipped.has(move.id)) : plan
    const list = Array.from(displayedMoves(visible, reports, pilot.fired), move => {
      const fx = active.get(move.id), kind = fx?.kind ?? move.kind
      const start = fx?.plan ? audibleStart(fx) : moveStart(move)
      const voice = move.layer === "voz"
      return {kind, layer: move.layer, name: NAMES[kind], fromMs: voice ? move.fromMs : start,
        landMs: voice ? start : move.landMs, lit: !!fx}
    })
    pilot.wave = {plan, list}
    return list
  }

  // The block picker: hold a throw (or ArrowUp on it) to choose how many beats it lasts.
  // The recommended block is the one the engine would take for the spot it would pick now.
  const pickers = Object.fromEntries(DECKS.map(d => [d, {el: byId(`dj-blocks-${d}`), button: null, hold: null, held: false}]))

  function recommended(d, kind) {
    const deck = engine.decks[d], loaded = track(d)
    if (!(deck.bpm > 0)) return null
    const durationMs = lengthMs(deck)
    const spot = findSpot(kind, {positionMs: deck.positionMs(), bpm: deck.bpm, durationMs, loop: deck.loop,
      gridPhaseMs: gridPhase(loaded), lyrics: loaded?.lyrics || [], ...tracked(loaded)})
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
      // WebKit can blur the keyboard-selected block to the workspace on
      // mouse down. Keep focus inside the picker until release selects a block.
      cell.addEventListener("mousedown", e => {
        if (e.button === 0) e.preventDefault()
      }, {signal: aborts.signal})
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
    paintPilot(d)
  }
  byId("dj-fxauto")?.addEventListener("click", () => applySettings(setOn(settings, !settings.on)), {signal: aborts.signal})
  const sheet = mountFxSheet({doc, read: () => settings, write: applySettings, pending, pendingOnLoad, cancelPending, profileSet, compare,
    edit: next => commitSettings(next, true), state: () => saveState, save: () => remember(settings, true),
    totals: d => track(d) && settings.on ? count(d).total + count(d, true).total : null})

  // The engine schedules ahead. A silent capture is still waiting for its return.
  function paintPedal(fx, positionMs) {
    if (!sheet) return
    const state = soundingNow(fx, positionMs) ? "on" : "armed"
    if (state === fx.pedalState) return
    fx.pedalState = state
    sheet.activity(fx.deck, fx.kind, state, !!fx.moveId)
  }

  paintAuto()
  const pilotTimer = timers.setInterval(runPilots, COPILOT_MS)

  return {
    // Auto's settings for both decks, and a way to change them as the bandeja does
    // (a controller mapping, a test): fx_settings.js builds the next ones.
    compare,
    settings: () => settings,
    setSettings: applySettings,
    pending,
    cancelPending,
    refreshSet: () => sheet?.refreshSet?.(),

    // The deck a key acts on: the one on air (else the one playing); Shift sends it to the other.
    keyDeck(other = false) {
      const onAir = engine.snapshot().activeDeck || DECKS.find(d => engine.decks[d].audible()) || "a"
      return other ? (onAir === "a" ? "b" : "a") : onAir
    },

    // Keyboard E / S / R / P / U / G.
    key(kind, other = false) {
      const d = this.keyDeck(other)
      const button = byId(`dj-throw-${d}-${kind}`)
      if (button) fire(d, button)
    },

    // The engine's "oneClickFx" report: armed, on or off, with the spot, its plan and —
    // for a move Auto (or the breather) armed — the move's id.
    event(report) {
      const {deck, kind, state, waitMs, durationMs, label, moveId = null, reason, atMs} = report
      const button = byId(`dj-throw-${deck}-${kind}`)
      const pilot = pilots[deck]
      const nextMoveId = state === "off" ? null : moveId
      if ((live[deck][kind]?.moveId ?? null) !== nextMoveId) pilot.wave = null
      if (state === "off") {
        const was = live[deck][kind]
        // The count pays for what sounded: an effect taken back before its sound reached
        // the room costs nothing, and the same pass or a rewind may still play it. Where
        // the needle went says nothing: only what a frame or a tick saw sounding, what ran
        // to its end, or how far the effect's own clock had come (a hidden tab has no frames).
        if (moveId && was && pilot.fired.has(moveId) && !pilot.heard.has(moveId) && reason !== "done" &&
            !(atMs >= audibleStart(was))) {
          pilot.fired.delete(moveId)
          pilot.playedDecision.delete(moveId)
          if (was.planned?.verse) pilot.versePlayed = false
        }
        if (moveId && !releasing && !pilot.fired.has(moveId) && !["hand", "filter", "done"].includes(reason)) pilot.lost.add(moveId)
        delete live[deck][kind]
        sheet?.activity(deck, kind, "off")
        // The DJ's hand on a move still armed takes it out of the roteiro (its chip puts
        // it back); the filter knob taking the band only lets it go for this pass.
        if (moveId && !releasing && !pilot.fired.has(moveId)) {
          if (reason === "hand") pilot.skipped.add(moveId)
          else if (reason === "filter") pilot.dropped.set(moveId, "O DJ assumiu o filtro antes da entrada do efeito.")
        }
      } else {
        const planned = state === "armed" && moveId ? script(deck).find(move => move.id === moveId) : live[deck][kind]?.planned
        // Where the record was when it armed: the wait bar measures from there.
        const decision = state === "armed" ? pilot.decisions.find(row => row.id === moveId && row.status === "planned") :
          live[deck][kind]?.decision
        live[deck][kind] = {...report, planned, decision, presence: presence(kind), fromMs: state === "armed"
          ? report.startMs - (waitMs || 0) * (engine.decks[deck].playbackRate || 1)
          : live[deck][kind]?.fromMs}
        if (sheet) paintPedal(live[deck][kind], engine.decks[deck].positionMs())
      }
      // The count pays for what sounded: a move cancelled while armed costs nothing.
      if (state === "on" && moveId && !pilot.fired.has(moveId)) {
        const inRoteiro = pilot.plan.some(move => move.id === moveId)
        pilot.fired.set(moveId, inRoteiro ? heardMove(report) : null)
        if (live[deck][kind]?.planned?.verse) pilot.versePlayed = true
        if (live[deck][kind]?.decision) pilot.playedDecision.set(moveId, live[deck][kind].decision)
        const {used, total} = count(deck)
        if (settings.on && inRoteiro && !isSupportFx(kind) && used >= total) {
          say(deck, `FX Auto: roteiro completo nesta faixa (${used} de ${total})`, "auto")
        }
      }
      paintPilot(deck)
      if (!button) return
      // Restart the button's animations when a seek re-arms the same effect.
      button.dataset.state = "off"
      void button.offsetWidth
      button.style.setProperty("--throw-progress", "0")
      button.style.setProperty("--throw-ring", `${durationMs || 0}ms`)
      button.dataset.state = state
      button.dataset.origin = moveId ? "auto" : "hand"
      button.setAttribute("aria-pressed", String(state !== "off"))
      if (state === "armed" && !moveId) say(deck, `${labelOf(button)} armado${label ? ` · “${label}”` : " na batida"}`)
    },

    // The jog as the effect's clock: four marks charge up to the word, then the ring drains.
    paint(d, positionMs) {
      for (const fx of Object.values(live[d])) {
        if (fx.state === "on" && fx.pedalState !== "on") paintPedal(fx, positionMs)
        if (fx.state !== "armed") continue
        const button = byId(`dj-throw-${d}-${fx.kind}`)
        const span = fx.startMs - fx.fromMs
        const progress = span > 0 ? Math.min(1, Math.max(0, (positionMs - fx.fromMs) / span)) : 1
        const value = String(Math.round(progress * 100) / 100)
        if (button && button.style.getPropertyValue?.("--throw-progress") !== value) button.style.setProperty("--throw-progress", value)
      }
      paintCaption(d, positionMs)
      const parts = rings[d]
      if (!parts) return
      const reading = ringReading(Object.values(live[d]), positionMs, fxClock[d])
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
        marks[d]?.settingsKey !== settingsKey) {
        const list = loaded ? suggestions(loaded.lyrics, bpm, durationMs, rules) : null
        // Auto's lamps light only while Auto is on; both arrays are built once per track and tempo.
        marks[d] = {lyrics: loaded?.lyrics, bpm, durationMs, settingsKey, list, plain: list?.map(mark => ({...mark, auto: false}))}
      }
      return {throwShapes: throwShapes(Object.values(live[d]), accents[d], positionMs, entry),
        suggestions: settings.on ? marks[d].list : marks[d].plain, roteiro: waveRoteiro(d)}
    },

    // The pauta under the deck's pads: what plays by itself around the needle (the
    // roteiro, the breather's finale), plus a hand's throws.
    // why: what keeps the lanes empty (no record, no BPM, an empty roteiro with its reason,
    // Auto off); ahead: the next move still to come, even beyond the window.
    pauta(d, positionMs) {
      const pilot = pilots[d], deck = engine.decks[d], loaded = track(d)
      const plan = loaded ? roteiro(d) : NOTHING
      const why = !loaded ? "sem-faixa" : !(deck.bpm > 0) ? "sem-bpm" : plan.length === 0 ? (pilot.work ? "medindo" : "vazio") : !settings.on ? "desligado" : null
      const loopEndMs = deck.loop?.on ? deck.loop.endMs : Infinity
      const beat = 60_000 / deck.bpm
      // A move whose arm window the needle passed reads as past, like one Auto let go.
      const missed = new Set(pilot.dropped.keys())
      let coming
      for (const move of script(d)) {
        if (!playable(d, pilot, move, positionMs, beat)) {
          if (!pilot.fired.has(move.id) && !pilot.skipped.has(move.id)) missed.add(move.id)
        } else if (moveStart(move) > positionMs && (!coming || moveStart(move) < moveStart(coming))) coming = move
      }
      return {...pautaItems({plan: script(d), done: pilot.fired, dropped: missed, skipped: pilot.skipped,
        live: live[d], audioPositionMs: fxClock[d], positionMs, loopEndMs, bpm: deck.bpm}), on: settings.on, load: deck.loadToken, why, total: plan.filter(m => !isSupportFx(m.kind)).length,
        reason: why === "vazio" ? `${emptyReason(loaded, deck)} (${profileLabel().toLowerCase()})` : null,
        ahead: coming ? {name: NAMES[coming.kind], label: coming.label, atMs: moveStart(coming),
          ...(coming.fromMs >= loopEndMs ? {afterLoop: true} : {}),
          ...(coming.sliceBeats ? {sliceBeats: coming.sliceBeats} : {})} : null}
    },

    inspect,

    // The DJ takes a move out of the roteiro (or puts it back) before it sounds.
    skip(d, id) {
      const pilot = pilots[d], move = script(d).find(m => m.id === id)
      const held = Object.values(live[d]).find(fx => fx.moveId === id)
      if (!move || pilot.fired.has(id) || (held && held.state !== "armed")) return false
      // An armed move is let go as a press on its pad would: most kinds have no pad.
      if (held) engine.oneClickFx(d, held.kind, {})
      const out = !!held || !pilot.skipped.delete(id)
      if (out) pilot.skipped.add(id)
      pilot.wave = null
      // A compact deck may ellipsize a long lyric. Keep the outcome before it.
      const outcome = out ? "saiu do roteiro" : "voltou ao roteiro"
      say(d, `${NAMES[move.kind]} ${outcome}${move.label ? ` · “${move.label}”` : ""}`, "auto")
      return true
    },

    // The DJ stops one effect the engine already runs (sounding, or capturing for its return)
    // as a second press on its pad would: most kinds have no pad. Its tail rings out as the
    // effect defines, and the count keeps what reached the room.
    stop(d, id) {
      const fx = Object.values(live[d]).find(fx => (fx.moveId ?? `mao:${fx.kind}`) === id)
      if (fx?.state !== "on" || !engine.oneClickFx(d, fx.kind, {}).ok) return false
      say(d, `${NAMES[fx.kind]} cancelado`)
      return true
    },

    destroy() {
      request = null
      paintTheme(false)
      sheet?.destroy()
      timers.clearInterval(pilotTimer)
      for (const d of DECKS) {
        timers.clearTimeout(pilots[d].measuring)
        pilots[d].work = null
      }
      for (const picker of Object.values(pickers)) timers.clearTimeout(picker.hold)
      for (const el of fading) timers.clearTimeout(el._timer)
      fading.clear()
      aborts.abort()
    },
  }
}
