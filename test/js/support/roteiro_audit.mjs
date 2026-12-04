import {filler, sections} from "../../../assets/js/dj/fx_roteiro.js"
import {lineSpans} from "../../../assets/js/dj/lyrics_lane.js"
import {sizeSpot} from "../../../assets/js/dj/one_click_fx.js"

// Whole-record cuts and effects that explicitly need an empty lead-in. A bed under
// a vocal or the intended capture of a sung phrase is not a collision.
const clearVoice = new Set(["picote", "repete", "radio", "reverso"])

export function evaluateVoice(track, moves) {
  const {bpm, duration_ms: durationMs} = track
  const spans = lineSpans(track.lines, durationMs).filter(s => !filler(s.line.label))
  const crossed = moves.filter(m => clearVoice.has(m.kind) && spans.some(s =>
    s.fromMs < m.landMs && (s.stopMs ?? s.toMs) > m.fromMs))
  const openings = new Set(sections(spans, 60_000 / bpm).filter(t => t.refrain).map(t => t.span))
  const echoLines = new Set()
  const byLine = new Map(spans.map(s => [s.line, s]))
  for (const m of moves) {
    if (m.kind !== "eco" && m.kind !== "pingpong") continue
    const s = byLine.get(m.line)
    const spot = sizeSpot({kind: m.kind, anchor: "voz", located: s.voiceEndMs != null, lush: m.lush,
      startMs: m.fromMs, endMs: m.landMs, lineFromMs: s.fromMs, gapMs: s.gapMs}, {bpm, durationMs})
    if (spot.catchBeats >= 2) echoLines.add(s.line)
  }
  // Attribute echoes only within the repeated run, including its opening line.
  const heard = new Set(), echoed = new Set()
  let refrain = null
  for (const s of spans) {
    const words = s.line.label.toLowerCase().replace(/[^\p{L}\p{N} ]/gu, "").trim()
    if (openings.has(s)) refrain = s
    else if (!heard.has(words)) refrain = null
    if (refrain && echoLines.has(s.line)) echoed.add(refrain)
    heard.add(words)
  }
  return {overlaps: crossed.length, picotes: crossed.filter(m => m.kind === "picote").length,
    refrains: openings.size, echoed: echoed.size}
}
