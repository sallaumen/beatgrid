import assert from "node:assert/strict"
import test from "node:test"
import {bandGainDb, createOneClickFx, findSpot, planFor} from "../../assets/js/dj/one_click_fx.js"

// 120 BPM: one beat = 500 ms of the recording.
const lyrics = [
  {ms: 10_000, end_ms: 13_000, label: "Clareia o terreiro"},
  {ms: 14_000, end_ms: 17_200, label: "que a lua já vem"},
]

test("the voice echo lands on the last beat of the next line", () => {
  assert.deepEqual(findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics}),
    {kind: "eco", startMs: 12_500, endMs: 13_000, anchor: "voz", label: "Clareia o terreiro", gapMs: null, voiceAtMs: null})
  // Too close to the first line's last beat: it waits for the next one.
  assert.equal(findSpot("salao", {positionMs: 12_450, bpm: 120, lyrics}).startMs, 16_700)
})

test("without a line within 16 beats the throw takes the next beat of the grid", () => {
  assert.deepEqual(findSpot("eco", {positionMs: 1_000, bpm: 120, gridPhaseMs: 250, lyrics}),
    {kind: "eco", startMs: 1_250, endMs: 1_750, anchor: "batida", label: null, gapMs: null, voiceAtMs: null})
  assert.equal(findSpot("eco", {positionMs: 20_000, bpm: 120, lyrics}).anchor, "batida")
  // A line that starts before the last beat keeps the window inside the line.
  const short = [{ms: 5_200, end_ms: 5_400, label: "ai"}]
  assert.deepEqual(findSpot("eco", {positionMs: 5_000, bpm: 120, lyrics: short}),
    {kind: "eco", startMs: 5_200, endMs: 5_400, anchor: "voz", label: "ai", gapMs: null, voiceAtMs: null})
})

test("the radio opens where the voice comes in, or on the next eight-beat phrase", () => {
  assert.deepEqual(findSpot("radio", {positionMs: 9_000, bpm: 120, lyrics: [{ms: 12_000, end_ms: 13_000, label: "x"}]}),
    {kind: "radio", startMs: 9_500, endMs: 12_000, anchor: "voz", label: "x", gapMs: null, voiceAtMs: null})
  // The voice is under four beats away: the radio runs to the end of the phrase instead.
  assert.deepEqual(findSpot("radio", {positionMs: 9_000, bpm: 120, gridPhaseMs: 0, lyrics: [{ms: 10_500, end_ms: 11_000, label: "x"}]}),
    {kind: "radio", startMs: 9_500, endMs: 12_000, anchor: "frase", label: null, gapMs: null, voiceAtMs: null})
})

test("a throw reads a line that has an end after its start or a located voice end", () => {
  // No end, or an end that is not after the start: nothing to hang the last syllable on.
  const loose = [{ms: 10_000, label: "sem fim"}, {ms: 11_000, end_ms: 11_000, label: "fim no começo"}]
  assert.equal(findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics: loose}).anchor, "batida")
  // Located by the voice step although Whisper gave it no length: still a line, not a beat mid-phrase.
  const located = [{ms: 10_000, voice_end_ms: 12_000, gap_ms: 1_500, label: "só a voz"}]
  assert.deepEqual(findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics: located}),
    {kind: "eco", startMs: 11_750, endMs: 12_000, anchor: "voz", label: "só a voz", gapMs: 1_500, voiceAtMs: 13_500})
  // A long line is not cut where the next one starts: the throw rides its real last beat.
  const overlap = [{ms: 10_000, end_ms: 13_000, label: "longa"}, {ms: 12_000, end_ms: 20_000, label: "por cima"}]
  assert.equal(findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics: overlap}).endMs, 13_000)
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
    toneTreble: new Node(), analyser: new Node(), input: new Node(),
    audible() { return this.playing },
    positionMs() { return this.position },
  }
  const events = []
  const fx = createOneClickFx(ctx, deck, (name, payload) => events.push(payload), () => 3.8)
  // The recording and the audio clock move together.
  const at = ms => { deck.position += ms; ctx.currentTime += ms / 1000; t.mock.timers.tick(ms) }
  return {ctx, deck, events, fx, at}
}

test("an armed echo waits for the word, opens its send on the audio clock and rings out", t => {
  const {ctx, events, fx, at} = rig(t)
  assert.deepEqual(fx.fire("eco", {lyrics}), {ok: true, state: "armed", spot: findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics})})
  const {plan, ...armed} = events.at(-1)
  assert.deepEqual(armed, {deck: "a", kind: "eco", state: "armed", waitMs: 3_500, startMs: 12_500, endMs: 13_000,
    anchor: "voz", label: "Clareia o terreiro", gapMs: null})
  assert.equal(plan.feedback, 0.45) // no located rest: a middle feedback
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
  assert.equal(fx.rack(), null, "no buses before any throw")
  fx.fire("salao", {lyrics})
  // Built when armed, a beat or more ahead, never on the landing path where the room's
  // generation would push the first throw off the word.
  assert.ok(fx.rack())
  deck.loadToken++
  at(3_400)
  assert.equal(events.at(-1).state, "off")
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

// Lines refined on the server: where the singer really stops and how long the voice rests.
const located = [
  {ms: 10_000, end_ms: 12_700, voice_end_ms: 12_900, gap_ms: 300, label: "Clareia o terreiro"},
  {ms: 13_200, end_ms: 16_600, voice_end_ms: 16_400, gap_ms: 1_600, label: "que a lua já vem"},
  {ms: 18_000, end_ms: 20_000, voice_end_ms: 20_100, gap_ms: 900, label: "ai"},
]

