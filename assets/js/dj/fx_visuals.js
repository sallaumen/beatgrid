// What the booth draws for the one-click effects, and the copilot's rules.
// Everything here is computed from the engine's own plan (one_click_fx.js
// planFor): the screen shows where each repeat will sound and how loud, when
// the voice returns and ducks it, how long the room rings, when the radio
// opens — never a decoration on top of the sound.

import {lineSpans} from "./lyrics_lane.js"
import {ROOM_MIN_GAP_MS, sizeSpot} from "./one_click_fx.js"

const AMBER = "#ffb020"
const COUNT_BEATS = 4
const AUTO = Object.freeze({leadBeats: 2, reachBeats: 8})

export function throwArmWindow(startMs, beat) {
  return {from: startMs - AUTO.reachBeats * beat, to: startMs - AUTO.leadBeats * beat}
}

// How eager Auto is, in one table (the copilot's weights). The roteiro spreads each
// level's budget over the whole song (fx_roteiro.js); test/js/support/roteiro_stats.mjs
// measures what a level does to a library (numbers in the descriptions come from it).
//   description  what the level does, as the booth explains it to the DJ
//   budget       moves per load from the song's moments
//   useReserve  let measured moments use fill slots within the same ceiling
//   soloReply   vary successive solos and allow a tracked filter response
//   minGapBeats  the rest after a line a throw needs
//   introBeats   nothing before this many beats
//   alternate    the throws a run of line ends takes turns with
//   lush         long throws: the send stays open a bar and the repeats ring past the rest
//   plateia      how many refrões the floor is handed
//   band         band-lane moves from the song's moments: Subida/Queda/Repete into a section,
//                Rádio into the first voice, Jato, Phaser or Horizonte over the band alone
//   radio        Rádio from the intro into the first voice
//   layered      lanes may sound together (a filter under an echo)
//   atOnce       the most moves sounding at one time
//   beds         the remix beds the level may use
//   fillBeats    after this many quiet beats a bed comes in (0: right away)
//   fillMax      how many beds may fill a record
//   repeteMax    how many Repetes a record takes (one bar into a section's "one"): the dancers lose
//                the record's own beat while it loops, so it has to stay a surprise
//   quedaMax     how many times a record loses its lows for a bar (Queda do grave)
//   reversoMax   how many lines a record's voice comes back on out of a reverse echo
//   horizonteMax how many stereo passages can be widened (only with decoded stereo evidence)
export const AUTO_LEVELS = Object.freeze({
  baixa: Object.freeze({label: "Baixa", description: "Até 4 por faixa, só na voz e um de cada vez. Eco nos respiros, um Ping-pong para variar a resposta e Salão quando a banda vai tocar sozinha.",
    budget: 4, minGapBeats: 1, introBeats: 32, alternate: ["eco", "pingpong"], lush: false, plateia: 0, band: 0, radio: false, layered: false,
    atOnce: 1, beds: [], fillBeats: 0, fillMax: 0, repeteMax: 0, quedaMax: 0, reversoMax: 0, horizonteMax: 0, acentoMax: 0, calorMax: 0, suspensaoMax: 0, focoMax: 0, oitavaMax: 0}),
  media: Object.freeze({label: "Média", description: "Até 14 efeitos principais por faixa, além dos apoios de Acento. O Salão pode acompanhar um verso inteiro. Eco e ping-pong respondem nos respiros. A banda pode ganhar um efeito nos trechos sem canto.",
    useReserve: true, verseRoom: true, budget: 12, minGapBeats: 1, introBeats: 16, alternate: ["eco", "pingpong"], lush: true, plateia: 0, band: 8, radio: true,
    layered: true, atOnce: 2, beds: ["jato", "varredura", "phaser"], fillBeats: 48, fillMax: 2, repeteMax: 0, quedaMax: 1, reversoMax: 0, horizonteMax: 1, acentoMax: 2, calorMax: 0, suspensaoMax: 1, focoMax: 1, oitavaMax: 0}),
  alta: Object.freeze({label: "Alta", description: "Até 20 efeitos principais por faixa, além dos apoios de Acento. O Salão pode acompanhar um verso inteiro. Os ecos respondem à voz nos respiros. A banda pode ganhar Repete e filtros fora do canto e do refrão. Solos longos podem ter uma segunda resposta.",
    soloReply: true, useReserve: true, verseRoom: true, budget: 16, minGapBeats: 1, introBeats: 16, alternate: ["eco", "pingpong", "dub"], lush: true, plateia: 0, band: 12, radio: true,
    layered: true, atOnce: 3, beds: ["varredura", "jato", "phaser", "tremolo"], fillBeats: 24, fillMax: 4, repeteMax: 2,
    quedaMax: 3, reversoMax: 2, horizonteMax: 1, acentoMax: 3, calorMax: 1, suspensaoMax: 2, focoMax: 1, oitavaMax: 1}),
})
export const AUTO_LEVEL_ORDER = ["baixa", "media", "alta"]
export const DEFAULT_AUTO_LEVEL = "media"
// The breather washes the record's last seconds in echo (engine RAMP.breatherMaxTailS, server @breather_lead_ms).
const BREATHER_TAIL_MS = 4_000

