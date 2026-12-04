import assert from "node:assert/strict"
import test from "node:test"
import {beatGrid} from "../../assets/js/dj/beat_grid.js"

test("without tracked beats the grid is steady from the phase, as the booth counted before", () => {
  const grid = beatGrid({bpm: 120, phaseMs: 250})
  assert.equal(grid.tracked, false)
  assert.equal(grid.beatMs(10_000), 500)
  assert.equal(grid.line(10_100, 1), 10_250)
  assert.equal(grid.line(10_100, 4, "floor"), 8_250)
  assert.equal(grid.line(10_100, 4, "ceil"), 10_250)
  assert.equal(grid.line(8_250, 8, "ceil"), 8_250, "on a line is the line")
  assert.equal(grid.shift(10_250, -8), 6_250)
  assert.equal(beatGrid({beats: [], bpm: 120, phaseMs: 250}).tracked, false)
})

test("tracked beats: bars count from the beat nearest the phase and follow the band's drift", () => {
  // A band that speeds up: 520 ms beats, then 480 ms.
  const beats = []
  for (let t = 1_000, k = 0; k < 40; k++) { beats.push(t); t += k < 20 ? 520 : 480 }
  const grid = beatGrid({beats, bpm: 120, phaseMs: 1_510})
  assert.equal(grid.tracked, true)
  // Bars start on the tracked beat nearest the phase (index 1, 1 520 ms) and every fourth after it.
  assert.equal(grid.line(1_500, 4), 1_520)
  assert.equal(grid.line(3_700, 4, "floor"), beats[5])
  assert.equal(grid.line(3_700, 4, "ceil"), beats[9])
  assert.equal(grid.line(beats[5], 4, "ceil"), beats[5], "on a bar line is the bar line")
  assert.equal(grid.line(beats[25] + 10, 4, "ceil"), beats[29])
  assert.equal(grid.line(beats[9], 8), beats[9], "a phrase line is a tracked beat")
  // Eight beats before a bar line is eight tracked beats, whatever the tempo did meanwhile.
  assert.equal(grid.shift(beats[25], -8), beats[17])
  assert.equal(grid.beatMs(beats[5]), 520)
  assert.equal(grid.beatMs(beats[35]), 480)
  // Past the tracked beats the grid carries on at the last pace.
  assert.equal(grid.shift(beats.at(-1), 2), beats.at(-1) + 960)
  assert.equal(grid.shift(beats[0], -1), beats[0] - 520)
})

import {planRoteiro} from "../../assets/js/dj/fx_roteiro.js"
import {createOneClickFx, findSpot, planFor, sizeSpot} from "../../assets/js/dj/one_click_fx.js"

// A live band whose deck says 120 BPM but plays 520 ms beats for the first minute, then 480 ms.
function drifting() {
  const beats = []
  for (let t = 400, k = 0; t < 180_000; k++) { beats.push(Math.round(t)); t += t < 60_000 ? 520 : 480 }
  return beats
}
const verse = (ms, stop) => ({ms, end_ms: stop, voice_end_ms: stop, gap_ms: 900, label: `verso ${ms}`})

test("the roteiro's band moves start and land on the band's tracked beats", () => {
  const beats = drifting(), onBeat = ms => beats.includes(ms)
  // Verses with an eleven-second solo: Picote into the return, beds over the band alone.
  const lines = [verse(20_000, 23_000), verse(24_000, 27_000), verse(28_000, 31_000), verse(42_000, 45_000),
    verse(46_000, 49_000), verse(110_000, 113_000), verse(114_000, 117_000)]
  for (let seed = 0; seed < 12; seed++) {
    const plan = planRoteiro({lines, bpm: 120, durationMs: 180_000, level: "alta", seed, gridPhaseMs: 400, beats})
    const band = plan.filter(move => move.layer === "banda" && move.kind !== "radio" && move.kind !== "subida" && move.kind !== "jato" && move.kind !== "phaser")
    assert.ok(band.length > 3, `seed ${seed}: ${band.length} band moves`)
    for (const move of band) assert.ok(onBeat(move.fromMs) && onBeat(move.landMs), `seed ${seed}: ${move.id} ${move.fromMs}-${move.landMs}`)
  }
  // Without the beats the same record is counted on the deck's steady 500 ms, which by two
  // minutes is many beats away from the band.
  const steady = planRoteiro({lines, bpm: 120, durationMs: 180_000, level: "alta", seed: 1, gridPhaseMs: 400})
  assert.ok(steady.filter(move => move.layer === "banda" && move.landMs > 100_000).some(move => !onBeat(move.landMs)))
})