test("a located end moves the throw onto the last syllable and skips lines with no room for repeats", () => {
  // 300 ms of rest cannot hold a 500 ms echo: the next line, ending on its real last syllable.
  assert.deepEqual(findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics: located}),
    {kind: "eco", startMs: 16_150, endMs: 16_400, anchor: "voz", label: "que a lua já vem", gapMs: 1_600, voiceAtMs: 18_000})
  // The room needs 1.5 s: only the second line has it.
  assert.equal(findSpot("salao", {positionMs: 9_000, bpm: 120, lyrics: located}).label, "que a lua já vem")
  // Past every line that fits, refined lyrics never fall back to throwing over the singing.
  assert.equal(findSpot("salao", {positionMs: 17_000, bpm: 120, lyrics: located}), null)
})

test("the echo sizes its feedback to the rest and ducks the repeats when the voice returns", () => {
  const spot = findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics: located})
  const plan = planFor(spot, {bpm: 120})
  // Three whole beats of rest: the tail is 24 dB down when the voice comes back.
  assert.ok(Math.abs(plan.feedback - 10 ** (-24 / 60)) < 1e-9)
  assert.deepEqual(plan.repeats.slice(0, 3).map(r => [r.atMs, r.endMs]), [[16_650, 16_900], [17_150, 17_400], [17_650, 17_900]])
  assert.equal(plan.repeats[0].level, 1)
  assert.equal(plan.duckAtMs, 18_000)
  const after = plan.repeats.find(r => r.atMs >= 18_000)
  assert.ok(after.level < plan.repeats[2].level * plan.feedback * 0.5, "repeats under the returning voice are ducked")
  assert.equal(plan.tailEndMs, plan.repeats.at(-1).endMs)
  // A single beat of rest keeps the floor feedback instead of a near-silent one.
  assert.equal(planFor({...spot, gapMs: 500}, {bpm: 120}).feedback, 0.2)
})

test("a sounding throw schedules the duck on its return and resets it for the next one", t => {
  const {ctx, events, fx, at} = rig(t)
  fx.fire("eco", {lyrics: located})
  at(7_050) // lands 150 ms before 16 150
  const ret = fx.rack().echo.ret.gain.events
  assert.deepEqual(ret.at(-1).slice(0, 2), ["target", 0.8 * 0.35])
  assert.ok(Math.abs(ret.at(-1)[2] - (ctx.currentTime + (18_000 - 16_050) / 1000)) < 1e-9)
  assert.equal(events.at(-1).state, "on")
  assert.equal(events.at(-1).plan.duckAtMs, 18_000)
})

test("the radio closes over one beat with the measured level back, and opens on the beat", t => {
  const {ctx, deck, events, fx, at} = rig(t)
  fx.fire("radio", {lyrics: [{ms: 12_000, end_ms: 13_000, label: "x"}]})
  assert.equal(events.at(-1).plan.makeupDb, 3.8)
  assert.equal(events.at(-1).plan.closeEndMs, 10_000)
  at(350)
  const gain = deck.input.gain.events.filter(e => e[0] === "target")
  assert.ok(Math.abs(gain[0][1] - 10 ** (3.8 / 20)) < 1e-9, "level-matched while thin")
  assert.ok(Math.abs(gain[0][2] - (ctx.currentTime + 0.15)) < 1e-9)
  assert.deepEqual(gain[1].slice(0, 2), ["target", 1])
  assert.ok(Math.abs(gain[1][2] - (ctx.currentTime + 2.65)) < 1e-9, "back to unity on the voice's beat")
})

test("the AM band loses what the recording keeps outside 500 Hz-2.8 kHz", () => {
  const rate = 22_050, tone = hz => Float32Array.from({length: rate}, (_, i) => Math.sin(2 * Math.PI * hz * i / rate))
  assert.ok(bandGainDb(tone(1_200), rate) < 0.5, "a mid tone passes")
  assert.ok(bandGainDb(tone(80), rate) > 8.9, "a bass tone is capped at the maximum makeup")
  let seed = 1
  const noise = Float32Array.from({length: rate}, () => ((seed = (seed * 16807) % 2147483647) / 2147483647) * 2 - 1)
  const loss = bandGainDb(noise, rate)
  assert.ok(loss > 5 && loss <= 9, `white noise loses most of its energy (${loss.toFixed(1)} dB)`)
  assert.equal(bandGainDb(new Float32Array(100), rate), 0)
})

test("in refined lyrics a line the voice step could not locate is not a spot", () => {
  // The first line has no located stop (the singer carries on); the throw waits for the located one.
  const mixed = [{ms: 10_000, end_ms: 12_700, label: "sem pausa"}, located[1]]
  assert.equal(findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics: mixed}).label, "que a lua já vem")
})

test("a jump while sounding stops the effect; an armed one still re-arms on the next line", t => {
  const {deck, events, fx, at} = rig(t)
  fx.fire("eco", {lyrics: located})
  at(7_050)
  assert.equal(fx.state("eco"), "on")
  fx.moved()
  assert.equal(fx.state("eco"), "off")
  assert.equal(events.at(-1).state, "off")

  deck.position = 9_000
  fx.fire("salao", {lyrics: located})
  fx.moved()
  assert.equal(fx.state("salao"), "armed", "the armed throw finds its next spot when it lands")
})

test("moving the filter knob hands the band back to the DJ and drops the radio's makeup", t => {
  const {deck, fx, at} = rig(t)
  fx.fire("radio", {lyrics: [{ms: 12_000, end_ms: 13_000, label: "x"}]})
  at(350)
  assert.equal(fx.state("radio"), "on")
  fx.filterMoved()
  assert.equal(fx.state("radio"), "off")
  assert.deepEqual(deck.input.gain.events.at(-1).slice(0, 2), ["target", 1])
})
