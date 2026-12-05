import assert from "node:assert/strict"
import test from "node:test"
import {evaluateVoice} from "./support/roteiro_audit.mjs"

test("counts a cut crossing a held note, and counts a refrain only once for two phrase echoes", () => {
  const lines = [0, 2000, 8000, 10000].map((ms, i) => ({
    ms, label: ["silver wheel", "golden wheel"][i % 2], voice_end_ms: ms + 1200, gap_ms: 1400,
  }))
  const plan = [
    {kind: "repete", fromMs: 7600, landMs: 8200}, {kind: "picote", fromMs: 3200, landMs: 8000},
    {kind: "eco", line: lines[2], fromMs: 8200, landMs: 9200},
    {kind: "pingpong", line: lines[3], fromMs: 10200, landMs: 11200},
  ]
  const audit = evaluateVoice({lines, bpm: 120, duration_ms: 16000}, plan)
  assert.deepEqual(audit, {overlaps: 1, picotes: 0, refrains: 1, echoed: 1})
})

test("the phrase echo count uses the tracked local tempo at the end of the line", () => {
  const beats = Array.from({length: 32}, (_, i) => 800 * i)
  const lines = [0, 4000, 8000].map((ms, i) => ({
    ms, label: i === 1 ? "short bridge" : "silver wheel", voice_end_ms: ms + 1200, gap_ms: 1000,
  }))
  const plan = [{kind: "eco", line: lines[2], fromMs: 8200, landMs: 9200}]
  const audit = evaluateVoice({lines, beats, bpm: 120, duration_ms: 22000}, plan)
  assert.equal(audit.refrains, 1)
  assert.equal(audit.echoed, 0, "only one local beat fits in the measured gap")
})
