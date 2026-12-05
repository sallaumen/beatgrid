import {filler, sections} from "../../../assets/js/dj/fx_roteiro.js"
import {lineSpans} from "../../../assets/js/dj/lyrics_lane.js"
import {beatGrid} from "../../../assets/js/dj/beat_grid.js"
import {lineKey, planFor, sizeSpot} from "../../../assets/js/dj/one_click_fx.js"

// Whole-record cuts and effects that explicitly need an empty lead-in. A bed under
// a vocal or the intended capture of a sung phrase is not a collision.
const clearVoice = new Set(["picote", "repete", "radio", "reverso"])

// Rebuild vocal captures and tails at the beat where the engine lands. No PCM or
// output device is needed to measure the scheduled wet interval.
export function soundingMoves(track, moves) {
  const durationMs = track.duration_ms
  const grid = beatGrid({beats: track.beats, bpm: track.bpm})
  const spans = new Map(lineSpans(track.lines, durationMs).map(s => [s.line, s]))
  return moves.map(move => {
    const span = spans.get(move.line)
    if (!span || !["eco", "pingpong", "dub", "salao", "plateia"].includes(move.kind)) return move
    const bpm = 60_000 / grid.beatMs(move.landMs)
    const spot = sizeSpot({kind: move.kind, anchor: "voz", located: span.voiceEndMs != null, lush: move.lush,
      startMs: move.kind === "plateia" ? span.fromMs - 60_000 / bpm / 8 : Math.max(span.fromMs, move.landMs - 30_000 / bpm),
      endMs: move.kind === "plateia" ? span.stopMs : move.landMs, lineFromMs: span.fromMs, gapMs: span.gapMs,
      voiceAtMs: span.gapMs == null ? null : move.landMs + span.gapMs}, {bpm, grid, durationMs})
    return {...move, fromMs: spot.startMs, tailMs: planFor(spot, {bpm, grid}).tailEndMs, catchBeats: spot.catchBeats}
  })
}

export function evaluateVoice(track, plan, moves = soundingMoves(track, plan)) {
  const {bpm, duration_ms: durationMs} = track
  const spans = lineSpans(track.lines, durationMs).filter(s => !filler(s.line.label))
  const crossed = moves.filter(m => clearVoice.has(m.kind) && spans.some(s =>
    s.fromMs < m.landMs && (s.stopMs ?? s.toMs) > m.fromMs))
  const openings = new Set(sections(spans, 60_000 / bpm).filter(t => t.refrain).map(t => t.span))
  const echoLines = new Set(moves.filter(m => m.catchBeats >= 2).map(m => m.line))
  // Attribute echoes only within the repeated run, including its opening line.
  const heard = new Set(), echoed = new Set()
  let refrain = null
  for (const s of spans) {
    const words = lineKey(s.line.label)
    if (openings.has(s)) refrain = s
    else if (!heard.has(words)) refrain = null
    if (refrain && echoLines.has(s.line)) echoed.add(refrain)
    heard.add(words)
  }
  return {overlaps: crossed.length, picotes: crossed.filter(m => m.kind === "picote").length,
    refrains: openings.size, echoed: echoed.size}
}
