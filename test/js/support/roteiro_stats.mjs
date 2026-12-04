// Measures Auto's roteiro over a library export, per sensitivity level:
//   ROTEIRO_EXPORT=/path/to/export.json node test/js/support/roteiro_stats.mjs [--all-tracks]
// The default measures transcribed records. --all-tracks also includes records with no timed lyrics.
// The export is a JSON array of {bpm, duration_ms, markers, lines} (lines as the booth
// receives them: ms, label, end_ms, voice_end_ms, gap_ms). It holds the DJ's lyrics:
// keep it out of the repository. Only counts are printed, never a line.
// ROTEIRO_SETTINGS='{"effects":{"eco":{"amount":"muito"}},"mix":{"budget":24}}' measures that
// tuning (fx_settings.js) over each level instead of the bare level.
import {readFileSync} from "node:fs"
import {gridPhase} from "../../../assets/js/dj/fx_booth.js"
import * as roteiro from "../../../assets/js/dj/fx_roteiro.js"
import {AUTO_LEVEL_ORDER} from "../../../assets/js/dj/fx_visuals.js"
import {evaluateVoice, soundingMoves} from "./roteiro_audit.mjs"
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

console.log(`${tracks.length} tracks with ${allTracks ? "tempo and length" : "lyrics, tempo and length"}`)
const sungTracks = roteiro.filler && new Set(tracks.filter(t => (t.lines ?? []).filter(line => !roteiro.filler(line.label)).length >= 4))
if (sungTracks) console.log(`${sungTracks.size} of them have 4 sung lines or more`)
for (const level of AUTO_LEVEL_ORDER) {
  const counts = [], first = [], last = [], between = [], kinds = {}, thirds = [0, 0, 0]
  const coverage = [], longestQuiet = [], peak = [], sameAcrossSeeds = []
  const vocals = {overlaps: 0, picotes: 0, echoed: 0, refrains: 0}
  let wetMs = 0, totalMs = 0
  let lastThird = 0, sungWithMove = 0, layered = 0, groupClash = 0, mostPicote = 0, mostRepete = 0, mostQueda = 0, mostReverso = 0
  for (const t of tracks) {
    const inputs = {lines: t.lines ?? [], markers: t.markers ?? [], bpm: t.bpm, durationMs: t.duration_ms, gridPhaseMs: gridPhase(t), beats: t.beats, level}
    const plan = planRoteiro({...inputs, seed: 1})
    counts.push(plan.length)
    const sounding = soundingMoves(t, plan)
    const voice = evaluateVoice(t, plan, sounding)
    for (const key of Object.keys(vocals)) vocals[key] += voice[key]
    totalMs += t.duration_ms
    let wetEnd = 0
    for (const move of [...sounding].sort((a, b) => a.fromMs - b.fromMs)) {
      const end = Math.min(t.duration_ms, move.tailMs)
      wetMs += Math.max(0, end - Math.max(wetEnd, move.fromMs))
      wetEnd = Math.max(wetEnd, end)
    }
    mostPicote = Math.max(mostPicote, plan.filter(m => m.kind === "picote").length)
    mostRepete = Math.max(mostRepete, plan.filter(m => m.kind === "repete").length)
    mostQueda = Math.max(mostQueda, plan.filter(m => m.kind === "queda").length)
    mostReverso = Math.max(mostReverso, plan.filter(m => m.kind === "reverso").length)
    if (plan.length && sungTracks?.has(t)) sungWithMove++
    if (!plan.length) {
      if (t.duration_ms > 24 * 60_000 / t.bpm) coverage.push(0)
      continue
    }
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
    const tails = new Map(plan.map(m => [m, m.tailMs]))
    // How much of the record, from 16 beats in to its last 8, has an effect sounding; the
    // longest stretch with none; the most at once.
    const from = 16 * beat, to = t.duration_ms - 8 * beat
    const spans = sounding.map(m => [Math.max(from, m.fromMs), Math.min(to, m.tailMs)]).filter(([a, b]) => b > a)
      .sort((a, b) => a[0] - b[0])
    let covered = 0, reach = from, quiet = 0
    for (const [a, b] of spans) {
      if (a > reach) quiet = Math.max(quiet, a - reach)
      covered += Math.max(0, b - Math.max(a, reach))
      reach = Math.max(reach, b)
    }
    quiet = Math.max(quiet, to - reach)
    if (to > from) coverage.push(covered / (to - from))
    longestQuiet.push(quiet / beat)
    peak.push(Math.max(...plan.map(m => plan.filter(o => o.fromMs <= m.fromMs && m.fromMs < tails.get(o)).length)))
    // Each load its own remix: what share of moves a second seed plans the same way.
    const other = planRoteiro({...inputs, seed: 2})
    const sig = m => `${m.kind}@${Math.round(m.fromMs)}-${Math.round(m.landMs)}`
    const mine = new Set(plan.map(sig))
    sameAcrossSeeds.push(other.filter(m => mine.has(sig(m))).length / Math.max(plan.length, other.length))
    const overlap = (a, b) => a.fromMs < tails.get(b) && b.fromMs < tails.get(a)
    const pairs = plan.flatMap((a, i) => plan.slice(i + 1).map(b => [a, b])).filter(([a, b]) => overlap(a, b))
    if (pairs.some(([a, b]) => a.layer !== b.layer)) layered++
    // The engine has one of each group per deck: two of a group must not even touch (arming included).
    const touch = (a, b) => a.fromMs - 2 * beat < tails.get(b) && b.fromMs - 2 * beat < tails.get(a)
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
  console.log(` the cuts the dancers feel, most in one track: picote ${mostPicote}, repete ${mostRepete}; the other ceilings: queda ${mostQueda}, reverso ${mostReverso}`)
  console.log(` tracks layering voice over band: ${layered}; with two moves of one group overlapping (must be 0): ${groupClash}`)
  console.log(` time with an effect sounding (16 beats in to the last 8): median ${pct(quantile(coverage, 0.5))}, p25 ${pct(quantile(coverage, 0.25))}, p75 ${pct(quantile(coverage, 0.75))}`)
  console.log(` whole-record effect time: ${(wetMs * 100 / totalMs).toFixed(2)}%; unwanted voice overlaps: ${vocals.overlaps} (Picote: ${vocals.picotes}); refrains with a phrase echo: ${vocals.echoed}/${vocals.refrains}`)
  console.log(` longest stretch with no effect: median ${fixed(quantile(longestQuiet, 0.5))} beats, p90 ${fixed(quantile(longestQuiet, 0.9))}`)
  console.log(` most effects at once: median ${quantile(peak, 0.5)}, max ${peak.length ? Math.max(...peak) : "-"}`)
  console.log(` moves a second seed plans the same: median ${pct(quantile(sameAcrossSeeds, 0.5))}`)
  console.log(` beats between consecutive moves: p10 ${fixed(quantile(between, 0.1))}, median ${fixed(quantile(between, 0.5))}, p90 ${fixed(quantile(between, 0.9))}`)
}
