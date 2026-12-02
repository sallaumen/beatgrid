// The roteiro: the whole record's effect plan, worked out at load so the booth can
// show what is coming (the wave names each move ahead of the needle) and Auto can
// play it. Two layers, like a guitarist's pedals:
//   voz    Eco voz / Ping-pong / Salão on a line's end, Plateia on the refrão
//   banda  Subida into a section's first beat, Rádio until the first voice enters
// How much of it there is comes from the sensitivity (fx_visuals.js AUTO_LEVELS); at
// Alta the band layer may sound over a voice throw.

import {AUTO_LEVELS, DEFAULT_AUTO_LEVEL, autoEligible, located} from "./fx_visuals.js"
import {lineSpans} from "./lyrics_lane.js"
import {isSectionCue} from "./section_cue.js"

export const LAYER = Object.freeze({eco: "voz", salao: "voz", pingpong: "voz", plateia: "voz", subida: "banda", radio: "banda"})
export const NAMES = Object.freeze({eco: "Eco voz", salao: "Salão", pingpong: "Ping-pong", plateia: "Plateia", subida: "Subida", radio: "Rádio"})

const ROOM_MIN_GAP_MS = 1_500 // Salão needs this rest (one_click_fx.js ROOM.minGapMs)
const SUBIDA_BEATS = 4 // the climb's block (one_click_fx.js SUBIDA.beats)
const RADIO_BEATS = 8 // the radio's run into the first voice
const CLEAR_BEATS = 4 // without layering, a band move keeps this far from a voice throw

const key = label => (label || "").toLowerCase().replace(/[^\p{L}\p{N} ]/gu, "").trim()

// Events: {id, layer, kind, fromMs, landMs, label, line?}, sorted by where they land.
// fromMs is where the move starts sounding (a climb, the radio), landMs the hit.
export function planRoteiro({lines = [], markers = [], bpm, durationMs = Infinity, level = DEFAULT_AUTO_LEVEL}) {
  if (!(bpm > 0)) return []
  const rules = AUTO_LEVELS[level] || AUTO_LEVELS[DEFAULT_AUTO_LEVEL]
  const beat = 60_000 / bpm
  const spans = lineSpans(lines, durationMs)
  const voice = voiceLayer(spans, beat, rules)
  const band = bandLayer(spans, markers, beat, rules, durationMs)
    .filter(move => rules.layered || voice.every(v => Math.abs(v.landMs - move.landMs) > CLEAR_BEATS * beat &&
      !(v.landMs > move.fromMs && v.landMs < move.landMs)))
  return [...voice, ...band].sort((a, b) => a.landMs - b.landMs)
}

function voiceLayer(spans, beat, rules) {
  const events = []
  const lastSung = spans.findLastIndex(located)
  // The refrão: the first line the song sings again, past the intro, once.
  let chorus = null
  if (rules.chorus) {
    const counts = new Map()
    for (const span of spans) counts.set(key(span.line.label), (counts.get(key(span.line.label)) || 0) + 1)
    chorus = spans.find(span => span.fromMs >= rules.introBeats * beat && counts.get(key(span.line.label)) > 1)
  }
  let last = -1, plain = 0
  for (const span of spans) {
    if (events.length >= rules.budget) break
    if (chorus && span.index === chorus.index) {
      events.push(event("plateia", span.fromMs - beat / 8, span.fromMs, span))
      last = span.index
      continue
    }
    if (!autoEligible(span, beat, rules)) continue
    if (last >= 0 && span.index <= last + rules.spacing) continue
    const kind = span.index === lastSung && span.gapMs >= ROOM_MIN_GAP_MS ? "salao"
      : rules.alternate[plain++ % rules.alternate.length]
    const landMs = span.voiceEndMs
    events.push(event(kind, Math.max(span.fromMs, landMs - beat / 2), landMs, span))
    last = span.index
  }
  return events
}