function beatMs(bpm) {
  return 60_000 / bpm
}

// A line the voice step located: where the singer stops and how long the rest is.
export function located(span) {
  return span.voiceEndMs != null && span.gapMs != null
}

// Line ends whose rest holds at least one repeat: faint marks on the wave. `auto`
// marks the ones Auto may take at this level (autoEligible), so with Auto on the DJ
// sees where it can act; which of them it takes is the roteiro's choice.
export function suggestions(lines, bpm, durationMs = Infinity, level = DEFAULT_AUTO_LEVEL) {
  if (!(bpm > 0)) return []
  const rules = typeof level === "string" ? AUTO_LEVELS[level] ?? AUTO_LEVELS[DEFAULT_AUTO_LEVEL] : level
  const beat = beatMs(bpm)
  const reply = span => rules.alternate.length > 0 || (!rules.off?.has("salao") && span.gapMs >= ROOM_MIN_GAP_MS)
  return lineSpans(lines, durationMs).filter(span => located(span) && span.gapMs >= beat)
    .map(span => ({atMs: span.voiceEndMs, beats: Math.round((span.gapMs / beat) * 10) / 10,
      auto: reply(span) && autoEligible(span, beat, rules)}))
}

export function autoEligible(span, beat, rules, restBeat = beat) {
  return located(span) && span.gapMs >= rules.minGapBeats * restBeat && span.voiceEndMs >= rules.introBeats * beat
}

// On a breather boundary, the classic: echo on the voice of the end. The song's last
// sung line gets Eco voz, armed 2-8 beats ahead — unless the voice reaches into the
// record's last seconds, where the breather's own echo already catches it.
// Without a positionMs it answers for the whole record: where the finale is, whenever.
export function finaleSpot({lines, bpm, positionMs = null, durationMs}) {
  if (!(bpm > 0) || !(durationMs > 0)) return null
  const beat = beatMs(bpm)
  const span = lineSpans(lines, durationMs).at(-1)
  if (span?.voiceEndMs == null || span.gapMs == null || span.gapMs < beat || span.voiceEndMs >= durationMs - BREATHER_TAIL_MS) return null
  // A long throw: the voice of the end gives back the words its rest holds, as the engine catches them.
  const {startMs} = sizeSpot({kind: "eco", anchor: "voz", startMs: Math.max(span.fromMs, span.voiceEndMs - beat), endMs: span.voiceEndMs,
    lineFromMs: span.fromMs, located: true, gapMs: span.gapMs, lush: true}, {bpm, durationMs})
  if (positionMs != null &&
    (startMs < positionMs + AUTO.leadBeats * beat || startMs > positionMs + AUTO.reachBeats * beat)) return null
  return {index: span.index, line: span.line, fromMs: startMs, landMs: span.voiceEndMs}
}

// A scheduled send can spend several beats capturing in silence. The
// return has to exist AND its gate has to open before the audience hears it.
export function audibleStart({plan, planned, startMs, rest}) {
  const open = plan?.softEntry?.fromMs ?? rest?.fromMs ?? planned?.rest?.fromMs ?? startMs
  const returned = plan?.repeats?.[0]?.atMs ?? plan?.captureEndMs ?? startMs + (plan?.preDelayMs ?? 0)
  return Math.max(open, returned)
}

// The jog counts down to the return. A silent pickup cannot displace a
// sounding layer, even if the record has wrapped underneath both effects.
export function ringReading(live, positionMs, audioPositionMs) {
  let waiting = null
  for (let i = live.length - 1; i >= 0; i--) {
    const fx = live[i]
    const start = audibleStart(fx)
    const at = audioPositionMs?.(fx.kind) ?? positionMs
    if (fx.state === "on" && at >= start) {
      const span = fx.plan.tailEndMs - start
      const left = span > 0 ? (fx.plan.tailEndMs - at) / span : 0
      return {mode: "tail", kind: fx.kind, left: Math.min(1, Math.max(0, left))}
    }
    const beats = (start - at) / fx.plan.beatMs
    if (beats <= COUNT_BEATS && (!waiting || beats < waiting.beats)) waiting = {kind: fx.kind, beats}
  }
  if (!waiting) return {mode: "idle"}
  return {mode: "count", kind: waiting.kind, beatsLeft: Math.max(0, Math.ceil(waiting.beats))}
}

