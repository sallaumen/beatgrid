// Measures Auto's roteiro over a library export, per sensitivity level:
//   ROTEIRO_EXPORT=/path/to/export.json node test/js/support/roteiro_stats.mjs [--all-tracks]
// The default measures transcribed records. --all-tracks also includes records with no timed lyrics.
// The export is a JSON array of {bpm, duration_ms, markers, lines} (lines as the booth
// receives them: ms, label, end_ms, voice_end_ms, gap_ms). It holds the DJ's lyrics:
// keep it out of the repository. Only counts are printed, never a line.
// ROTEIRO_SETTINGS='{"effects":{"eco":{"amount":"muito"}},"mix":{"budget":24}}' measures that
// tuning (fx_settings.js) over each level instead of the bare level.
import {readFileSync} from "node:fs"
import {beatGrid} from "../../../assets/js/dj/beat_grid.js"
import {gridPhase} from "../../../assets/js/dj/fx_booth.js"
import * as roteiro from "../../../assets/js/dj/fx_roteiro.js"
import {AUTO_LEVEL_ORDER} from "../../../assets/js/dj/fx_visuals.js"
import {lineSpans} from "../../../assets/js/dj/lyrics_lane.js"
import {FX_GROUP} from "../../../assets/js/dj/one_click_fx.js"

const tuning = process.env.ROTEIRO_SETTINGS ? JSON.parse(process.env.ROTEIRO_SETTINGS) : null
const planRoteiro = args => roteiro.planRoteiro(tuning ? {...args, settings: {...tuning, level: args.level}} : args)

const path = process.env.ROTEIRO_EXPORT
if (!path) {
  console.error("Set ROTEIRO_EXPORT to the library export (JSON).")
  process.exit(2)
}
const allTracks = process.argv.includes("--all-tracks")
const tracks = JSON.parse(readFileSync(path, "utf8")).filter(t => t.bpm > 0 && t.duration_ms > 0 && (allTracks || t.lines?.length))
const quantile = (values, p) => {
  const sorted = [...values].sort((a, b) => a - b)
  return sorted.length ? sorted[Math.floor(p * (sorted.length - 1))] : NaN
}
const pct = x => Number.isFinite(x) ? `${Math.round(x * 100)}%` : "-"
const fixed = x => Number.isFinite(x) ? x.toFixed(1) : "-"

// The planner stores the audible end (not the unmuted DSP decay). A vocal
// throw captures words first but its return only opens in the measured rest.
const soundSpan = move => [move.softEntry?.fromMs ?? move.rest?.fromMs ?? move.fromMs, move.tailMs]
const overlaps = ([a, b], [c, d]) => a < b && c < d && a < d && c < b

function mergedSpans(spans, from = -Infinity, to = Infinity) {
  const merged = []
  for (const [a, b] of spans.map(([a, b]) => [Math.max(a, from), Math.min(b, to)])
    .filter(([a, b]) => b > a).sort((a, b) => a[0] - b[0])) {
    const last = merged.at(-1)
    if (last && a <= last[1]) last[1] = Math.max(last[1], b)
    else merged.push([a, b])
  }
  return merged
}
const duration = spans => spans.reduce((sum, [a, b]) => sum + b - a, 0)

