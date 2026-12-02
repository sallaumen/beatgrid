// What the booth draws for the one-click effects, and the copilot's rules.
// Everything here is computed from the engine's own plan (one_click_fx.js
// planFor): the screen shows where each repeat will sound and how loud, when
// the voice returns and ducks it, how long the room rings, when the radio
// opens — never a decoration on top of the sound.

import {lineSpans} from "./lyrics_lane.js"

const AMBER = "#ffb020"
const COUNT_BEATS = 4
const AUTO = Object.freeze({leadBeats: 2, reachBeats: 8})

// How eager Auto is, in one table (the copilot's weights). The roteiro spreads each
// level's budget over the whole song (fx_roteiro.js); test/js/support/roteiro_stats.mjs
// measures what a level does to a library. On the DJ's 596 transcribed records (73 of
// them instrumentals with stray lines): a move on 83% / 88% / 89% of them, a median of
// 2 / 4 / 9 moves, the last one at 73% / 82% / 86% of the song.
//   description  what the level does, as the booth explains it to the DJ
//   budget       moves per load, both layers together
//   minGapBeats  the rest after a line a throw needs
//   introBeats   nothing before this many beats
//   alternate    the kinds a run of plain throws rotates through
//   plateia      how many refrões the floor is handed
//   band         band-layer moves per record: Subida into a section, Rádio into the first voice
//   radio        Rádio from the intro into the first voice
//   layered      the band layer may sound over a voice throw (filter and echo at once)
export const AUTO_LEVELS = Object.freeze({
  baixa: Object.freeze({label: "Baixa", description: "Até 2 por faixa, só na voz: eco nos maiores respiros, salão quando a banda vai tocar sozinha.",
    budget: 2, minGapBeats: 1, introBeats: 32, alternate: ["eco"], plateia: 0, band: 0, radio: false, layered: false}),
  media: Object.freeze({label: "Média", description: "Até 4, espalhados pela faixa, um de cada vez: eco e salão nos respiros, plateia num refrão que já passou, uma subida na volta da voz.",
    budget: 4, minGapBeats: 1, introBeats: 32, alternate: ["eco"], plateia: 1, band: 1, radio: false, layered: false}),
  alta: Object.freeze({label: "Alta", description: "Até 10: eco e ping-pong se revezam, plateia em dois refrões, rádio na introdução e subidas nas viradas. A banda pode soar junto com um efeito de voz.",
    budget: 10, minGapBeats: 1, introBeats: 16, alternate: ["eco", "pingpong"], plateia: 2, band: 3, radio: true, layered: true}),
})
export const AUTO_LEVEL_ORDER = ["baixa", "media", "alta"]
export const DEFAULT_AUTO_LEVEL = "media"
const levelOf = name => AUTO_LEVELS[name] || AUTO_LEVELS[DEFAULT_AUTO_LEVEL]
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
  const beat = beatMs(bpm)
  return lineSpans(lines, durationMs).filter(span => located(span) && span.gapMs >= beat)
    .map(span => ({atMs: span.voiceEndMs, beats: Math.round((span.gapMs / beat) * 10) / 10,
      auto: autoEligible(span, beat, levelOf(level))}))
}

export function autoEligible(span, beat, rules) {
  return located(span) && span.gapMs >= rules.minGapBeats * beat && span.voiceEndMs >= rules.introBeats * beat
}

// On a breather boundary, the classic: echo on the voice of the end. The song's last
// sung line gets Eco voz, armed 2-8 beats ahead — unless the voice reaches into the
// record's last seconds, where the breather's own echo already catches it.
// Without a positionMs it answers for the whole record: where the finale is, whenever.
export function finaleSpot({lines, bpm, positionMs = null, durationMs}) {
  if (!(bpm > 0) || !(durationMs > 0)) return null
  const beat = beatMs(bpm)
  const span = lineSpans(lines, durationMs).findLast(s => s.voiceEndMs != null)
  if (!span || span.voiceEndMs >= durationMs - BREATHER_TAIL_MS) return null
  const startMs = Math.max(span.fromMs, span.voiceEndMs - beat / 2)
  if (positionMs != null &&
    (startMs < positionMs + AUTO.leadBeats * beat || startMs > positionMs + AUTO.reachBeats * beat)) return null
  return {index: span.index, line: span.line, fromMs: startMs, landMs: span.voiceEndMs}
}

// What the jog ring shows: the last four beats before a spot, then the tail draining.
export function ringReading(live, positionMs) {
  const sounding = live.filter(fx => fx.state === "on").at(-1)
  // The engine reports "on" when it schedules, a little before the word: the hit is the word.
  if (sounding && positionMs < sounding.startMs) return {mode: "count", kind: sounding.kind, beatsLeft: 0}
  if (sounding) {
    const span = sounding.plan.tailEndMs - sounding.startMs
    const left = span > 0 ? (sounding.plan.tailEndMs - positionMs) / span : 0
    return {mode: "tail", kind: sounding.kind, left: Math.min(1, Math.max(0, left))}
  }
  const waiting = live.filter(fx => fx.state === "armed")
    .map(fx => ({fx, beats: (fx.startMs - positionMs) / fx.plan.beatMs}))
    .sort((a, b) => a.beats - b.beats)[0]
  if (!waiting || waiting.beats > COUNT_BEATS) return {mode: "idle"}
  return {mode: "count", kind: waiting.fx.kind, beatsLeft: Math.max(0, Math.ceil(waiting.beats))}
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
  if (fx.kind === "radio") {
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
      if (fx.kind === "eco" || fx.kind === "pingpong") {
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
    if (fx.kind === "eco" || fx.kind === "pingpong") {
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
    } else if (fx.kind === "subida") {
      // The climb lands on a downbeat: the line where everything comes back in.
      shapes.push({role: "open", atMs: fx.endMs, colour: AMBER})
    }
  }
  return shapes
}
