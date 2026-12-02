// The roteiro: the whole record's effect plan, worked out at load so the booth can
// show what is coming (the wave names each move ahead of the needle) and Auto can
// play it. Two layers, like a guitarist's pedals:
//   voz    Eco voz / Ping-pong on a line's end, Salão on the line before the band plays
//          alone (and on the last one), Plateia on a refrão the floor already heard
//   banda  Subida into a section's first sung beat, Rádio until the first voice enters
// Sections come from the lyrics (sections below). The sensitivity (fx_visuals.js
// AUTO_LEVELS) says how many moves; they are spread over the song (choose below), never
// two on a layer while one still rings, and only Alta lets the band layer sound over a
// voice throw.

import {AUTO_LEVELS, DEFAULT_AUTO_LEVEL, autoEligible, located} from "./fx_visuals.js"
import {lineSpans} from "./lyrics_lane.js"
import {planFor, recommendedBeats, sizeSpot} from "./one_click_fx.js"
import {isSectionCue} from "./section_cue.js"

export const LAYER = Object.freeze({eco: "voz", salao: "voz", pingpong: "voz", plateia: "voz", subida: "banda", radio: "banda"})
export const NAMES = Object.freeze({eco: "Eco voz", salao: "Salão", pingpong: "Ping-pong", plateia: "Plateia", subida: "Subida", radio: "Rádio"})

const ROOM_MIN_GAP_MS = 1_500 // shared with one_click_fx.js (ROOM.minGapMs): the rest Salão needs
const RADIO_BEATS = 8 // the radio's run into the first voice
const BREAK_BEATS = 8 // the voice away this long: the band plays alone
const ARM_BEATS = 2 // a move is armed at least this far ahead (fx_booth.js): its layer is free by then
const LAYERED_WORTH = 2 // at Alta, a move that can sound together with the other layer counts double
// What each kind of moment is worth when the budget chooses, in beats of rest (a throw
// is worth the rest it rings into, up to a phrase).
const WORTH = Object.freeze({rest: 8, returnClimb: 6, markedClimb: 5, radio: 4, refrainClimb: 3, plateia: 2})

// shared with one_click_fx.js (lineKey): two lines are the same when their words are
const key = label => (label || "").toLowerCase().replace(/[^\p{L}\p{N} ]/gu, "").trim()

