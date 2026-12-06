// ROTEIRO_EXPORT=... BEATGRID_AUDIO_ROOT=... node test/js/support/downbeat_audit.mjs marks.json
// Freeze marks before inspecting either grid. Each row is {id, ms, confidence},
// with ms on the recording clock and confidence high, medium or low. Use the booth
// export plus id, rel_path and beats. All audio and reference data stay local.
import {execFileSync} from "node:child_process"
import {readFileSync, realpathSync} from "node:fs"
import {resolve, sep} from "node:path"
import {gridPhase} from "../../../assets/js/dj/fx_booth.js"
import {filler, sections} from "../../../assets/js/dj/fx_roteiro.js"
import {lineSpans} from "../../../assets/js/dj/lyrics_lane.js"
import {bassAttacks, sectionAnchors} from "./section_meter.mjs"

const json = path => JSON.parse(readFileSync(path, "utf8"))
const tracks = json(process.env.ROTEIRO_EXPORT)
const root = realpathSync(process.env.BEATGRID_AUDIO_ROOT)
const marks = json(process.argv[2])
const results = []
for (const id of new Set(marks.map(mark => mark.id))) {
  const track = tracks.find(t => t.id === id)
  if (!track?.beats?.length || !(track.bpm > 0)) throw Error("Reference needs tracked beats and tempo")
  const path = realpathSync(resolve(root, track.rel_path))
  if (!path.startsWith(root + sep)) throw Error("Recording is outside the specified library")
  const samples = execFileSync("ffmpeg", ["-nostdin", "-v", "error", "-threads", "1", "-i", path,
    "-ac", "1", "-ar", "8000", "-f", "f32le", "pipe:1"], {maxBuffer: 64 * 1024 * 1024})
  const pcm = new Float32Array(samples.buffer, samples.byteOffset, samples.length / 4)
  const {beats} = track, phaseMs = gridPhase(track), baseline = beats.indexOf(phaseMs) % 4
  const spans = lineSpans(track.lines, track.duration_ms).filter(s => !filler(s.line.label))
  const entries = spans.map(s => s.fromMs)
  const starts = spans.length ? [entries[0], ...sections(spans, 60_000 / track.bpm).map(t => t.span.fromMs)] : []
  const anchors = sectionAnchors(beats, bassAttacks(beats, pcm, 8000), starts, entries, phaseMs)
  for (const mark of marks.filter(m => m.id === id)) {
    if (!Number.isFinite(mark.ms) || mark.ms < beats[0] || mark.ms > beats.at(-1)) throw Error("Mark outside tracked beats")
    const i = beats.reduce((best, time, j) => Math.abs(time - mark.ms) <= Math.abs(beats[best] - mark.ms) ? j : best, 0)
    const candidate = anchors.findLast(a => beats[a.index] <= mark.ms)?.phase ?? baseline
    const nearest = phase => beats.reduce((best, time, j) => j % 4 === phase ? Math.min(best, Math.abs(time - mark.ms)) : best, Infinity)
    const beatLength = i + 1 < beats.length ? beats[i + 1] - beats[i] : beats[i] - beats[i - 1]
    const sixteenth = beatLength / 4
    results.push({confidence: mark.confidence, phase: i % 4, baseline, candidate, before: nearest(baseline), after: nearest(candidate), sixteenth})
  }
}
for (const [sample, rows] of [["all", results], ["medium/high", results.filter(r => ["medium", "high"].includes(r.confidence))]]) {
  for (const [method, error] of [["baseline", "before"], ["candidate", "after"]]) {
    console.log(sample, method, JSON.stringify({n: rows.length, correctPhase: rows.filter(r => r[method] === r.phase).length,
      within30ms: rows.filter(r => r[error] <= 30).length, withinSixteenth: rows.filter(r => r[error] <= r.sixteenth).length}))
  }
}