// Where the send stands at `ms`: up over the attack, held, then the engine's equal-power fall.
function sendAt(fx, ms) {
  const {attackMs, fadeFromMs} = fx.plan
  if (ms < fx.startMs || ms > fx.endMs) return 0
  if (ms < fx.startMs + attackMs) return (ms - fx.startMs) / attackMs
  if (ms < fadeFromMs) return 1
  return Math.cos((ms - fadeFromMs) / Math.max(1, fx.endMs - fadeFromMs) * Math.PI / 2)
}

// The record WITH the effect, on the wave's own bins (entry = {peaks, bps}): dry plus
// what the send returns, summed by energy. Eco: the block, delayed a beat per repeat
// at that repeat's level (ducked under the voice). Salão: the block poured into a room
// that falls 60 dB over rt60 after its pre-delay. Rádio: the AM band the engine
// measured, brought back up by its makeup. Drawn over the original, it shows what
// the effect adds and where, from the same plan the engine schedules.
export function effectedTrace(fx, entry) {
  const peaks = entry?.peaks, bps = entry?.bps
  if (!peaks?.length || !(bps > 0) || !fx?.plan) return null
  const bin = ms => Math.floor(ms / 1000 * bps)
  const from = Math.max(0, bin(fx.startMs)), to = Math.min(bin(fx.plan.tailEndMs), peaks.length - 1)
  if (to <= from) return null
  const dry = i => peaks[i] || 0
  const values = []
  // The filter beds change colour, not level: the wave is the record's own.
  if (fx.kind === "varredura" || fx.kind === "jato" || fx.kind === "phaser" || fx.kind === "horizonte" || fx.kind === "acento" || fx.kind === "calor" || fx.kind === "suspensao" || fx.kind === "foco" || fx.kind === "oitava") return null
  if (fx.kind === "tremolo") {
    // The level breathes: whole on each eighth, plan.depth down half way to the next.
    const {fromMs, stepMs, depth} = fx.plan
    for (let i = from; i <= to; i++) {
      const ms = i / bps * 1000, on = ms >= fromMs && ms < fx.endMs
      values.push(dry(i) * (on ? 1 - depth * (1 - Math.cos(2 * Math.PI * (ms - fromMs) / stepMs)) / 2 : 1))
    }
  } else if (fx.kind === "queda") {
    // What is left of the record without its lows, as the engine measured it.
    const band = fx.plan.bandPeaks
    if (!band?.length) return null
    for (let i = from; i <= to; i++) values.push(band[i - from] == null || i >= bin(fx.endMs) ? dry(i) : Math.min(band[i - from], dry(i)))
  } else if (fx.kind === "reverso") {
    // The swell the engine made from the record, on top of the rest it rises out of.
    const swell = fx.plan.swellPeaks
    if (!swell?.length) return null
    for (let i = from; i <= to; i++) values.push(Math.min(1, Math.hypot(dry(i), swell[i - from] ?? 0)))
  } else if (fx.kind === "repete") {
    // A filtered answer keeps the source underneath the delayed slice.
    const sliceBins = Math.max(1, Math.round(fx.plan.sliceMs / 1000 * bps)), caught = bin(fx.startMs)
    const repeatsFrom = bin(fx.plan.captureEndMs)
    for (let i = from; i <= to; i++) {
      if (i < repeatsFrom || (fx.plan.answerGain && i >= bin(fx.endMs))) { values.push(dry(i)); continue }
      const copy = dry(caught + (i - repeatsFrom) % sliceBins)
      values.push(fx.plan.answerGain ? Math.min(1, Math.hypot(dry(i), copy * fx.plan.answerGain)) : copy)
    }
  } else if (fx.kind === "radio") {
    const band = fx.plan.bandPeaks
    if (!band?.length) return null
    const gain = 10 ** ((fx.plan.makeupDb ?? 0) / 20)
    for (let i = from; i <= to; i++) values.push(band[i - from] == null ? dry(i) : Math.min(1, band[i - from] * gain))
  } else if (fx.kind === "plateia" || fx.kind === "subida") {
    // Both take a measured band out of the record: the voice band dipped by the plateia,
    // the lows the climbing high-pass removes (more of them as it climbs).
    const band = fx.plan.bandPeaks
    if (!band?.length) return null
    const kept = 10 ** ((fx.plan.dipDb ?? 0) / 20)
    const endBin = bin(fx.endMs)
    for (let i = from; i <= to; i++) {
      const b = band[i - from]
      if (b == null || i > endBin) values.push(dry(i))
      else if (fx.kind === "plateia") values.push(Math.sqrt(Math.max(0, dry(i) ** 2 - (1 - kept ** 2) * b ** 2)))
      else {
        const climbed = (i - from) / Math.max(1, endBin - from)
        values.push(dry(i) + (Math.min(b, dry(i)) - dry(i)) * climbed)
      }
    }
  } else {
    const sent = i => sendAt(fx, i / bps * 1000) * dry(i)
    const ret = fx.plan.returnLevel ?? 1
    // Salão: a leaky energy integrator; a2 is one bin's share of a 60 dB fall over rt60.
    const a2 = fx.kind === "salao" ? 10 ** (-6 / ((fx.plan.rt60Ms / 1000) * bps)) : 0
    const pre = Math.round((fx.plan.preDelayMs ?? 0) / 1000 * bps)
    // The salão's return drops when the voice comes back (the echo's duck is in its repeat levels).
    const duckBin = fx.kind === "salao" && fx.plan.duckAtMs != null ? bin(fx.plan.duckAtMs) : Infinity
    let room = 0
    for (let i = from; i <= to; i++) {
      let wet = 0
      if (fx.kind === "eco" || fx.kind === "pingpong" || fx.kind === "dub") {
        for (const repeat of fx.plan.repeats) {
          const k = Math.round((repeat.atMs - fx.startMs) / 1000 * bps)
          wet += repeat.level * ret * sent(i - k)
        }
      } else {
        room = room * a2 + sent(i - pre) ** 2 * (1 - a2)
        wet = ret * (i >= duckBin ? fx.plan.duckLevel : 1) * Math.sqrt(room)
      }
      values.push(Math.min(1, Math.hypot(dry(i), wet)))
    }
  }
  return {fromMs: from / bps * 1000, binMs: 1000 / bps, values: values.map(v => Math.round(v * 1000) / 1000)}
}

