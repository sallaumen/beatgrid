// What the booth draws for the one-click effects, and the copilot's rules.
// Everything here is computed from the engine's own plan (one_click_fx.js
// planFor): the screen shows where each repeat will sound and how loud, when
// the voice returns and ducks it, how long the room rings, when the radio
// opens — never a decoration on top of the sound.

import {lineSpans} from "./lyrics_lane.js"

const AMBER = "#ffb020"
const COUNT_BEATS = 4
const AUTO = Object.freeze({budget: 3, introBeats: 32, minGapBeats: 2, leadBeats: 2, reachBeats: 8, roomMinGapMs: 1500})
// The breather washes the record's last seconds in echo (engine RAMP.breatherMaxTailS, server @breather_lead_ms).
const BREATHER_TAIL_MS = 4_000

function beatMs(bpm) {
  return 60_000 / bpm
}

// A line the voice step located: where the singer stops and how long the rest is.
function located(span) {
  return span.voiceEndMs != null && span.gapMs != null
}

// Line ends whose rest holds at least one repeat: faint marks on the wave.
export function suggestions(lines, bpm, durationMs = Infinity) {
  if (!(bpm > 0)) return []
  const beat = beatMs(bpm)
  return lineSpans(lines, durationMs).filter(span => located(span) && span.gapMs >= beat)
    .map(span => ({atMs: span.voiceEndMs, beats: Math.round((span.gapMs / beat) * 10) / 10}))
}

// The next line the automatic copilot arms, or null. Salão rules from the studies:
// three per song, never on neighbouring lines, only rests of two beats or more,
// nothing during the first 16 bars, armed 2-8 beats ahead so the count is readable.
export function nextAutoSpot({lines, bpm, positionMs, used, lastIndex, durationMs = Infinity}) {
  if (!(bpm > 0) || used >= AUTO.budget) return null
  const beat = beatMs(bpm)
  const spans = lineSpans(lines, durationMs)
  const lastSung = spans.findLastIndex(located)
  for (const span of spans) {
    const {index, line, fromMs, voiceEndMs, gapMs} = span
    if (!located(span) || gapMs < AUTO.minGapBeats * beat) continue
    // Never a line already passed, nor the neighbour of the last throw (there is none yet at -1).
    if (voiceEndMs < AUTO.introBeats * beat || index <= lastIndex + (lastIndex >= 0 ? 1 : 0)) continue
    const startMs = Math.max(fromMs, voiceEndMs - beat / 2)
    if (startMs < positionMs + AUTO.leadBeats * beat) continue
    if (startMs > positionMs + AUTO.reachBeats * beat) return null
    const kind = index === lastSung && gapMs >= AUTO.roomMinGapMs ? "salao" : "eco"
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

// Shapes in recording milliseconds; drawWave maps them onto the moving lane.
// Heights and tops are fractions of the wave's height. With the playhead's
// position, a sounding echo's repeats light up as they are reached: outlined
// ahead, filled once heard.
export function throwShapes(live, accent, positionMs = null) {
  const shapes = []
  for (const fx of live) {
    const armed = fx.state === "armed"
    const colour = armed ? AMBER : accent
    // A throw's send eases out like a knob from fadeFromMs; the radio's band has its own shutters.
    shapes.push({role: "word", fromMs: fx.startMs, toMs: fx.endMs, fadeFromMs: fx.plan.fadeFromMs ?? null, colour,
      alpha: armed ? 0.16 : 0.34, top: 0, bottom: 1})
    if (fx.kind === "eco") {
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
    } else {
      shapes.push({role: "shutter", fromMs: fx.startMs, closedMs: fx.plan.closeEndMs, toMs: fx.endMs, colour, armed})
      shapes.push({role: "open", atMs: fx.endMs, colour: AMBER})
    }
  }
  return shapes
}
