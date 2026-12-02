import assert from "node:assert/strict"
import test from "node:test"
import {planRoteiro} from "../../assets/js/dj/fx_roteiro.js"

// 120 BPM: one beat = 500 ms. The voice enters at 10 s; "vem dançar" is the refrão.
const lines = [
  {ms: 10_000, end_ms: 12_000, voice_end_ms: 12_000, gap_ms: 1_200, label: "chegou o forró"},
  {ms: 18_000, end_ms: 20_000, voice_end_ms: 20_000, gap_ms: 900, label: "vem dançar"},
  {ms: 22_000, end_ms: 24_000, voice_end_ms: 24_000, gap_ms: 600, label: "olha o salão"},
  {ms: 26_000, end_ms: 28_000, voice_end_ms: 28_000, gap_ms: 1_200, label: "luz no céu"},
  {ms: 34_000, end_ms: 36_000, voice_end_ms: 36_000, gap_ms: 800, label: "vem dançar"},
  {ms: 40_000, end_ms: 42_000, voice_end_ms: 42_000, gap_ms: 2_500, label: "até amanhã"},
]
const section = ms => ({type: "cue", source: "auto", role: "repeated_section", ms, repeat_ms: ms + 20_000})
const markers = [section(30_000), section(50_000)]
const plan = level => planRoteiro({lines, markers, bpm: 120, durationMs: 90_000, level})
const brief = events => events.map(e => [e.kind, e.landMs])

test("Baixa plays only the voice layer, on the long rests, two lines apart", () => {
  // 12 s is inside the 16 s intro; 42 s is only two lines after 28 s.
  assert.deepEqual(brief(plan("baixa")), [["eco", 28_000]])
})

test("Média adds the refrão and one climb, never over a voice throw", () => {
  assert.deepEqual(brief(plan("media")), [["plateia", 18_000], ["eco", 28_000], ["salao", 42_000]],
    "the climb into 30 s is dropped: Eco lands 2 s before it")
  const roomy = planRoteiro({lines, markers: [section(50_000)], bpm: 120, durationMs: 90_000, level: "media"})
  assert.deepEqual(brief(roomy).at(-1), ["subida", 50_000], "with room around it, the climb stays")
})

test("Alta layers the band over the voice: radio into the first voice, a climb into each section", () => {
  const events = plan("alta")
  assert.deepEqual(brief(events), [
    ["radio", 10_000], ["eco", 12_000], ["plateia", 18_000], ["pingpong", 24_000], ["eco", 28_000],
    ["subida", 30_000], ["pingpong", 36_000], ["salao", 42_000], ["subida", 50_000],
  ])
  const climb = events.find(e => e.kind === "subida")
  assert.deepEqual([climb.layer, climb.fromMs], ["banda", 28_000], "a four-beat climb, over the Eco on 28 s")
  assert.equal(events.find(e => e.kind === "radio").fromMs, 6_000)
})

test("no tempo, no plan; ids are stable for the same record", () => {
  assert.deepEqual(planRoteiro({lines, markers, bpm: 0}), [])
  assert.deepEqual(plan("alta").map(e => e.id), plan("alta").map(e => e.id))
})

test("the pauta shows the roteiro around the needle: next with its count, later, and what sounds", async () => {
  const {pautaItems} = await import("../../assets/js/dj/fx_roteiro.js")
  const moves = plan("alta")
  // 120 BPM: the window runs 1 s behind to 8 s ahead of 23 s.
  const {items, playhead} = pautaItems({plan: moves, positionMs: 23_000, bpm: 120})
  assert.equal(playhead, 2 / 18)
  assert.deepEqual(items.map(i => [i.name, i.state]), [["Ping-pong", "next"], ["Eco voz", "later"], ["Subida", "later"]])
  assert.equal(items[0].beatsLeft, 2)
  const climb = items.find(i => i.kind === "subida")
  assert.ok(climb.x0 < climb.x1, "a band move runs from its start to its hit")

  const sounding = pautaItems({plan: moves, positionMs: 23_900, bpm: 120,
    live: {pingpong: {state: "on", startMs: 23_750, endMs: 24_000}}, skipped: new Set([moves.find(m => m.kind === "subida").id])})
  assert.deepEqual(sounding.items.map(i => [i.name, i.state]), [["Ping-pong", "on"], ["Eco voz", "next"], ["Subida", "skipped"]])
})

test("an effect a hand armed outside the roteiro still shows on the pauta", async () => {
  const {pautaItems} = await import("../../assets/js/dj/fx_roteiro.js")
  const {items} = pautaItems({plan: [], positionMs: 10_000, bpm: 120,
    live: {radio: {state: "armed", startMs: 11_000, endMs: 14_000, label: null}}})
  assert.deepEqual(items.map(i => [i.name, i.layer, i.state, i.hand]), [["Rádio", "banda", "armed", true]])
})