// Shapes in recording milliseconds; drawWave maps them onto the moving lane.
// Heights and tops are fractions of the wave's height. With the playhead's
// position, a sounding echo's repeats light up as they are reached: outlined
// ahead, filled once heard.
export function throwShapes(live, accent, positionMs = null, entry = null) {
  const shapes = []
  for (const fx of live) {
    const armed = fx.state === "armed"
    const colour = armed ? AMBER : accent
    const trace = effectedTrace(fx, entry)
    // Armed, the trace is a promise (dashed amber); sounding, it is what the room hears.
    if (trace) shapes.push({role: "effected", ...trace, colour: armed ? AMBER : "#eef0f5", dashed: armed})
    // A throw's send eases out like a knob from fadeFromMs; the radio's band has its own shutters.
    shapes.push({role: "word", fromMs: fx.startMs, toMs: fx.endMs, fadeFromMs: fx.plan.fadeFromMs ?? null, colour,
      alpha: armed ? 0.16 : 0.34, top: 0, bottom: 1})
    if (fx.kind === "eco" || fx.kind === "pingpong" || fx.kind === "dub") {
      for (const repeat of fx.plan.repeats) {
        const height = 0.2 + 0.7 * repeat.level
        const ahead = armed || (positionMs != null && repeat.atMs > positionMs)
        shapes.push({role: "repeat", fromMs: repeat.atMs, toMs: repeat.endMs, colour, outline: ahead, dashed: armed,
          alpha: armed ? 0.45 : 0.12 + 0.4 * repeat.level, height, top: (1 - height) / 2, bottom: (1 + height) / 2})
      }
      if (fx.plan.duckAtMs != null && fx.plan.duckAtMs < fx.plan.tailEndMs) {
        shapes.push({role: "duck", atMs: fx.plan.duckAtMs, colour: "#eef0f5"})
      }
    } else if (fx.kind === "salao") {
      // The room is a layer over the wave, not more wave: ink, not the deck colour.
      shapes.push({role: "room", fromMs: fx.endMs, toMs: fx.plan.tailEndMs, colour: armed ? AMBER : "#eef0f5",
        outline: armed, top: 0, bottom: 0.5})
    } else if (fx.kind === "radio") {
      shapes.push({role: "shutter", fromMs: fx.startMs, closedMs: fx.plan.closeEndMs, toMs: fx.endMs, colour, armed})
      shapes.push({role: "open", atMs: fx.endMs, colour: AMBER})
    } else if (fx.kind === "acento") {
      for (const pulse of fx.plan.accents) shapes.push({role: "open", atMs: pulse.attackMs, colour: AMBER})
    } else if (["subida", "jato", "varredura", "repete", "queda", "phaser", "tremolo", "reverso", "horizonte", "calor", "suspensao", "foco", "oitava"].includes(fx.kind)) {
      // A band block lands on a downbeat: the line where the record comes back whole. The
      // reverse echo lands on its word.
      shapes.push({role: "open", atMs: fx.endMs, colour: AMBER})
    }
  }
  return shapes
}