function bandLayer(spans, markers, beat, rules, durationMs) {
  if (rules.band === 0) return []
  const moves = []
  const first = spans.find(located) || spans[0]
  // Rádio from the intro into the first voice, when the intro leaves room for it.
  if (rules.layered && first && first.fromMs >= (RADIO_BEATS + 4) * beat) {
    moves.push({id: `radio@${Math.round(first.fromMs)}`, layer: "banda", kind: "radio",
      fromMs: first.fromMs - RADIO_BEATS * beat, landMs: first.fromMs, label: first.line.label})
  }
  const sections = markers.filter(m => isSectionCue(m, durationMs) && m.ms >= rules.introBeats * beat)
    .map(m => m.ms).sort((a, b) => a - b)
  for (const ms of sections) {
    if (moves.length >= rules.band) break
    if (moves.some(m => Math.abs(m.landMs - ms) < 16 * beat)) continue
    moves.push({id: `subida@${Math.round(ms)}`, layer: "banda", kind: "subida",
      fromMs: ms - SUBIDA_BEATS * beat, landMs: ms, label: null})
  }
  return moves.slice(0, rules.band)
}

function event(kind, fromMs, landMs, span) {
  return {id: `${kind}@${span.index}`, layer: LAYER[kind], kind, fromMs, landMs, label: span.line.label, line: span.line}
}

// The pauta: the stretch of the roteiro around the needle, as the deck's lane shows it.
// x0/x1 are 0-1 across the window (2 beats behind, 16 ahead); a voice move sits at its
// word, a band move runs from its start to its hit. States, in the order a move lives:
//   later → next (the coming one, with its count) → armed → on → past; skipped by the DJ.
// Effects a hand armed outside the roteiro show too, marked `hand`.
export const PAUTA = Object.freeze({behind: 2, ahead: 16})

export function pautaItems({plan = [], done = new Set(), skipped = new Set(), live = {}, positionMs, bpm}) {
  if (!(bpm > 0)) return {items: [], playhead: 0}
  const beat = 60_000 / bpm
  const from = positionMs - PAUTA.behind * beat, to = positionMs + PAUTA.ahead * beat, span = to - from
  const x = ms => (ms - from) / span
  const claimed = new Set()
  let next = true
  const items = []
  for (const move of plan) {
    const startMs = move.layer === "banda" ? move.fromMs : move.landMs
    const sounding = live[move.kind] && Math.abs(live[move.kind].startMs - move.fromMs) < 1_000 ? live[move.kind] : null
    if (sounding) claimed.add(move.kind)
    if (move.landMs < from || startMs > to) {
      if (move.landMs >= positionMs && !skipped.has(move.id) && !done.has(move.id)) next = false
      continue
    }
    let state
    if (skipped.has(move.id)) state = "skipped"
    else if (sounding) state = sounding.state === "on" ? "on" : "armed"
    else if (move.landMs < positionMs || done.has(move.id)) state = "past"
    else if (next) state = "next"
    else state = "later"
    if (state === "next") next = false
    items.push({id: move.id, kind: move.kind, name: NAMES[move.kind], layer: move.layer, label: move.label,
      x0: x(startMs), x1: x(move.landMs), state, beatsLeft: Math.max(0, Math.round((move.landMs - positionMs) / beat))})
  }
  for (const [kind, fx] of Object.entries(live)) {
    if (claimed.has(kind) || !(fx.endMs >= from) || fx.startMs > to) continue
    items.push({id: `mao:${kind}`, kind, name: NAMES[kind], layer: LAYER[kind], label: fx.label || null, hand: true,
      x0: x(fx.startMs), x1: x(Math.max(fx.endMs, fx.startMs)), state: fx.state === "on" ? "on" : "armed",
      beatsLeft: Math.max(0, Math.round((fx.startMs - positionMs) / beat))})
  }
  return {items, playhead: PAUTA.behind / (PAUTA.behind + PAUTA.ahead)}
}