console.log(`${tracks.length} tracks with ${allTracks ? "tempo and length" : "lyrics, tempo and length"}`)
console.log("Planned audible intervals (not a PCM render); chorus occurrences inferred from repeated lyrics and section cues.")
const sungTracks = roteiro.filler && new Set(tracks.filter(t => (t.lines ?? []).filter(line => !roteiro.filler(line.label)).length >= 4))
if (sungTracks) console.log(`${sungTracks.size} of them have 4 sung lines or more`)
for (const level of AUTO_LEVEL_ORDER) {
  const counts = [], first = [], last = [], between = [], kinds = {}, thirds = [0, 0, 0]
  const coverage = [], longestQuiet = [], peak = [], sameAcrossSeeds = []
  let totalSound = 0, totalDuration = 0, voiceClashes = 0, choruses = 0, echoedChoruses = 0
  let lastThird = 0, sungWithMove = 0, layered = 0, groupClash = 0, mostRepete = 0, mostQueda = 0, mostReverso = 0
  for (const t of tracks) {
    const inputs = {lines: t.lines ?? [], markers: t.markers ?? [], bpm: t.bpm, durationMs: t.duration_ms, gridPhaseMs: gridPhase(t), beats: t.beats, level}
    const grid = beatGrid({beats: t.beats, bpm: t.bpm, phaseMs: inputs.gridPhaseMs})
    const protectedWindows = []
    const plan = planRoteiro({...inputs, seed: 1, protectedWindows})
    const sound = plan.map(soundSpan)
    totalDuration += t.duration_ms
    totalSound += duration(mergedSpans(sound, 0, t.duration_ms))
    // Vocal conflicts use transcribed vocal spans, not the planner's section
    // protections. A deliberately continuous verse room is not a conflict.
    const vocals = lineSpans(t.lines, t.duration_ms)
      .filter(({line}) => !roteiro.filler(line.label) || /^\p{L}{1,2}$/u.test(line.label?.trim()))
      .map(s => [s.fromMs, Math.max(s.stopMs ?? s.toMs, s.endMs ?? 0)])
    const conflicts = plan.filter(m => !m.verse && vocals.some(v => overlaps(soundSpan(m), v) &&
      !(m.kind === "radio" && m.radioMotif && m.line?.ms === v[0] && m.tailMs === m.line?.voice_end_ms) &&
      !(["eco", "pingpong"].includes(m.kind) && m.bridge?.voiceAtMs === v[0] && m.tailMs <= v[0] + (m.rest?.extendedTail ? 1.5 : 0.5) * grid.beatMs(m.landMs) + 0.001) &&
      !(["eco", "pingpong"].includes(m.kind) && m.softEntry && m.line?.ms === v[0] && m.softEntry.voiceEndMs >= v[1])))
    voiceClashes += conflicts.length
    // Count chorus occurrences, not repeated lines. Contiguous protected hook
    // windows (including marked choruses) describe one occurrence.
    const hooks = mergedSpans(protectedWindows.filter(([, , hook]) => hook), 0, t.duration_ms)
    choruses += hooks.length
    echoedChoruses += hooks.filter(([a, b]) => plan.some(m =>
      ["eco", "pingpong"].includes(m.kind) && m.rest && m.tailMs > m.rest.fromMs &&
      m.line?.ms >= a && m.line.ms < b)).length
    counts.push(plan.length)
    mostRepete = Math.max(mostRepete, plan.filter(m => m.kind === "repete").length)
    mostQueda = Math.max(mostQueda, plan.filter(m => m.kind === "queda").length)
    mostReverso = Math.max(mostReverso, plan.filter(m => m.kind === "reverso").length)
    if (plan.length && sungTracks?.has(t)) sungWithMove++
    const beat = 60_000 / t.bpm, from = 16 * beat, to = t.duration_ms - 8 * beat
    if (to > from) {
      const spans = mergedSpans(sound, from, to)
      coverage.push(duration(spans) / (to - from))
      let reach = from, quiet = 0
      for (const [a, b] of spans) { quiet = Math.max(quiet, a - reach); reach = b }
      longestQuiet.push(Math.max(quiet, to - reach) / beat)
    }
    if (!plan.length) { peak.push(0); continue }
    const at = m => m.landMs / t.duration_ms
    first.push(at(plan[0]))
    last.push(at(plan.at(-1)))
    if (at(plan.at(-1)) >= 2 / 3) lastThird++
    for (const m of plan) {
      kinds[m.kind] = (kinds[m.kind] || 0) + 1
      thirds[Math.min(2, Math.floor(at(m) * 3))]++
    }
    for (let i = 1; i < plan.length; i++) between.push((plan[i].landMs - plan[i - 1].landMs) / beat)
    peak.push(Math.max(...plan.map(m => sound.filter(([a, b]) => a <= soundSpan(m)[0] && soundSpan(m)[0] < b).length)))
    // Each load its own remix: what share of moves a second seed plans the same way.
    const other = planRoteiro({...inputs, seed: 2})
    const sig = m => `${m.kind}@${Math.round(m.fromMs)}-${Math.round(m.landMs)}`
    const mine = new Set(plan.map(sig))
    sameAcrossSeeds.push(other.filter(m => mine.has(sig(m))).length / Math.max(plan.length, other.length))
    const overlap = (a, b) => overlaps(soundSpan(a), soundSpan(b))
    const pairs = plan.flatMap((a, i) => plan.slice(i + 1).map(b => [a, b])).filter(([a, b]) => overlap(a, b))
    if (pairs.some(([a, b]) => a.layer !== b.layer)) layered++
    // The engine has one of each group per deck: two of a group must not even touch (arming included).
    const touch = (a, b) => a.fromMs - 2 * beat < (b.decayMs ?? b.tailMs) && b.fromMs - 2 * beat < (a.decayMs ?? a.tailMs)
    if (plan.some((a, i) => plan.slice(i + 1).some(b => FX_GROUP[a.kind] === FX_GROUP[b.kind] && touch(a, b)))) groupClash++
  }
  const total = counts.reduce((a, b) => a + b, 0), some = counts.filter(Boolean).length
  console.log(`\n== ${level}`)
  console.log(` tracks with no move: ${counts.length - some} (${pct(1 - some / counts.length)}); with at least one: ${pct(some / counts.length)}`)
  if (sungTracks) console.log(` of the tracks with 4 sung lines or more, with at least one move: ${pct(sungWithMove / sungTracks.size)}`)
  console.log(` moves per track: mean ${fixed(total / counts.length)}, median ${quantile(counts, 0.5)}, p90 ${quantile(counts, 0.9)}`)
  console.log(` first move at ${pct(quantile(first, 0.5))} of the track (median); last at ${pct(quantile(last, 0.5))} (p25 ${pct(quantile(last, 0.25))})`)
  console.log(` share of moves per third: ${thirds.map(n => pct(n / (total || 1))).join(" / ")}; tracks with a move in the last third: ${pct(lastThird / counts.length)}`)
  console.log(` kinds: ${Object.entries(kinds).sort((a, b) => b[1] - a[1]).map(([k, n]) => `${k} ${n}`).join(", ")}`)
  console.log(` the cuts the dancers feel, most in one track: repete ${mostRepete}; the other ceilings: queda ${mostQueda}, reverso ${mostReverso}`)
  console.log(` tracks layering voice over band: ${layered}; with two moves of one group overlapping (must be 0): ${groupClash}`)
  console.log(` whole-track effect coverage: ${pct(totalSound / totalDuration)}`)
  console.log(` unintended vocal overlaps: ${voiceClashes}`)
  console.log(` chorus occurrences answered with Eco or Ping-pong: ${echoedChoruses} of ${choruses}`)
  console.log(` time with an effect sounding (16 beats in to the last 8): median ${pct(quantile(coverage, 0.5))}, p25 ${pct(quantile(coverage, 0.25))}, p75 ${pct(quantile(coverage, 0.75))}`)
  console.log(` longest stretch with no effect: median ${fixed(quantile(longestQuiet, 0.5))} beats, p90 ${fixed(quantile(longestQuiet, 0.9))}`)
  console.log(` most effects at once: median ${quantile(peak, 0.5)}, max ${peak.length ? Math.max(...peak) : "-"}`)
  console.log(` moves a second seed plans the same: median ${pct(quantile(sameAcrossSeeds, 0.5))}`)
  console.log(` beats between consecutive moves: p10 ${fixed(quantile(between, 0.1))}, median ${fixed(quantile(between, 0.5))}, p90 ${fixed(quantile(between, 0.9))}`)
}