// What Whisper writes over a passage with no singing: a label in brackets, a stray
// syllable, or one of its stock sign-offs. Not lyrics: never a refrão, never a section.
const STOCK_LINE = /^(?:m[uú]sica|instrumental|aplausos|am[eé]m|(?:a )?cidade no brasil)$/
const SIGN_OFF = /^(?:muito )?obrigad[oa](?:$| por assistir\b)|^tchau(?: tchau)*$/
const SUBTITLE_CREDIT = /\bamara ?org\b|^(?:legendas? (?:por|pela|pelo)|transcri[cç][aã]o e legendas?)\b/
const CHANNEL_PROMPT = /^(?:se inscrevam?|inscrevam?se)(?:$| (?:no|neste|nesse) (?:meu |nosso )?canal\b)/
export function filler(label) {
  const words = key(label)
  return words.length < 3 || /^\s*[[(♪*]/.test(label) ||
    STOCK_LINE.test(words) || SIGN_OFF.test(words) || SUBTITLE_CREDIT.test(words) || CHANNEL_PROMPT.test(words)
}

// Where the song turns, read from its lyrics: each sung line that opens a section.
//   afterBreak  the voice returns after the band played alone (BREAK_BEATS or more)
//   left        the line sung before it
//   refrain     the line opens a run of lines the song already sang: the floor knows it
//   repeats     how many times the song sings this line
export function sections(spans, beat) {
  const sung = spans.filter(span => !filler(span.line.label))
  const counts = new Map()
  for (const span of sung) counts.set(key(span.line.label), (counts.get(key(span.line.label)) || 0) + 1)
  const heard = new Set(), found = []
  let previous = null, inKnownRun = false
  for (const span of sung) {
    const words = key(span.line.label), known = heard.has(words)
    // The hole in the lyrics, not the voice step's gap_ms: over a sanfona solo that one
    // reads the lead as a voice coming back within a beat.
    const afterBreak = previous?.stopMs != null && span.fromMs - previous.stopMs >= BREAK_BEATS * beat
    const refrain = known && (!inKnownRun || afterBreak)
    if (afterBreak || refrain) found.push({span, left: previous, afterBreak, refrain, repeats: counts.get(words)})
    heard.add(words)
    inKnownRun = known
    previous = span
  }
  return found
}

// Events: {id, layer, kind, fromMs, landMs, tailMs, label, line?}, sorted by where they
// land. fromMs is where the move starts sounding (a climb, the radio), landMs the hit,
// tailMs where its sound is over (the engine's own plan for it). The id names the kind
// and its anchor, so the same move keeps it across levels and re-plans.
export function planRoteiro({lines = [], markers = [], bpm, durationMs = Infinity, level = DEFAULT_AUTO_LEVEL}) {
  if (!(bpm > 0)) return []
  const rules = AUTO_LEVELS[level] || AUTO_LEVELS[DEFAULT_AUTO_LEVEL]
  const beat = 60_000 / bpm
  const spans = lineSpans(lines, durationMs)
  const turns = sections(spans, beat)
  const moments = [...voiceMoments(spans, turns, bpm, rules, durationMs), ...bandMoments(spans, turns, markers, beat, rules, durationMs)]
  const chosen = choose(moments, rules, beat, durationMs).sort((a, b) => a.landMs - b.landMs)
  // A run of plain throws rotates through the level's kinds, in the order they sound.
  let plain = 0
  return chosen.map(({worth: _worth, throwAt, ...move}) => {
    if (throwAt == null || move.kind === "salao") return move
    const kind = rules.alternate[plain++ % rules.alternate.length]
    return {...move, kind, id: `${kind}@${throwAt}`}
  })
}

// Every line end a throw may ring into, and every refrão the floor may sing.
function voiceMoments(spans, turns, bpm, rules, durationMs) {
  const beat = 60_000 / bpm, introMs = rules.introBeats * beat
  const lastSung = spans.findLastIndex(located)
  const intoBreak = new Set(turns.filter(turn => turn.afterBreak).map(turn => turn.left.index))
  const moments = []
  for (const span of spans) {
    // The engine's own floor: a repeat needs a beat of rest whatever the level asks.
    if (!autoEligible(span, beat, rules) || span.gapMs < beat || filler(span.line.label)) continue
    // The voice leaves the band alone before a break and at the end: the throw worth most,
    // and the room's when the rest holds it.
    const leaves = span.index === lastSung || intoBreak.has(span.index)
    const kind = leaves && span.gapMs >= ROOM_MIN_GAP_MS ? "salao" : "eco"
    const fromMs = Math.max(span.fromMs, span.voiceEndMs - beat / 2), landMs = span.voiceEndMs
    const spot = {kind, startMs: fromMs, endMs: landMs, gapMs: span.gapMs, voiceAtMs: landMs + span.gapMs}
    moments.push({...event(kind, fromMs, landMs, span), throwAt: span.index,
      tailMs: planFor(sizeSpot(spot, {bpm, durationMs}), {bpm}).tailEndMs,
      worth: intoBreak.has(span.index) ? WORTH.rest : Math.min(span.gapMs / beat, WORTH.rest)})
  }
  if (rules.plateia > 0) {
    for (const {span, refrain, repeats} of turns) {
      if (!refrain || span.stopMs == null || span.fromMs < introMs) continue
      const fromMs = span.fromMs - beat / 8
      const spot = {kind: "plateia", startMs: fromMs, endMs: span.stopMs}
      // The more the song repeats the line, the surer it is the refrão.
      moments.push({...event("plateia", fromMs, span.fromMs, span), tailMs: planFor(spot, {bpm}).tailEndMs,
        worth: WORTH.plateia + Math.min(repeats, 4) / 4})
    }
  }
  return moments
}

// A climb into each section's first sung beat, and the radio from the intro into the first voice.
function bandMoments(spans, turns, markers, beat, rules, durationMs) {
  if (rules.band === 0) return []
  const introMs = rules.introBeats * beat
  const climbMs = recommendedBeats({kind: "subida"}, 60_000 / beat) * beat
  const climb = (ms, worth, label = null) => ({id: `subida@${Math.round(ms)}`, layer: "banda", kind: "subida",
    fromMs: ms - climbMs, landMs: ms, tailMs: ms, label, worth})
  const moments = [
    ...turns.map(({span, afterBreak}) => climb(span.fromMs, afterBreak ? WORTH.returnClimb : WORTH.refrainClimb, span.line.label)),
    ...markers.filter(m => isSectionCue(m, durationMs)).map(m => climb(m.ms, WORTH.markedClimb)),
  ].filter(move => move.fromMs >= introMs)
  const first = spans.find(span => !filler(span.line.label))
  // Rádio from the intro into the first voice, when the intro leaves room for it.
  if (rules.radio && first && first.fromMs >= (RADIO_BEATS + 4) * beat) {
    moments.push({id: `radio@${Math.round(first.fromMs)}`, layer: "banda", kind: "radio",
      fromMs: first.fromMs - RADIO_BEATS * beat, landMs: first.fromMs, tailMs: first.fromMs, label: first.line.label, worth: WORTH.radio})
  }
  return moments
}

// Spend the budget over the whole song: the worthiest moment first, then each time the
// one that is worth most for how far it lands from what is already chosen.
function choose(moments, rules, beat, durationMs) {
  const lands = moments.map(m => m.landMs)
  const songMs = Number.isFinite(durationMs) ? durationMs : Math.max(...lands, 0) - Math.min(...lands, 0)
  const apartMs = Math.max(songMs / (rules.budget + 1), 4 * beat)
  const capped = {plateia: rules.plateia, radio: 1}
  const chosen = []
  // Two moves on one layer (on any, without layering) never share a stretch: the earlier
  // one's tail is over before the later one is armed.
  const clear = (a, b) => {
    if (Math.abs(a.landMs - b.landMs) < beat) return false // one hit at a time
    if (rules.layered && a.layer !== b.layer) return true
    const [early, late] = a.fromMs <= b.fromMs ? [a, b] : [b, a]
    return late.fromMs - ARM_BEATS * beat >= early.tailMs
  }
  // ...and a climb under a ringing throw is the pedalboard at its best: both are worth more.
  const together = (a, b) => a.layer !== b.layer && clear(a, b) && a.fromMs < b.tailMs && b.fromMs < a.tailMs
  const worth = move => move.worth * (rules.layered && moments.some(m => together(m, move)) ? LAYERED_WORTH : 1)
  const fits = move => !chosen.includes(move) &&
    (capped[move.kind] == null || chosen.filter(c => c.kind === move.kind).length < capped[move.kind]) &&
    (move.layer !== "banda" || chosen.filter(c => c.layer === "banda").length < rules.band) &&
    chosen.every(c => clear(c, move))
  while (chosen.length < rules.budget) {
    let best = null, bestValue = 0
    for (const move of moments) {
      if (!fits(move)) continue
      // With layering, the other layer is company, not a crowd.
      const crowd = rules.layered ? chosen.filter(c => c.layer === move.layer) : chosen
      const nearest = Math.min(...crowd.map(c => Math.abs(c.landMs - move.landMs)), Infinity)
      const value = worth(move) * Math.min(1, nearest / apartMs)
      if (value > bestValue) [best, bestValue] = [move, value]
    }
    if (!best) break
    chosen.push(best)
  }
  return chosen
}

function event(kind, fromMs, landMs, span) {
  return {id: `${kind}@${span.index}`, layer: LAYER[kind], kind, fromMs, landMs, label: span.line.label, line: span.line}
}

// The pauta: the stretch of the roteiro around the needle, as the deck's lane shows it.
// x0/x1 are 0-1 across the window (2 beats behind, 16 ahead); a voice move sits at its
// word, a band move runs from its start to its hit. States, in the order a move lives:
//   later → next (the coming one, with its count) → armed → on → past; skipped by the DJ.
// Effects a hand armed outside the roteiro show too, marked `hand`. A move and the effect
// the engine armed for it are matched by the move's id, which rides on every report.
//   done     ids that already sounded on this load
//   dropped  ids Auto let go on this pass (they read as past)
export const PAUTA = Object.freeze({behind: 2, ahead: 16})

export function pautaItems({plan = [], done = new Set(), dropped = new Set(), skipped = new Set(), live = {}, positionMs, bpm}) {
  if (!(bpm > 0)) return {items: [], playhead: 0}
  const beat = 60_000 / bpm
  const from = positionMs - PAUTA.behind * beat, to = positionMs + PAUTA.ahead * beat, span = to - from
  const x = ms => (ms - from) / span
  const reports = Object.values(live)
  const gone = id => skipped.has(id) || done.has(id) || dropped.has(id)
  let next = true
  const items = []
  for (const move of plan) {
    const startMs = move.layer === "banda" ? move.fromMs : move.landMs
    const sounding = reports.find(fx => fx.moveId === move.id)
    if (move.landMs < from || startMs > to) {
      if (move.landMs >= positionMs && !gone(move.id)) next = false
      continue
    }
    let state
    if (skipped.has(move.id)) state = "skipped"
    else if (sounding) state = sounding.state === "on" ? "on" : "armed"
    else if (move.landMs < positionMs || gone(move.id)) state = "past"
    else if (next) state = "next"
    else state = "later"
    if (state === "next") next = false
    items.push({id: move.id, kind: move.kind, name: NAMES[move.kind], layer: move.layer, label: move.label,
      x0: x(startMs), x1: x(move.landMs), state, beatsLeft: Math.max(0, Math.round((move.landMs - positionMs) / beat))})
  }
  for (const [kind, fx] of Object.entries(live)) {
    if (fx.moveId != null || !(fx.endMs >= from) || fx.startMs > to) continue
    // A voice effect sits on its word (where it hits), a band effect runs start to end.
    const voice = LAYER[kind] === "voz", hitMs = fx.landMs ?? fx.startMs
    items.push({id: `mao:${kind}`, kind, name: NAMES[kind], layer: LAYER[kind], label: fx.label || null, hand: true,
      x0: x(voice ? hitMs : fx.startMs), x1: x(voice ? hitMs : Math.max(fx.endMs, fx.startMs)), state: fx.state === "on" ? "on" : "armed",
      beatsLeft: Math.max(0, Math.round(((voice ? hitMs : fx.startMs) - positionMs) / beat))})
  }
  return {items, playhead: PAUTA.behind / (PAUTA.behind + PAUTA.ahead)}
}
