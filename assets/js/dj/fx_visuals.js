// What the booth draws for the one-click effects, and the copilot's rules.
// Everything here is computed from the engine's own plan (one_click_fx.js
// planFor): the screen shows where each repeat will sound and how loud, when
// the voice returns and ducks it, how long the room rings, when the radio
// opens — never a decoration on top of the sound.

import {lineSpans} from "./lyrics_lane.js"

const AMBER = "#ffb020"
const COUNT_BEATS = 4
const AUTO = Object.freeze({leadBeats: 2, reachBeats: 8, roomMinGapMs: 1500})

// How eager Auto is, in one table (the copilot's weights). Measured on the DJ's library
// (576 transcribed records): the share of records with at least one spot is about 45%
// at Baixa, 65% at Média and 85% at Alta, with 1.5 / 3 / 6.7 spots per record.
//   budget       throws per load
//   minGapBeats  the rest after a line the throw needs
//   introBeats   nothing before this many beats
//   spacing      lines skipped after a throw (0: the next line may take one too)
//   alternate    the kinds a run of plain throws rotates through
export const AUTO_LEVELS = Object.freeze({
  baixa: Object.freeze({label: "Baixa", budget: 2, minGapBeats: 2, introBeats: 32, spacing: 2, alternate: ["eco"]}),
  media: Object.freeze({label: "Média", budget: 4, minGapBeats: 1.5, introBeats: 32, spacing: 1, alternate: ["eco"]}),
  alta: Object.freeze({label: "Alta", budget: 10, minGapBeats: 1, introBeats: 16, spacing: 0, alternate: ["eco", "pingpong"]}),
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
function located(span) {
  return span.voiceEndMs != null && span.gapMs != null
}

// Line ends whose rest holds at least one repeat: faint marks on the wave. `auto`
// marks the ones Auto may take (its static rules: a rest of two beats or more,
// past the first 16 bars), so with Auto on the DJ sees where it can act.
export function suggestions(lines, bpm, durationMs = Infinity, level = DEFAULT_AUTO_LEVEL) {
  if (!(bpm > 0)) return []
  const beat = beatMs(bpm)
  return lineSpans(lines, durationMs).filter(span => located(span) && span.gapMs >= beat)
    .map(span => ({atMs: span.voiceEndMs, beats: Math.round((span.gapMs / beat) * 10) / 10,
      auto: autoEligible(span, beat, levelOf(level))}))
}

function autoEligible(span, beat, rules) {
  return located(span) && span.gapMs >= rules.minGapBeats * beat && span.voiceEndMs >= rules.introBeats * beat
}

// The next line the automatic copilot arms, or null. Salão rules from the studies:
// three per song, never on neighbouring lines, only rests of two beats or more,
// nothing during the first 16 bars, armed 2-8 beats ahead so the count is readable.
export function nextAutoSpot({lines, bpm, positionMs, used, lastIndex, durationMs = Infinity, level = DEFAULT_AUTO_LEVEL}) {
  const rules = levelOf(level)
  if (!(bpm > 0) || used >= rules.budget) return null
  const beat = beatMs(bpm)
  const spans = lineSpans(lines, durationMs)
  const lastSung = spans.findLastIndex(located)
  for (const span of spans) {
    const {index, line, fromMs, voiceEndMs, gapMs} = span
    if (!autoEligible(span, beat, rules)) continue
    // Never a line already passed, nor one within the level's spacing of the last throw.
    if (index <= lastIndex + (lastIndex >= 0 ? rules.spacing : 0)) continue
    const startMs = Math.max(fromMs, voiceEndMs - beat / 2)
    if (startMs < positionMs + AUTO.leadBeats * beat) continue
    if (startMs > positionMs + AUTO.reachBeats * beat) return null
    const kind = index === lastSung && gapMs >= AUTO.roomMinGapMs ? "salao"
      : rules.alternate[used % rules.alternate.length]
    return {index, kind, line}
  }
  return null
}

// On a breather boundary, the classic: echo on the voice of the end. The song's last
// sung line gets Eco voz, armed 2-8 beats ahead — unless the voice reaches into the
// record's last seconds, where the breather's own echo already catches it.
export function finaleSpot({lines, bpm, positionMs, durationMs}) {
  if (!(bpm > 0) || !(durationMs > 0)) return null
  const beat = beatMs(bpm)
  const span = lineSpans(lines, durationMs).findLast(s => s.voiceEndMs != null)
  if (!span || span.voiceEndMs >= durationMs - BREATHER_TAIL_MS) return null
  const startMs = Math.max(span.fromMs, span.voiceEndMs - beat / 2)
  if (startMs < positionMs + AUTO.leadBeats * beat || startMs > positionMs + AUTO.reachBeats * beat) return null
  return {index: span.index, line: span.line}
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