test("the engine finds and plans a hand's band block on the tracked beats, in the band's own beat", () => {
  const beats = drifting()
  const at = {positionMs: 100_000, bpm: 120, gridPhaseMs: 400, beatTimes: beats}
  const spot = findSpot("tremolo", at)
  assert.ok(beats.includes(spot.startMs) && beats.includes(spot.endMs))
  assert.equal(beats.indexOf(spot.endMs) - beats.indexOf(spot.startMs), 8, "eight tracked beats")
  // A spot planned at the local tempo: the tremolo dips on the band's eighths (240 ms), not the deck's 250.
  assert.equal(planFor(sizeSpot(spot, {bpm: 125}), {bpm: 125}).stepMs, 240)
})

test("an armed effect counts in the band's beat where the needle is: the echo repeats a tracked beat apart", t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const Param = class { value = 0; events = []; cancelScheduledValues() {} setValueAtTime(v, t) { this.events.push(["set", v, t]) }
    linearRampToValueAtTime(v, t) { this.events.push(["ramp", v, t]) } setTargetAtTime(v, t) { this.events.push(["target", v, t]) }
    exponentialRampToValueAtTime() {} }
  const Node = class { constructor() { for (const n of ["gain", "frequency", "delayTime", "Q", "pan", "threshold", "ratio"]) this[n] = new Param() } connect() {} disconnect() {} }
  const ctx = {currentTime: 10, sampleRate: 8000, createGain: () => new Node(), createBiquadFilter: () => new Node(), createDelay: () => new Node(),
    createDynamicsCompressor: () => new Node(), createWaveShaper: () => new Node(), createConvolver: () => new Node(), createStereoPanner: () => new Node(),
    createBuffer: (c, length) => ({getChannelData: () => new Float32Array(length)})}
  const deck = {id: "a", loadToken: 1, bpm: 120, durationMs: 180_000, playbackRate: 1, controls: {filter: 0}, position: 100_000,
    hpf: new Node(), lpf: new Node(), toneTreble: new Node(), remixOutput: new Node(), analyser: new Node(), input: new Node(), voice: new Node(), dry: new Node(),
    audible: () => true, positionMs() { return this.position }}
  const events = []
  const fx = createOneClickFx(ctx, deck, (name, payload) => events.push(payload), () => ({db: 0, peaks: []}))
  const lyrics = [{ms: 101_000, end_ms: 103_000, voice_end_ms: 103_000, gap_ms: 2_000, label: "volta"}]
  assert.equal(fx.fire("eco", {lyrics, gridPhaseMs: 400, beatTimes: drifting()}).ok, true)
  // Two beats of words caught and given back two of the band's 480 ms beats later.
  assert.equal(events.at(-1).plan.delayMs, 960)
})

test("an off-phrase section resets eight and sixteen tracked beats at the same bar", () => {
  const beats = Array.from({length: 100}, (_, i) => 100 + i * 510)
  const section = beats[20] + 60
  const grid = beatGrid({beats, bpm: 120, phaseMs: beats[0], sectionsMs: [section]})
  for (const every of [8, 16]) {
    assert.equal(grid.line(beats[19], every, "ceil"), beats[20], "the upcoming section is a phrase edge")
    assert.equal(grid.line(beats[21], every, "floor"), beats[20])
    assert.equal(grid.line(beats[21], every, "ceil"), beats[20 + every])
  }
  assert.equal(grid.line(beats[16] + 10, 16, "floor"), beats[16], "the preceding section keeps its own count")
  assert.equal(grid.line(beats[18], 4, "floor"), beats[16], "the four-beat phase is preserved")
})

test("Rádio opens before the sung pickup and Subida lands on the band's tracked one", () => {
  const beats = Array.from({length: 320}, (_, i) => 100 + i * 510)
  const lines = [verse(beats[40] + 160, beats[46]), verse(beats[76] + 75, beats[82])]
  const moves = Array.from({length: 16}, (_, seed) => planRoteiro({
    beats, lines, bpm: 120, durationMs: 150_000, level: "alta", seed, gridPhaseMs: beats[0],
  })).flat()
  const radio = moves.find(m => m.kind === "radio")
  assert.deepEqual([radio?.fromMs, radio?.landMs], [beats[32], beats[40]])
  const climb = moves.find(m => m.kind === "subida" && m.label === lines[1].label)
  assert.deepEqual([climb?.fromMs, climb?.landMs], [beats[72], beats[76]])
})
