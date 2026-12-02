// Measures Auto's roteiro over a library export, per sensitivity level:
//   ROTEIRO_EXPORT=/path/to/export.json node test/js/support/roteiro_stats.mjs
// The export is a JSON array of {bpm, duration_ms, markers, lines} (lines as the booth
// receives them: ms, label, end_ms, voice_end_ms, gap_ms). It holds the DJ's lyrics:
// keep it out of the repository. Only counts are printed, never a line.
import {readFileSync} from "node:fs"
import * as roteiro from "../../../assets/js/dj/fx_roteiro.js"
import {AUTO_LEVEL_ORDER} from "../../../assets/js/dj/fx_visuals.js"
import {lineSpans} from "../../../assets/js/dj/lyrics_lane.js"
import {planFor, sizeSpot} from "../../../assets/js/dj/one_click_fx.js"

const {planRoteiro} = roteiro

const path = process.env.ROTEIRO_EXPORT
if (!path) {
  console.error("Set ROTEIRO_EXPORT to the library export (JSON).")
  process.exit(2)
}
const tracks = JSON.parse(readFileSync(path, "utf8")).filter(t => t.bpm > 0 && t.duration_ms > 0 && t.lines?.length)
const quantile = (values, p) => {
  const sorted = [...values].sort((a, b) => a - b)
  return sorted.length ? sorted[Math.floor(p * (sorted.length - 1))] : NaN
}
const pct = x => `${Math.round(x * 100)}%`
const fixed = x => Number.isFinite(x) ? x.toFixed(1) : "-"

// Where a move's sound is over, asked of the engine itself (not of the plan under test).
function tailMs(move, track) {
  if (move.layer !== "voz") return move.landMs
  const span = lineSpans(track.lines, track.duration_ms).find(s => s.line === move.line)
  const spot = move.kind === "plateia" ? {kind: move.kind, startMs: move.fromMs, endMs: span.stopMs}
    : {kind: move.kind, startMs: move.fromMs, endMs: move.landMs, gapMs: span.gapMs,
      voiceAtMs: span.gapMs == null ? null : move.landMs + span.gapMs}
  return planFor(sizeSpot(spot, {bpm: track.bpm, durationMs: track.duration_ms}), {bpm: track.bpm}).tailEndMs
}

console.log(`${tracks.length} tracks with lyrics, tempo and length`)
// Whisper writes a few stray lines over an instrumental: those records have nothing to plan on.
const sungTracks = roteiro.filler && new Set(tracks.filter(t => t.lines.filter(line => !roteiro.filler(line.label)).length >= 4))
if (sungTracks) console.log(`${sungTracks.size} of them have 4 sung lines or more (the rest: instrumentals with stray transcription)`)
for (const level of AUTO_LEVEL_ORDER) {
  const counts = [], first = [], last = [], between = [], kinds = {}, thirds = [0, 0, 0]
  let lastThird = 0, sungWithMove = 0, layered = 0, voiceClash = 0, bandClash = 0
  for (const t of tracks) {
    const plan = planRoteiro({lines: t.lines, markers: t.markers || [], bpm: t.bpm, durationMs: t.duration_ms, level})
    counts.push(plan.length)
    if (plan.length && sungTracks?.has(t)) sungWithMove++
    if (!plan.length) continue
    const beat = 60_000 / t.bpm, at = m => m.landMs / t.duration_ms
    first.push(at(plan[0]))
    last.push(at(plan.at(-1)))
    if (at(plan.at(-1)) >= 2 / 3) lastThird++
    for (const m of plan) {
      kinds[m.kind] = (kinds[m.kind] || 0) + 1
      thirds[Math.min(2, Math.floor(at(m) * 3))]++
    }
    for (let i = 1; i < plan.length; i++) between.push((plan[i].landMs - plan[i - 1].landMs) / beat)
    // A move occupies its start to the end of its tail.
    const tails = new Map(plan.map(m => [m, tailMs(m, t)]))
    const overlap = (a, b) => a.fromMs < tails.get(b) && b.fromMs < tails.get(a)
    const pairs = plan.flatMap((a, i) => plan.slice(i + 1).map(b => [a, b])).filter(([a, b]) => overlap(a, b))
    if (pairs.some(([a, b]) => a.layer !== b.layer)) layered++
    if (pairs.some(([a, b]) => a.layer === "voz" && b.layer === "voz")) voiceClash++
    if (pairs.some(([a, b]) => a.layer === "banda" && b.layer === "banda")) bandClash++
  }
  const total = counts.reduce((a, b) => a + b, 0), some = counts.filter(Boolean).length
  console.log(`\n== ${level}`)
  console.log(` tracks with no move: ${counts.length - some} (${pct(1 - some / counts.length)}); with at least one: ${pct(some / counts.length)}`)
  if (sungTracks) console.log(` of the tracks with 4 sung lines or more, with at least one move: ${pct(sungWithMove / sungTracks.size)}`)
  console.log(` moves per track: mean ${fixed(total / counts.length)}, median ${quantile(counts, 0.5)}, p90 ${quantile(counts, 0.9)}`)
  console.log(` first move at ${pct(quantile(first, 0.5))} of the track (median); last at ${pct(quantile(last, 0.5))} (p25 ${pct(quantile(last, 0.25))})`)
  console.log(` share of moves per third: ${thirds.map(n => pct(n / (total || 1))).join(" / ")}; tracks with a move in the last third: ${pct(lastThird / counts.length)}`)
  console.log(` kinds: ${Object.entries(kinds).sort((a, b) => b[1] - a[1]).map(([k, n]) => `${k} ${n}`).join(", ")}`)
  console.log(` tracks layering voice over band: ${layered}; with voice tails overlapping: ${voiceClash}; with band sweeps overlapping: ${bandClash}`)
  console.log(` beats between consecutive moves: p10 ${fixed(quantile(between, 0.1))}, median ${fixed(quantile(between, 0.5))}, p90 ${fixed(quantile(between, 0.9))}`)
}
