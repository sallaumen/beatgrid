import assert from "node:assert/strict"
import test from "node:test"
import {createOneClickFx, findSpot} from "../../assets/js/dj/one_click_fx.js"

// 120 BPM: one beat = 500 ms of the recording.
const lyrics = [
  {ms: 10_000, end_ms: 13_000, label: "Clareia o terreiro"},
  {ms: 14_000, end_ms: 17_200, label: "que a lua já vem"},
]

test("the voice echo lands on the last beat of the next line", () => {
  assert.deepEqual(findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics}),
    {kind: "eco", startMs: 12_500, endMs: 13_000, anchor: "voz", label: "Clareia o terreiro"})
  // Too close to the first line's last beat: it waits for the next one.
  assert.equal(findSpot("salao", {positionMs: 12_450, bpm: 120, lyrics}).startMs, 16_700)
})

test("without a line within 16 beats the throw takes the next beat of the grid", () => {
  assert.deepEqual(findSpot("eco", {positionMs: 1_000, bpm: 120, gridPhaseMs: 250, lyrics}),
    {kind: "eco", startMs: 1_250, endMs: 1_750, anchor: "batida", label: null})
  assert.equal(findSpot("eco", {positionMs: 20_000, bpm: 120, lyrics}).anchor, "batida")
  // A line that starts before the last beat keeps the window inside the line.
  const short = [{ms: 5_200, end_ms: 5_400, label: "ai"}]
  assert.deepEqual(findSpot("eco", {positionMs: 5_000, bpm: 120, lyrics: short}),
    {kind: "eco", startMs: 5_200, endMs: 5_400, anchor: "voz", label: "ai"})
})

test("the radio opens where the voice comes in, or on the next eight-beat phrase", () => {
  assert.deepEqual(findSpot("radio", {positionMs: 9_000, bpm: 120, lyrics: [{ms: 12_000, end_ms: 13_000, label: "x"}]}),
    {kind: "radio", startMs: 9_500, endMs: 12_000, anchor: "voz", label: "x"})
  // The voice is under four beats away: the radio runs to the end of the phrase instead.
  assert.deepEqual(findSpot("radio", {positionMs: 9_000, bpm: 120, gridPhaseMs: 0, lyrics: [{ms: 10_500, end_ms: 11_000, label: "x"}]}),
    {kind: "radio", startMs: 9_500, endMs: 12_000, anchor: "frase", label: null})
})

test("no spot past the end of the recording or without a tempo", () => {
  assert.equal(findSpot("eco", {positionMs: 59_900, bpm: 120, durationMs: 60_000}), null)
  assert.equal(findSpot("eco", {positionMs: 0, bpm: null}), null)
})

class Param {
  value = 0
  events = []
  cancelScheduledValues(time) { this.events.push(["cancel", time]) }
  setValueAtTime(value, time) { this.events.push(["set", value, time]) }
  linearRampToValueAtTime(value, time) { this.events.push(["ramp", value, time]) }
  setTargetAtTime(value, time) { this.events.push(["target", value, time]) }
}

class Node {
  constructor() { for (const name of ["gain", "frequency", "delayTime", "threshold", "ratio", "Q"]) this[name] = new Param() }
  connect() {}
  disconnect() {}
}

function rig(t) {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const ctx = {
    currentTime: 100, sampleRate: 8000,
    createGain: () => new Node(), createBiquadFilter: () => new Node(), createDelay: () => new Node(),
    createDynamicsCompressor: () => new Node(), createConvolver: () => new Node(),
    createBuffer: (channels, length) => ({getChannelData: () => new Float32Array(length)}),
  }
  const deck = {
    id: "a", loadToken: 1, bpm: 120, durationMs: 60_000, playing: true, position: 9_000,
    playbackRate: 1, el: {playbackRate: 1}, controls: {filter: 0}, hpf: new Node(), lpf: new Node(),
    toneTreble: new Node(), analyser: new Node(),
    audible() { return this.playing },
    positionMs() { return this.position },
  }
  const events = []
  const fx = createOneClickFx(ctx, deck, (name, payload) => events.push(payload))
  // The recording and the audio clock move together.
  const at = ms => { deck.position += ms; ctx.currentTime += ms / 1000; t.mock.timers.tick(ms) }
  return {ctx, deck, events, fx, at}
}

test("an armed echo waits for the word, opens its send on the audio clock and rings out", t => {
  const {ctx, events, fx, at} = rig(t)
  assert.deepEqual(fx.fire("eco", {lyrics}), {ok: true, state: "armed", spot: findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics})})
  assert.deepEqual(events.at(-1), {deck: "a", kind: "eco", state: "armed", waitMs: 3_500, startMs: 12_500, endMs: 13_000,
    anchor: "voz", label: "Clareia o terreiro"})
  at(3_400) // the timer lands 150 ms ahead of the spot
  const send = fx.rack().echo.send.gain.events
  assert.deepEqual(send.slice(-4), [["set", 0, ctx.currentTime + 0.1], ["ramp", 1, ctx.currentTime + 0.11],
    ["set", 1, ctx.currentTime + 0.6], ["ramp", 0, ctx.currentTime + 0.63]])
  assert.equal(fx.rack().echo.delay.delayTime.events.at(-1)[1], 0.5)
  assert.equal(events.at(-1).state, "on")
  at(10_000)
  assert.equal(events.at(-1).state, "off")
  assert.equal(fx.state("eco"), "off")
})

test("loading another record or stopping the deck cancels an armed effect", t => {
  const {deck, events, fx, at} = rig(t)
  fx.fire("salao", {lyrics})
  deck.loadToken++
  at(3_400)
  assert.equal(events.at(-1).state, "off")
  assert.equal(fx.rack(), null) // the buses are built only when an effect first sounds
  fx.fire("eco", {lyrics})
  deck.playing = false
  at(4_200)
  assert.equal(events.at(-1).state, "off")
  assert.deepEqual(fx.fire("eco", {lyrics}), {ok: false, reason: "parado"})
})

test("a seek past the spot waits for the next line instead of throwing on the wrong word", t => {
  const {deck, events, fx, at} = rig(t)
  fx.fire("eco", {lyrics})
  deck.position = 10_100 // the DJ jumps over the first line: 13.5 s when the timer lands
  at(3_400)
  assert.equal(events.at(-1).state, "armed")
  assert.equal(events.at(-1).label, "que a lua já vem")
})

test("a second press cancels, and the radio restores the filter the DJ had", t => {
  const {deck, events, fx, at} = rig(t)
  fx.fire("radio", {lyrics: [{ms: 12_000, end_ms: 13_000, label: "x"}]})
  at(350)
  assert.equal(events.at(-1).state, "on")
  assert.deepEqual(deck.hpf.frequency.events.find(e => e[0] === "target").slice(0, 2), ["target", 500])
  assert.deepEqual(fx.fire("radio", {}), {ok: true, state: "off"})
  assert.equal(events.at(-1).state, "off")
  assert.deepEqual(deck.hpf.frequency.events.at(-1).slice(0, 2), ["target", 10])
  assert.deepEqual(deck.lpf.frequency.events.at(-1).slice(0, 2), ["target", 20_000])
})

test("the wait follows the deck's real rate, not the media element's", t => {
  const {deck, events, fx} = rig(t)
  // A jog bend plays from the cached record while the element keeps its base rate.
  deck.playbackRate = 2
  const spot = findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics})
  fx.fire("eco", {lyrics})
  assert.equal(events.at(-1).waitMs, (spot.startMs - 9_000) / 2)
})
