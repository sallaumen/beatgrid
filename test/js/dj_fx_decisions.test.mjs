import assert from "node:assert/strict"
import test from "node:test"
import {planRoteiro} from "../../assets/js/dj/fx_roteiro.js"

function line(ms, gap_ms, label) {
  return {ms, end_ms: ms + 1500, voice_end_ms: ms + 1500, gap_ms, label}
}
const lines = [line(12_000, 250, "linha pequena"), line(17_000, 1500, "linha ampla"), line(24_000, 1500, "outra frase"),
  line(30_000, 1500, "mais uma frase"), line(38_000, 1200, "fecho distinto")]

test("the planner records actual rest vetoes, choices and fallback order without changing the remix", () => {
  const input = {lines, bpm: 120, durationMs: 45_000, level: "alta", seed: 77}
  const decisions = []
  const before = planRoteiro(input)
  assert.deepEqual(planRoteiro({...input, decisions}), before)
  const short = decisions.find(d => d.id === "voz@0")
  assert.equal(short?.status, "rejected")
  assert.match(short.reason, /0,25 s/)
  const voice = before.find(m => m.rest)
  assert.ok(voice)
  const entry = decisions.find(d => d.id === voice.id && d.status === "planned")
  assert.equal(entry?.kind, voice.kind)
  assert.match(entry.reason, /respiro/)
  assert.ok(entry.alternatives.some(a => a.kind !== voice.kind && a.reason))
})
test("a continuing harmony records its own refusal even when the previous line advertises a large gap", () => {
  const decisions = []
  // The harmony starts first and sings on to 18 s. Listed second it would also be the "next
  // voice", and the short rest alone would refuse the line with the same words.
  const voices = [{...line(14_500, 1800, "harmonia"), end_ms: 18_000, voice_end_ms: 18_000}, line(15_000, 2000, "primeira")]
  const plan = planRoteiro({lines: voices, bpm: 120, durationMs: 40_000, level: "alta", decisions})
  assert.ok(decisions.some(d => d.status === "rejected" && /outra voz/.test(d.reason)))
  const refusal = decisions.find(d => d.id === "voz@1")
  assert.equal(refusal?.status, "rejected", "the line with two seconds of rest is the one refused")
  assert.match(refusal.reason, /outra voz/)
  assert.deepEqual(plan.filter(move => move.label === "primeira"), [], "nothing answers under the harmony")
})

test("a room at a musical boundary says whether the band takes over or the measured vocal map ends", () => {
  const decisions = []
  planRoteiro({lines: [line(21_000, 2000, "primeira linha"), line(43_000, 2500, "última linha")],
    bpm: 120, durationMs: 60_000, level: "baixa", seed: 4, decisions})
  const rooms = decisions.filter(row => row.kind === "salao" && row.status === "planned")
  assert.equal(rooms.length, 2)
  assert.match(rooms[0].reason + rooms[1].reason, /passagem instrumental/)
  assert.match(rooms[0].reason + rooms[1].reason, /última linha com fim de voz medido/)
})
