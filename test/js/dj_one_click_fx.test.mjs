import assert from "node:assert/strict"
import test from "node:test"
import {audioClock} from "./fixtures/audio_clock.mjs"
import {filterCutoffHz} from "../../assets/js/dj/deck_mix.js"
import {BED_BEATS, FX_BLOCKS, REVERSO_BEATS, ROOM_MIN_GAP_MS, SUBIDA_BEATS, bandLevel, clock, createOneClickFx, findSpot, lineKey, planFor, plannedSpot, catchBeats, horizonGain, recommendedBeats, reverseSwell, sizeSpot} from "../../assets/js/dj/one_click_fx.js"
import {FX_GROUP, FX_NAMES, ONE_CLICK_FX} from "../../assets/js/dj/fx_traits.js"

// 120 BPM: one beat = 500 ms of the recording. A loop gives back one render quantum (128 frames;
// 16 ms at the fake context's 8 kHz): the browser adds it on every lap.
const QUANTUM_8K = 128 / 8000
const lyrics = [
  {ms: 10_000, end_ms: 13_000, label: "Clareia o terreiro"},
  {ms: 14_000, end_ms: 17_200, label: "que a lua já vem"},
]

test("the voice echo lands on the last beat of the next line", () => {
  assert.deepEqual(findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics}),
    {kind: "eco", startMs: 12_500, endMs: 13_000, anchor: "voz", label: "Clareia o terreiro", gapMs: null, voiceAtMs: null,
      lineFromMs: 10_000, located: false})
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
    {kind: "eco", startMs: 5_200, endMs: 5_400, anchor: "voz", label: "ai", gapMs: null, voiceAtMs: null, lineFromMs: 5_200, located: false})
})

test("the radio opens where the voice comes in, or on the next eight-beat phrase", () => {
  assert.deepEqual(findSpot("radio", {positionMs: 9_000, bpm: 120, lyrics: [{ms: 12_000, end_ms: 13_000, label: "x"}]}),
    {kind: "radio", startMs: 9_500, endMs: 12_000, anchor: "voz", label: "x", gapMs: null, voiceAtMs: null})
  // The voice is under four beats away: the radio runs to the end of the phrase instead.
  assert.deepEqual(findSpot("radio", {positionMs: 9_000, bpm: 120, gridPhaseMs: 0, lyrics: [{ms: 10_500, end_ms: 11_000, label: "x"}]}),
    {kind: "radio", startMs: 9_500, endMs: 12_000, anchor: "frase", label: null, gapMs: null, voiceAtMs: null})
})

test("Rádio keeps a repeated lyrical motif together instead of opening at its first word", () => {
  const lines = [
    {ms: 12_000, voice_end_ms: 13_900, gap_ms: 2_100, label: "Vem dançar, vem dançar"},
    {ms: 16_000, voice_end_ms: 17_000, gap_ms: 1_500, label: "Outra frase"}
  ]
  const spot = findSpot("radio", {positionMs: 9_000, bpm: 120, lyrics: lines})
  assert.deepEqual([spot.startMs, spot.endMs], [11_500, 13_900])
  assert.equal(planFor(spot, {bpm: 120}).tailEndMs, 13_900)
  // A transcript without a located stop cannot safely choose a new sung duration.
  assert.equal(findSpot("radio", {positionMs: 9_000, bpm: 120, lyrics: [{ms: 12_000, end_ms: 13_900, label: "Vem dançar, vem dançar"}]}).endMs, 12_000)
})

test("Rádio leaves a tightly connected lyric entry in its original colour", () => {
  const phrase = {ms: 12_000, voice_end_ms: 13_900, gap_ms: 200, label: "Vem dançar, vem dançar"}
  const lyrics = [phrase, {ms: 14_100, end_ms: 15_000, label: "Continuação"}]
  const spot = findSpot("radio", {positionMs: 9_000, bpm: 120, lyrics})
  assert.equal(spot.endMs, phrase.ms, "do not hold Rádio through a repeated motif without a measured exit")
})

test("a full repeated lyric motif catches a bar when the measured rest can hold it", () => {
  const line = {ms: 12_000, voice_end_ms: 14_000, gap_ms: 2_100, label: "Balança, balança, balança"}
  for (const kind of ["eco", "pingpong"]) {
    const spot = sizeSpot(findSpot(kind, {positionMs: 9_000, bpm: 120, lyrics: [line]}), {bpm: 120})
    assert.deepEqual([spot.startMs, spot.catchBeats, planFor(spot, {bpm: 120}).delayMs], [12_000, 4, 2_000])
    const shortRest = sizeSpot(findSpot(kind, {positionMs: 9_000, bpm: 120, lyrics: [{...line, gap_ms: 1_100}]}), {bpm: 120})
    assert.equal(shortRest.catchBeats, 2, "never lengthen a return into the next voice")
  }
})

test("a throw reads a line that has an end after its start or a located voice end", () => {
  // No end, or an end that is not after the start: nothing to hang the last syllable on.
  const loose = [{ms: 10_000, label: "sem fim"}, {ms: 11_000, end_ms: 11_000, label: "fim no começo"}]
  assert.equal(findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics: loose}).anchor, "batida")
  // Located by the voice step although Whisper gave it no length: still a line, not a beat mid-phrase.
  const located = [{ms: 10_000, voice_end_ms: 12_000, gap_ms: 1_500, label: "só a voz"}]
  assert.deepEqual(findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics: located}),
    {kind: "eco", startMs: 11_750, endMs: 12_000, anchor: "voz", label: "só a voz", gapMs: 1_500, voiceAtMs: 13_500, lineFromMs: 10_000, located: true})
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
  exponentialRampToValueAtTime(value, time) { this.events.push(["exp", value, time]) }
}

class Node {
  constructor() { for (const name of ["gain", "frequency", "delayTime", "threshold", "ratio", "Q", "pan"]) this[name] = new Param() }
  connect() {}
  disconnect() {}
}

function rig(t, record) {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const ctx = {
    currentTime: 100, sampleRate: 8000,
    createGain: () => new Node(), createBiquadFilter: () => new Node(), createDelay: () => new Node(),
    createDynamicsCompressor: () => new Node(), createWaveShaper: () => new Node(), createConvolver: () => new Node(), createStereoPanner: () => new Node(),
    createBuffer: (channels, length) => ({getChannelData: () => new Float32Array(length)}),
  }
  const advance = audioClock(ctx)
  const deck = {
    id: "a", loadToken: 1, bpm: 120, durationMs: 60_000, playing: true, position: 9_000,
    playbackRate: 1, el: {playbackRate: 1}, controls: {filter: 0}, hpf: new Node(), lpf: new Node(),
    toneTreble: new Node(), remixOutput: new Node(), analyser: new Node(), input: new Node(), voice: new Node(),
    audible() { return this.playing },
    positionMs() { return this.position },
  }
  const events = []
  const fx = createOneClickFx(ctx, deck, (name, payload) => events.push(payload), () => ({db: 3.8, peaks: [0.2, 0.3]}), undefined, undefined, record)
  // The recording and the audio clock move together.
  const at = ms => { deck.position += ms; advance(ms); t.mock.timers.tick(ms) }
  return {ctx, deck, events, fx, at}
}

test("an armed echo waits for the word, opens its send like a knob and rings out", t => {
  const {ctx, events, fx, at} = rig(t)
  const found = findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics})
  assert.deepEqual(fx.fire("eco", {lyrics}), {ok: true, state: "armed", spot: sizeSpot(found, {bpm: 120})})
  const {plan, ...armed} = events.at(-1)
  // Two beats from the last syllable: the recommended block when the rest is unknown.
  assert.deepEqual(armed, {deck: "a", kind: "eco", state: "armed", waitMs: 3_500, startMs: 12_500, endMs: 13_500,
    anchor: "voz", label: "Clareia o terreiro", gapMs: null, beats: 2, recommendedBeats: 2, landMs: 13_000, moveId: null})
  assert.equal(plan.feedback, 0.45) // no located rest: a middle feedback
  at(3_400) // the timer lands 150 ms ahead of the spot
  const send = fx.rack().echo.send.gain.events
  const t0 = ctx.currentTime + 0.1
  const near = (a, b) => Math.abs(a - b) < 1e-9
  const opened = send.findIndex(e => e[0] === "set" && e[1] === 0)
  // Fast onto the word (an eighth of a beat), held, then eased out over the block's second half.
  assert.ok(near(send[opened][2], t0))
  assert.deepEqual(send[opened + 1].slice(0, 2), ["ramp", 1])
  assert.ok(near(send[opened + 1][2], t0 + 0.0625))
  assert.deepEqual(send[opened + 2].slice(0, 2), ["set", 1])
  assert.ok(near(send[opened + 2][2], t0 + 0.5))
  const release = send.slice(opened + 3)
  assert.equal(release.length, 8)
  assert.ok(release.every(([op], i) => op === "ramp" && (i === 0 || release[i - 1][1] > release[i][1])), "a falling knob")
  assert.deepEqual(release.at(-1).slice(0, 2), ["ramp", 0])
  assert.ok(near(release.at(-1)[2], t0 + 1))
  assert.ok(release[3][1] > 0.6, "equal-power: still loud halfway down")
  assert.equal(fx.rack().echo.delay.delayTime.events.at(-1)[1], 0.5 - QUANTUM_8K, "a beat less the quantum the loop adds back")
  assert.equal(events.at(-1).state, "on")
  at(10_000)
  assert.equal(events.at(-1).state, "off")
  assert.equal(fx.state("eco"), "off")
})

test("holding a button picks the block: the throw lasts that many beats", t => {
  const {events, fx} = rig(t)
  fx.fire("eco", {lyrics, beats: 8})
  assert.equal(events.at(-1).endMs, 12_500 + 8 * 500)
  assert.equal(events.at(-1).beats, 8)
  assert.equal(events.at(-1).recommendedBeats, 2)
  assert.equal(events.at(-1).plan.fadeFromMs, 16_500 - 1_000, "a long block lets go over two beats")
})

test("the recommended block follows the rest, and the radio runs to the voice", () => {
  const spot = (kind, gapMs, startMs = 12_500, endMs = 13_000) => ({kind, startMs, endMs, gapMs})
  assert.equal(recommendedBeats(spot("eco", null), 120), 2)
  assert.equal(recommendedBeats(spot("eco", 1_000), 120), 1)
  assert.equal(recommendedBeats(spot("eco", 1_600), 120), 2)
  assert.equal(recommendedBeats(spot("salao", null), 120), 4)
  assert.equal(recommendedBeats(spot("salao", 1_600), 120), 2)
  // Five beats to the voice: the nearest block is four, but left alone the radio still opens on the voice.
  const radio = spot("radio", null, 9_500, 12_000)
  assert.equal(recommendedBeats(radio, 120), 4)
  assert.deepEqual(sizeSpot(radio, {bpm: 120}), {...radio, beats: 5, recommendedBeats: 4})
  assert.equal(sizeSpot(radio, {bpm: 120, beats: 8}).endMs, 13_500)
  // No block past the end of the recording, and an unknown block is not a block.
  assert.equal(sizeSpot(spot("salao", null), {bpm: 120, beats: 16, durationMs: 14_000}).endMs, 14_000)
  assert.equal(sizeSpot(spot("eco", null), {bpm: 120, beats: 3}).beats, 2)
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
  assert.deepEqual(deck.hpf.frequency.events, [])
  assert.deepEqual(fx.fire("radio", {}), {ok: true, state: "off"})
  assert.equal(events.at(-1).state, "off")
  assert.deepEqual(fx.rack().radio.wet.gain.events.at(-1).slice(0, 2), ["target", 0])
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

test("a located end hangs the throw on the voice's real stop and skips lines with no room for repeats", () => {
  // 300 ms of rest cannot hold a 500 ms echo: the next line, on its real last syllable (sizeSpot opens the echo on its words).
  assert.deepEqual(findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics: located}),
    {kind: "eco", startMs: 16_150, endMs: 16_400, anchor: "voz", label: "que a lua já vem", gapMs: 1_600, voiceAtMs: 18_000,
      lineFromMs: 13_200, located: true})
  assert.equal(findSpot("dub", {positionMs: 9_000, bpm: 120, lyrics: located}).startMs, 16_150)
  // Pressed in the line's last half beat, the echo still has its last syllable.
  assert.equal(findSpot("eco", {positionMs: 16_000, bpm: 120, lyrics: located}).startMs, 16_150)
  // The room needs 1.5 s: only the second line has it.
  assert.equal(findSpot("salao", {positionMs: 9_000, bpm: 120, lyrics: located}).label, "que a lua já vem")
  // Past every line that fits, refined lyrics never fall back to throwing over the singing.
  assert.equal(findSpot("salao", {positionMs: 17_000, bpm: 120, lyrics: located}), null)
})

test("an echo catches the words its rest holds and gives them back that far apart", () => {
  const spot = findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics: located})
  // 1.6 s of rest after a line sung for 3.2 s: half a bar of words ("lua já vem"), not the last syllable.
  const caught = sizeSpot(spot, {bpm: 120})
  assert.deepEqual([caught.startMs, caught.stopMs, caught.endMs, caught.catchBeats, caught.beats, caught.recommendedBeats],
    [15_400, 16_400, 16_462.5, 2, 2, 2])
  const plan = planFor(caught, {bpm: 120})
  // The send is open on the words and shut an eighth of a beat after the voice stops: the band in the rest is not caught.
  assert.deepEqual([plan.attackMs, plan.fadeFromMs, plan.delayMs, plan.catchBeats], [15.625, 16_400, 1_000, 2])
  // The first repeat sings the words whole in the rest, where the voice stopped; the next one a half bar on.
  assert.deepEqual(plan.repeats.slice(0, 2).map(r => [r.atMs, r.endMs, r.level]), [[16_400, 17_462.5, 1], [17_400, 18_462.5, 0.2]])
  assert.ok(plan.repeats[0].endMs <= spot.voiceAtMs, "the first repeat is over before the voice is back")
  assert.equal(plan.duckAtMs, 18_000)
  assert.ok(plan.repeats.filter(r => r.atMs >= 18_000).every(r => r.level < 0.2 * plan.feedback * 0.5), "repeats under the returning voice are ducked")
  assert.equal(plan.tailEndMs, plan.repeats.at(-1).endMs)
  // A long throw takes the bar when the rest holds it; here it holds half a bar, so the long one rings longer instead.
  const long = sizeSpot({...spot, lush: true}, {bpm: 120})
  assert.equal(long.catchBeats, 2)
  assert.equal(planFor(long, {bpm: 120}).feedback, 0.45)
  assert.equal(sizeSpot({...spot, lush: true, gapMs: 2_100}, {bpm: 120}).catchBeats, 4)
  // A hand's block is how much it catches, up to a bar; fired late, only what is still ahead of the needle.
  assert.deepEqual([1, 2, 4, 8, 16].map(beats => sizeSpot(spot, {bpm: 120, beats}).catchBeats), [1, 2, 4, 4, 4])
  assert.equal(sizeSpot(spot, {bpm: 120, beats: 4, earliestMs: 15_000}).catchBeats, 2)
  assert.equal(sizeSpot(spot, {bpm: 120, beats: 4, earliestMs: 15_500}).catchBeats, 1)
  // Under a beat left: what is still ahead, repeated on the beat.
  const late = sizeSpot(spot, {bpm: 120, earliestMs: 16_000})
  assert.deepEqual([late.startMs, late.catchBeats, planFor(late, {bpm: 120}).delayMs], [16_000, 1, 500])
  // A short line is caught from its first word (a sixteenth early for the consonant), the repeats still on the count.
  const ai = sizeSpot(findSpot("eco", {positionMs: 17_000, bpm: 120, lyrics: [{ms: 19_400, voice_end_ms: 19_700, gap_ms: 2_000, label: "ai"}]}), {bpm: 120})
  assert.deepEqual([ai.startMs, ai.catchBeats], [19_400 - 31.25, 1])
})

test("a throw Auto sizes lets go before the voice is back; a hand's block is the hand's", () => {
  const dub = {kind: "dub", anchor: "voz", startMs: 16_150, endMs: 16_400, gapMs: 600, voiceAtMs: 17_000, lush: true}
  // Two beats from the last syllable would still be open at 17.15 s: it shuts an eighth of a beat before the voice.
  assert.equal(sizeSpot(dub, {bpm: 120}).endMs, 17_000 - 62.5)
  assert.equal(sizeSpot({...dub, kind: "salao"}, {bpm: 120}).endMs, 17_000 - 62.5)
  assert.equal(sizeSpot(dub, {bpm: 120, beats: 4}).endMs, 18_150, "the DJ held four beats")
  // However short the rest, the send is open on the syllable itself.
  assert.equal(sizeSpot({...dub, voiceAtMs: 16_160}, {bpm: 120}).endMs, 16_150 + 62.5)
})

test("the echo's voice band has no bump at its corners: no lap returns more than its feedback", t => {
  const {fx} = rig(t)
  fx.fire("eco", {lyrics})
  fx.fire("dub", {lyrics})
  for (const corner of [fx.rack().echo.low, fx.rack().echo.high, fx.rack().dub.low, fx.rack().dub.high]) assert.equal(corner.Q.value, -3.01)
})

test("catchBeats: the most of a bar, half a bar or a beat that is sung and that the rest holds", () => {
  const at = (sungBeats, restBeats, lush = false) =>
    catchBeats({startMs: 0, stopMs: 10_000, lineFromMs: 10_000 - sungBeats * 500, gapMs: restBeats == null ? null : restBeats * 500, lush}, 500)
  assert.equal(at(8, 8), 2, "a short throw catches half a bar at most")
  assert.equal(at(8, 8, true), 4)
  assert.equal(at(8, 3.75, true), 4, "a sixteenth of slack on the measured rest")
  assert.equal(at(8, 3.5, true), 2)
  assert.equal(at(1.5, 8, true), 1, "no more than was sung")
  assert.equal(at(8, 1), 1)
  assert.equal(at(8, 0.8), 1, "the floor: a beat")
  assert.equal(at(8, null), 1, "no measured rest: a beat")
})

test("a sounding throw schedules the duck on its return and resets it for the next one", t => {
  const {ctx, events, fx, at} = rig(t)
  fx.fire("eco", {lyrics: located})
  at(6_250) // lands 150 ms before 15 400, where it catches "lua já vem"
  const ret = fx.rack().echo.ret.gain.events
  assert.deepEqual(ret.at(-1).slice(0, 2), ["exp", 1.4 * 0.01])
  assert.ok(Math.abs(ret.at(-1)[2] - (ctx.currentTime + (18_000 - 15_250) / 1000)) < 1e-9)
  assert.equal(events.at(-1).state, "on")
  assert.equal(events.at(-1).plan.duckAtMs, 18_000)
})

test("the radio brings in the measured AM band and fades it out onto the voice", t => {
  const {ctx, deck, events, fx, at} = rig(t)
  fx.fire("radio", {lyrics: [{ms: 12_000, end_ms: 13_000, label: "x"}]})
  assert.equal(events.at(-1).plan.makeupDb, 3.8)
  assert.equal(events.at(-1).plan.closeEndMs, 10_000)
  assert.equal(events.at(-1).plan.openFromMs, 11_500)
  at(350)
  const near = (a, b) => Math.abs(a - b) < 1e-9
  assert.equal(fx.rack().radio.high.frequency.value, 4200)
  const gain = fx.rack().radio.wet.gain.events
  const level = 0.30 * 10 ** (3.8 / 20)
  const start = ctx.currentTime + 0.15
  const ramps = gain.filter(e => e[0] === "ramp")
  assert.equal(ramps.length, 16)
  assert.ok(ramps[0][1] < level * 0.05, "the first eighth of the attack is gentle")
  assert.ok(near(ramps[3][1], level / 2) && near(ramps[3][2], start + 0.25))
  assert.ok(near(ramps[7][1], level) && near(ramps[7][2], start + 0.5))
  assert.ok(near(ramps[11][1], level / 2) && near(ramps[11][2], start + 2.25))
  assert.ok(ramps[14][1] < level * 0.05, "the last eighth of the release is gentle")
  assert.deepEqual(ramps.at(-1).slice(0, 2), ["ramp", 0])
  assert.ok(near(ramps.at(-1)[2], start + 2.5))
  assert.equal(deck.lpf.frequency.events.at(-1)[1], 20_000)
  assert.deepEqual(deck.input.gain.events, [])
})

test("a short radio gesture uses a third of the block for each smooth edge", () => {
  const spot = {kind: "radio", startMs: 10_000, endMs: 11_200}
  const plan = planFor(spot, {bpm: 120})
  assert.deepEqual([plan.closeEndMs, plan.openFromMs, plan.tailEndMs], [10_400, 10_800, 11_200])
})

test("the AM band loses what the recording keeps outside 500 Hz-4.2 kHz", () => {
  const rate = 22_050, tone = hz => Float32Array.from({length: rate}, (_, i) => Math.sin(2 * Math.PI * hz * i / rate))
  assert.ok(bandLevel(tone(1_200), rate).db < 0.5, "a mid tone passes")
  assert.ok(bandLevel(tone(80), rate).db === 6, "a bass tone is capped at the maximum makeup")
  let seed = 1
  const noise = Float32Array.from({length: rate}, () => ((seed = (seed * 16807) % 2147483647) / 2147483647) * 2 - 1)
  const loss = bandLevel(noise, rate).db
  assert.ok(loss > 3 && loss <= 6, `white noise loses most of its energy (${loss.toFixed(1)} dB)`)
  assert.equal(bandLevel(new Float32Array(100), rate).db, 0)
})

test("in refined lyrics a line the voice step could not locate is not a spot", () => {
  // The first line has no located stop (the singer carries on); the throw waits for the located one.
  const mixed = [{ms: 10_000, end_ms: 12_700, label: "sem pausa"}, located[1]]
  assert.equal(findSpot("eco", {positionMs: 9_000, bpm: 120, lyrics: mixed}).label, "que a lua já vem")
})

test("a jump while sounding stops the effect; an armed one still re-arms on the next line", t => {
  const {deck, events, fx, at} = rig(t)
  fx.fire("eco", {lyrics: located})
  at(6_250)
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
  assert.deepEqual(fx.rack().radio.wet.gain.events.at(-1).slice(0, 2), ["target", 0])
})

test("a cancel mid-fade holds where the knob is instead of jumping back up a step", t => {
  const {ctx, fx, at} = rig(t)
  fx.fire("eco", {lyrics})
  at(3_400) // lands
  at(600) // 0.6 s into the send's release
  const send = fx.rack().echo.send.gain
  send.value = 0.4 // where the release stands now
  fx.fire("eco", {})
  assert.deepEqual(send.events.slice(-3).map(e => e.slice(0, 3)),
    [["cancel", ctx.currentTime], ["set", 0.4, ctx.currentTime], ["target", 0, ctx.currentTime]])
})

test("a cancel during the radio's opening sweep eases on from where the band is", t => {
  const {ctx, deck, fx, at} = rig(t)
  fx.fire("radio", {lyrics: [{ms: 12_000, end_ms: 13_000, label: "x"}]})
  at(350) // lands
  at(2_050) // into the last beat's sweep
  const wet = fx.rack().radio.wet.gain
  wet.value = 0.23
  fx.fire("radio", {})
  assert.deepEqual(wet.events.slice(-3).map(e => e.slice(0, 3)),
    [["cancel", ctx.currentTime], ["set", 0.23, ctx.currentTime], ["target", 0, ctx.currentTime]])
  assert.deepEqual(deck.hpf.frequency.events, [])
})

test("the room's decay is measured on the record, so it stretches with the deck's rate", () => {
  const spot = {kind: "salao", startMs: 10_000, endMs: 11_000, gapMs: null, voiceAtMs: null}
  assert.equal(planFor(spot, {bpm: 120, rate: 1.1}).rt60Ms, planFor(spot, {bpm: 120}).rt60Ms * 1.1)
})

// 120 BPM: a phrase is 8 beats = 4 s.
const chorus = [
  {ms: 10_000, end_ms: 12_000, label: "Olha a lua"},
  {ms: 13_000, end_ms: 15_000, label: "Vem dançar, morena!"},
  {ms: 20_000, end_ms: 22_000, label: "Olha a lua"},
  {ms: 24_000, end_ms: 26_000, label: "vem dançar morena"},
]

test("plateia picks the next line the song sings twice, a hair before the voice", () => {
  // From 12.5 s the next line (13 s) is a chorus line: "Vem dançar, morena!" comes back at 24 s.
  assert.deepEqual(findSpot("plateia", {positionMs: 12_500, bpm: 120, lyrics: chorus}),
    {kind: "plateia", startMs: 12_937.5, endMs: 15_000, anchor: "voz", label: "Vem dançar, morena!", gapMs: null, voiceAtMs: null})
  // A one-off line is still taken when no chorus line is near.
  const once = [{ms: 10_000, end_ms: 12_000, label: "Só uma vez"}]
  assert.equal(findSpot("plateia", {positionMs: 9_000, bpm: 120, lyrics: once}).label, "Só uma vez")
  assert.equal(findSpot("plateia", {positionMs: 0, bpm: 120, lyrics: [{ms: 20_000, end_ms: 22_000, label: "longe"}]}), null)
  // Left alone it covers its whole line; a picked block overrides.
  const spot = findSpot("plateia", {positionMs: 12_500, bpm: 120, lyrics: chorus})
  assert.equal(sizeSpot(spot, {bpm: 120}).endMs, 15_000)
  assert.equal(sizeSpot(spot, {bpm: 120, beats: 8}).endMs, 12_937.5 + 4_000)
})

test("plateia leaves the voice band partially present and restores it before the line ends", t => {
  const {ctx, deck, events, fx, at} = rig(t)
  deck.position = 12_500
  assert.equal(fx.fire("plateia", {lyrics: chorus}).ok, true)
  assert.deepEqual(fx.fire("plateia", {lyrics: []}).state, "off", "a second press cancels")
  assert.equal(fx.fire("plateia", {lyrics: [{ms: 40_000, end_ms: 42_000, label: "longe"}]}).reason, "sem-linha")
  fx.fire("plateia", {lyrics: chorus})
  at(300) // lands 150 ms ahead of 12 937.5
  const near = (a, b) => Math.abs(a - b) < 1e-6
  const dip = deck.voice.gain.events.filter(e => e[0] !== "cancel")
  const t0 = ctx.currentTime + (12_937.5 - deck.position) / 1000
  assert.deepEqual(dip.map(e => e.slice(0, 2)), [["set", 0], ["ramp", -6], ["set", -6], ["ramp", 0]])
  assert.ok(near(dip[0][2], t0) && near(dip[1][2], t0 + 0.0625) && near(dip[2][2], t0 + 1.5625) && near(dip[3][2], t0 + 2.0625))
  assert.equal(events.at(-1).state, "on")
  fx.fire("plateia", {lyrics: chorus})
  assert.deepEqual(deck.voice.gain.events.at(-1).slice(0, 2), ["target", 0], "a cancel lets the voice back")
})

test("subida ends its climb on the next phrase downbeat with room for the whole block", () => {
  // From 9 s with 4 beats: the first phrase downbeat at least 2 s ahead is 12 s.
  assert.deepEqual(findSpot("subida", {positionMs: 9_000, bpm: 120}),
    {kind: "subida", startMs: 10_000, endMs: 12_000, anchor: "frase", label: null, gapMs: null, voiceAtMs: null})
  // Eight beats need 4 s: the downbeat after 13.12 s is 16 s.
  assert.deepEqual([12_000, 16_000], (({startMs, endMs}) => [startMs, endMs])(findSpot("subida", {positionMs: 9_000, bpm: 120, beats: 8})))
  const spot = findSpot("subida", {positionMs: 9_000, bpm: 120, beats: 8})
  assert.deepEqual(sizeSpot(spot, {bpm: 120, beats: 8}), {...spot, beats: 8, recommendedBeats: 4})
})

test("subida climbs the high-pass and snaps open on the one; it takes the filter from the radio", t => {
  const {ctx, deck, events, fx, at} = rig(t)
  fx.fire("radio", {lyrics: [{ms: 12_000, end_ms: 13_000, label: "x"}]})
  fx.fire("subida", {})
  assert.equal(fx.state("radio"), "off", "one filter effect at a time")
  assert.equal(events.at(-1).kind, "subida")
  assert.equal(events.at(-1).plan.topHz, 1200)
  at(850) // lands 150 ms ahead of 10 s
  const {filter, dry, wet} = fx.rack().subida, t0 = ctx.currentTime + 0.15
  assert.deepEqual(filter.frequency.events.slice(-2).map(e => e.slice(0, 2)), [["set", 80], ["exp", 1200]])
  assert.ok(Math.abs(filter.frequency.events.at(-1)[2] - (t0 + 2)) < 1e-6)
  for (const [param, on, rest] of [[dry.gain, 0, 1], [wet.gain, 1, 0]]) {
    const [start, end] = param.events.slice(-2)
    assert.deepEqual([start[1], end[1]], [on, rest])
    assert.ok(Math.abs(start[2] - (t0 + 2)) < 1e-6 && end[2] - start[2] <= 0.001001)
  }
  assert.deepEqual(deck.hpf.frequency.events, [], "the DJ's high-pass stays warm throughout")
  fx.filterMoved()
  assert.deepEqual([dry, wet].map(n => n.gain.events.at(-1).slice(0, 2)), [["target", 1], ["target", 0]])
  assert.equal(fx.state("subida"), "off", "the DJ's filter knob takes the band back")
})

test("ping-pong throws like the echo, its repeats crossing between two delays a beat apart", t => {
  const {events, fx, at} = rig(t)
  fx.fire("pingpong", {lyrics})
  const {plan} = events.at(-1)
  assert.equal(plan.feedback, 0.45)
  assert.equal(plan.repeats[0].atMs, 13_000)
  at(3_400)
  const pp = fx.rack().pingpong
  assert.equal(pp.left.delayTime.events.at(-1)[1], 0.5 - QUANTUM_8K / 2, "the two hops share the quantum")
  assert.equal(pp.right.delayTime.events.at(-1)[1], 0.5 - QUANTUM_8K / 2)
  assert.equal(pp.toRight.gain.events.at(-1)[1], 0.45)
  assert.equal(pp.panLeft.pan.value, -0.85)
  assert.equal(pp.panRight.pan.value, 0.85)
  assert.ok(pp.send.gain.events.some(e => e[0] === "ramp" && e[1] === 1), "the send opens on the word")
  assert.equal(events.at(-1).state, "on")
  fx.fire("pingpong", {lyrics})
  assert.equal(fx.state("pingpong"), "off")
})

test("ping-pong catches the same words as the echo and bounces them that far apart", t => {
  const {events, fx, at} = rig(t)
  fx.fire("pingpong", {lyrics: located})
  const {plan, startMs, endMs} = events.at(-1)
  assert.deepEqual([startMs, endMs, plan.catchBeats, plan.delayMs], [15_400, 16_462.5, 2, 1_000])
  at(6_250)
  const pp = fx.rack().pingpong
  for (const side of [pp.left, pp.right]) assert.equal(side.delayTime.events.at(-1)[1], 1 - QUANTUM_8K / 2, "each hop is the half bar it caught")
  assert.equal(events.at(-1).state, "on")
  // The next throw starts on the other ear.
  assert.deepEqual([pp.panLeft.pan.events.at(-1)[1], pp.panRight.pan.events.at(-1)[1]], [-0.85, 0.85])
  at(4_000) // 19.25 s: the first tail still rings; a press ends it, the next arms on "ai", caught from 19.6 s
  fx.fire("pingpong", {lyrics: located})
  fx.fire("pingpong", {lyrics: located})
  at(300)
  assert.equal(events.at(-1).state, "on", JSON.stringify(events.at(-1)))
  assert.deepEqual([pp.panLeft.pan.events.at(-1)[1], pp.panRight.pan.events.at(-1)[1]], [0.85, -0.85])
})

test("a planned band move sounds where the roteiro put it, moved up to the needle when it is late", () => {
  const at = {positionMs: 30_000, bpm: 120, durationMs: 60_000}
  assert.deepEqual(plannedSpot("subida", {fromMs: 32_000, landMs: 34_000}, at),
    {kind: "subida", startMs: 32_000, endMs: 34_000, anchor: "frase", label: null, gapMs: null, voiceAtMs: null})
  // The radio may start late: from where the needle is, still opening on the voice.
  assert.deepEqual(plannedSpot("radio", {fromMs: 28_000, landMs: 34_000, label: "voz"}, at),
    {kind: "radio", startMs: 30_120, endMs: 34_000, anchor: "voz", label: "voz", gapMs: null, voiceAtMs: null})
  assert.equal(plannedSpot("subida", {fromMs: 28_000, landMs: 30_400}, at), null, "under a beat left: nothing to play")
  assert.equal(plannedSpot("subida", {fromMs: 32_000, landMs: 34_000}, {...at, bpm: 0}), null)
})

test("a move of the roteiro carries its id on every report, and an off says why", t => {
  const {deck, events, fx, at} = rig(t)
  const move = {id: "subida@12000", fromMs: 10_000, landMs: 12_000, label: null}
  assert.equal(fx.fire("subida", {move}).ok, true)
  assert.deepEqual([events.at(-1).state, events.at(-1).moveId, events.at(-1).landMs], ["armed", "subida@12000", 12_000])
  assert.deepEqual(fx.fire("subida", {move}), {ok: false, reason: "ocupado"}, "asked twice, Auto never cancels its own move")
  assert.equal(fx.state("subida"), "armed")
  at(900)
  assert.deepEqual([events.at(-1).state, events.at(-1).moveId], ["on", "subida@12000"])
  at(2_200)
  assert.deepEqual(events.at(-1), {deck: "a", kind: "subida", state: "off", reason: "done", moveId: "subida@12000"})

  deck.position = 9_000
  fx.fire("radio", {lyrics: [{ms: 12_000, end_ms: 13_000, label: "x"}]})
  fx.fire("radio")
  assert.deepEqual(events.at(-1), {deck: "a", kind: "radio", state: "off", reason: "hand", moveId: null})
  fx.fire("subida", {move: {...move, id: "s2", fromMs: 14_000, landMs: 16_000}})
  fx.filterMoved()
  assert.deepEqual([events.at(-1).reason, events.at(-1).moveId], ["filter", "s2"])
  fx.fire("subida", {move: {...move, id: "s3", fromMs: 14_000, landMs: 16_000}})
  fx.reset()
  assert.deepEqual([events.at(-1).reason, events.at(-1).moveId], ["reset", "s3"])
})

test("a seek hands an armed move of the roteiro back to Auto instead of looking for another spot", t => {
  const {deck, events, fx} = rig(t)
  fx.fire("subida", {move: {id: "subida@12000", fromMs: 10_000, landMs: 12_000, label: null}})
  deck.position = 20_000
  fx.moved()
  assert.equal(fx.state("subida"), "off")
  assert.deepEqual([events.at(-1).state, events.at(-1).reason, events.at(-1).moveId], ["off", "moved", "subida@12000"])
})

test("the radio keeps a high-pass the DJ had closed further than its own band", t => {
  const {deck, fx, at} = rig(t)
  deck.controls.filter = 0.9 // the knob deep into the high-pass, above the radio's 500 Hz
  fx.fire("radio", {lyrics: [{ms: 12_000, end_ms: 13_000, label: "x"}]})
  at(500)
  assert.deepEqual(deck.hpf.frequency.events, [], "the return is fed downstream of the DJ's filter")
  assert.equal(deck.controls.filter, 0.9)
})

test("the numbers and names the booth and the roteiro share come from here", () => {
  assert.equal(ROOM_MIN_GAP_MS, 1_500)
  assert.equal(SUBIDA_BEATS, 4)
  assert.deepEqual(Object.keys(FX_NAMES).sort(), [...ONE_CLICK_FX].sort())
  assert.deepEqual(Object.keys(FX_GROUP).sort(), [...ONE_CLICK_FX].sort())
  assert.equal(lineKey("  Vem, DANÇAR!  "), "vem dançar")
  assert.deepEqual([clock(0), clock(65_400), clock(-5), clock(undefined)], ["0:00", "1:05", "0:00", "0:00"])
})

// The remix layer: where each new effect falls and what it will sound like (120 BPM, beat = 500 ms).
test("a band block from a hand ends on the next phrase downbeat with room for its whole length", () => {
  for (const kind of ["jato", "varredura", "tremolo", "repete"]) {
    const spot = findSpot(kind, {positionMs: 9_000, bpm: 120, gridPhaseMs: 0})
    // The phrase grid is 8 beats (4 s): the block's end is the first downbeat that leaves room for it.
    assert.equal(spot.endMs % 4_000, 0, kind)
    assert.equal(spot.endMs - spot.startMs, BED_BEATS[kind] * 500, kind)
    assert.ok(spot.startMs >= 9_120, kind)
    assert.equal(spot.anchor, "frase")
  }
  // A hand can hold the button for another block.
  const long = findSpot("varredura", {positionMs: 9_000, bpm: 120, beats: 16})
  assert.equal(long.endMs - long.startMs, 8_000)
})

test("a planned band block of the roteiro keeps the place and length the roteiro gave it", () => {
  for (const kind of ["jato", "varredura", "tremolo", "repete"]) {
    const spot = sizeSpot(plannedSpot(kind, {fromMs: 20_000, landMs: 26_000}, {positionMs: 10_000, bpm: 120}), {bpm: 120})
    assert.deepEqual([spot.startMs, spot.endMs, spot.beats], [20_000, 26_000, 12], kind)
  }
})

test("dub throws the whole band on dotted eighths and rings longer than the voice echo", () => {
  const spot = sizeSpot({kind: "dub", startMs: 10_000, endMs: 10_500, gapMs: 1_500, voiceAtMs: 12_000}, {bpm: 120})
  assert.equal(spot.beats, 2)
  const plan = planFor(spot, {bpm: 120})
  assert.equal(plan.delayMs, 375)
  assert.deepEqual(plan.repeats.slice(0, 3).map(r => r.atMs), [10_375, 10_750, 11_125])
  // The voice comes back at 12 s: from there the repeats duck under it.
  assert.ok(plan.repeats.find(r => r.atMs >= 12_000).level < plan.repeats[2].level * 0.62)
  const eco = planFor(sizeSpot({...spot, kind: "eco"}, {bpm: 120}), {bpm: 120})
  assert.ok(plan.tailEndMs > eco.tailEndMs, `${plan.tailEndMs} > ${eco.tailEndMs}`)
  assert.ok(plan.lowHz < 300 && plan.highHz > 4000)
})

test("a long throw keeps its send open a bar and its repeats ringing past a short rest", () => {
  const short = {kind: "eco", startMs: 10_000, endMs: 10_500, gapMs: 600, voiceAtMs: 11_100}
  const roomy = {...short, gapMs: 2_000, voiceAtMs: 12_500}
  assert.equal(sizeSpot(roomy, {bpm: 120}).beats, 2)
  assert.equal(sizeSpot({...roomy, lush: true}, {bpm: 120}).beats, 4)
  assert.equal(sizeSpot({...short, lush: true}, {bpm: 120}).beats, 2)
  const plain = planFor(sizeSpot(short, {bpm: 120}), {bpm: 120}), lush = planFor(sizeSpot({...short, lush: true}, {bpm: 120}), {bpm: 120})
  assert.ok(lush.feedback >= 0.45 && lush.feedback > plain.feedback)
  assert.ok(lush.repeats.length > plain.repeats.length)
})

test("jato sweeps once across its block; varredura swings in whole cycles that end open", () => {
  const jato = planFor({kind: "jato", startMs: 20_000, endMs: 24_000}, {bpm: 120})
  assert.equal(jato.periodMs, 4_000)
  assert.ok(jato.baseMs > 0 && jato.depthMs > jato.baseMs && jato.feedback < 0.7)
  assert.equal(jato.tailEndMs, 24_000)
  const sweep = planFor({kind: "varredura", startMs: 20_000, endMs: 24_000}, {bpm: 120})
  // Four beats per cycle: two cycles over eight beats.
  assert.deepEqual([sweep.cycles, sweep.cycleMs], [2, 2_000])
  assert.ok(sweep.lowHz < 500 && sweep.highHz >= 6_000 && sweep.q > 1)
})

test("repete plays its slice 2 or 4 times in all, whatever block a hand holds", () => {
  assert.equal(BED_BEATS.repete, 4)
  const counted = {}
  for (const beats of FX_BLOCKS) {
    const spot = sizeSpot(findSpot("repete", {positionMs: 9_000, bpm: 120, beats}), {bpm: 120, beats})
    const plan = planFor(spot, {bpm: 120})
    counted[beats] = [plan.sliceMs / 500, plan.plays]
    assert.ok([2, 4].includes(plan.plays), `${beats} beats: ${plan.plays} plays`)
    assert.equal(plan.plays * plan.sliceMs, spot.endMs - spot.startMs, "the plays fill the block exactly")
    assert.deepEqual([plan.captureEndMs, plan.repeats, plan.tailEndMs], [spot.startMs + plan.sliceMs, plan.plays - 1, spot.endMs])
  }
  assert.deepEqual(counted, {1: [0.5, 2], 2: [0.5, 4], 4: [1, 4], 8: [2, 4], 16: [4, 4]})
  // Auto names its slice: one bar as a beat four times, or two beats twice.
  const bar = slice => planFor(sizeSpot(plannedSpot("repete", {fromMs: 20_000, landMs: 22_000, sliceBeats: slice}, {positionMs: 10_000, bpm: 120}), {bpm: 120}), {bpm: 120})
  assert.deepEqual([bar(1).sliceMs, bar(1).plays, bar(2).sliceMs, bar(2).plays], [500, 4, 1_000, 2])
  // A block cut short (the record ends, the needle is already past its start) has no count to keep.
  assert.equal(planFor({kind: "repete", startMs: 20_100, endMs: 22_000, sliceBeats: 1}, {bpm: 120}).plays, 0)
  assert.equal(planFor({kind: "repete", startMs: 20_000, endMs: 20_700}, {bpm: 120}).plays, 0)
})

// The remix layer's sound: what each effect schedules on the deck, and how it lets go.
function remixRig(t, {taken = () => false, rate = 1} = {}) {
  const {ctx, deck, at} = rig(t)
  deck.dry = new Node()
  deck.dry.gain.value = 1
  deck.lpf.Q.value = 1
  deck.playbackRate = rate
  const events = []
  const fx = createOneClickFx(ctx, deck, (name, payload) => events.push(payload), () => ({db: 0, peaks: []}), taken)
  return {ctx, deck, events, fx, at}
}
// [op, value, seconds after t0] without the cancels, rounded to the tenth of a millisecond.
const timeline = (param, t0) => param.events.filter(e => e[0] !== "cancel")
  .map(([op, value, time]) => [op, Math.round(value * 1e6) / 1e6, Math.round((time - t0) * 1e4) / 1e4])
const lastOps = (param, n = 3) => param.events.slice(-n).map(e => e.slice(0, 2))
const block = (fromMs, landMs) => ({move: {id: `m@${landMs}`, fromMs, landMs, label: null}})

for (const kind of ["eco", "salao", "radio", "jato"]) {
  test(kind + " can still be cancelled after its wall deadline during an interruption", t => {
    const {fx, events, at} = remixRig(t)
    assert.ok(fx.fire(kind, {lyrics}).ok)
    at(events.at(-1).waitMs - 150)
    at(200)
    assert.equal(fx.state(kind), "on")
    t.mock.timers.tick(60000) // page timers advance, audio does not
    assert.equal(fx.state(kind), "on")
    fx.moved()
    at(12000)
    assert.deepEqual(events.filter(e => e.state === "off").map(e => e.reason), ["moved"])
  })
}

test("only the remaining audio time finishes a resumed block", t => {
  const {fx, events, at} = remixRig(t)
  fx.fire("jato", block(10000, 14000))
  at(850)
  at(1150)
  t.mock.timers.tick(60000)
  at(2950)
  assert.equal(fx.state("jato"), "on")
  at(100)
  assert.equal(events.at(-1).reason, "done")
})

test("dub rings on its own bus: dotted-eighth delay, the whole band in the loop, ducked when the voice returns", t => {
  const {ctx, events, fx, at} = remixRig(t)
  fx.fire("eco", {lyrics: located})
  fx.fire("dub", {lyrics: located})
  assert.deepEqual([fx.state("eco"), fx.state("dub")], ["armed", "armed"], "the echo and the dub are two buses")
  at(6_250) // the echo lands on the words it catches (15 400)
  at(800) // the needle is 100 ms before the dub's 16 150
  const bus = fx.rack().dub, t0 = ctx.currentTime + 0.1
  assert.notEqual(bus, fx.rack().echo)
  assert.deepEqual([bus.low.frequency.value, bus.high.frequency.value], [250, 4500])
  assert.deepEqual(timeline(bus.delay.delayTime, t0).at(-1).slice(0, 2), ["set", 0.375 - QUANTUM_8K])
  assert.deepEqual(timeline(bus.feedback.gain, t0).at(-1).slice(0, 2), ["set", 0.62])
  // Two beats of send from the last syllable: up in an eighth of a beat, down over the second beat.
  const send = timeline(bus.send.gain, t0)
  assert.deepEqual(send.slice(0, 3), [["set", 0, 0], ["ramp", 1, 0.0625], ["set", 1, 0.5]])
  assert.deepEqual(send.at(-1), ["ramp", 0, 1])
  // The voice is back at 18 s: the return falls to 40% there.
  assert.deepEqual(timeline(bus.ret.gain, t0).slice(-2), [["set", 0.75, -0.1], ["target", 0.3, 1.85]])
  assert.equal(events.at(-1).state, "on")
  assert.equal(fx.rack().echo.delay.delayTime.events.at(-1)[1], 1 - QUANTUM_8K, "the voice echo keeps its half bar")
  at(400)
  bus.send.gain.value = 0.9
  fx.fire("dub", {})
  assert.deepEqual(lastOps(bus.send.gain), [["cancel", ctx.currentTime], ["set", 0.9], ["target", 0]])
  assert.equal(fx.state("eco"), "on", "cancelling the dub leaves the echo ringing")
})

test("destroy releases the Jato return filters along with its delay", t => {
  const {ctx, fx} = remixRig(t)
  const filters = t.mock.method(ctx, "createBiquadFilter")
  fx.fire("jato", block(10_000, 14_000))
  const cuts = filters.mock.calls.map(({result}) => result)
    .filter(node => node.type === "highpass" && node.frequency.value === 260)
  assert.equal(cuts.length, 2)
  const releases = cuts.map(node => t.mock.method(node, "disconnect"))
  fx.destroy()
  for (const release of releases) assert.equal(release.mock.callCount(), 1)
})

test("jato combs the band with a delay that sweeps once up and back across the block", t => {
  const {ctx, events, fx, at} = remixRig(t)
  assert.equal(fx.fire("jato", block(10_000, 14_000)).ok, true)
  assert.ok(fx.rack().jato, "the bus is built when armed")
  at(850)
  const bus = fx.rack().jato, t0 = ctx.currentTime + 0.15
  // The comb and the resonance loop move together: 3 ms → 6.5 ms at the middle → 3 ms.
  for (const delay of [bus.delay, bus.loop]) {
    assert.deepEqual(timeline(delay.delayTime, t0).slice(-3), [["set", 0.003, 0], ["ramp", 0.0065, 2], ["ramp", 0.003, 4]])
  }
  assert.equal(bus.feedback.gain.events.at(-1)[1], 0.45)
  assert.equal(bus.ret.gain.events.at(-1)[1], 0.65)
  const send = timeline(bus.send.gain, t0)
  assert.deepEqual(send.slice(0, 3), [["set", 0, 0], ["ramp", 1, 0.0625], ["set", 1, 3]])
  assert.deepEqual(send.at(-1), ["ramp", 0, 4])
  assert.deepEqual([events.at(-1).state, events.at(-1).durationMs], ["on", 4_150])
  at(2_000)
  bus.send.gain.value = 1
  fx.fire("jato", {})
  assert.deepEqual(lastOps(bus.send.gain), [["cancel", ctx.currentTime], ["set", 1], ["target", 0]])
  assert.equal(fx.state("jato"), "off")
})

test("varredura swings the low-pass closed and open in whole cycles, resonant, and gives the filter back", t => {
  const {ctx, deck, fx, at} = remixRig(t)
  fx.fire("varredura", {}) // a hand: eight beats ending on the phrase downbeat at 16 s
  at(2_850)
  const t0 = ctx.currentTime + 0.15
  assert.deepEqual(timeline(deck.lpf.frequency, t0),
    [["set", 20_000, 0], ["exp", 380, 1], ["exp", 7_000, 2], ["exp", 380, 3], ["exp", 20_000, 4]])
  assert.deepEqual(timeline(deck.lpf.Q, t0), [["target", 6, 0], ["target", 1, 4]])
  assert.equal(deck.hpf.frequency.events.length, 0, "the high-pass is not its business")
  at(1_000)
  deck.lpf.frequency.value = 900
  deck.lpf.Q.value = 6
  fx.fire("varredura", {})
  assert.deepEqual(lastOps(deck.lpf.frequency), [["cancel", ctx.currentTime], ["set", 900], ["target", 20_000]])
  assert.deepEqual(lastOps(deck.lpf.Q), [["cancel", ctx.currentTime], ["set", 6], ["target", 1]])
})

test("varredura never opens further than the DJ's own low-pass, and the filter knob takes it back", t => {
  const {ctx, deck, fx, at} = remixRig(t)
  deck.controls.filter = -0.3
  const own = filterCutoffHz(-0.3)
  assert.ok(own > 380 && own < 7_000, `the knob sits inside the swing: ${own}`)
  fx.fire("varredura", {})
  at(2_850)
  const cut = timeline(deck.lpf.frequency, ctx.currentTime + 0.15).map(e => e[1])
  assert.deepEqual(cut, [own, 380, own, 380, own].map(hz => Math.round(hz * 1e6) / 1e6))
  fx.filterMoved()
  assert.equal(fx.state("varredura"), "off")
  assert.deepEqual(lastOps(deck.lpf.Q, 1), [["target", 1]])
  // A knob closed under the swing's floor: nothing moves, nothing opens.
  deck.controls.filter = -0.95
  fx.fire("varredura", {})
  at(8_000)
  const closed = filterCutoffHz(-0.95)
  assert.ok(closed < 380)
  assert.ok(timeline(deck.lpf.frequency, 0).slice(-5).every(e => e[1] === Math.round(closed * 1e6) / 1e6))
})

test("repete catches half a beat on its own bus and loops it, lossless, with the dry shut until the one", t => {
  const {ctx, deck, events, fx, at} = remixRig(t)
  fx.fire("repete", block(10_000, 11_000))
  at(850)
  const bus = fx.rack().repete, t0 = ctx.currentTime + 0.15
  assert.deepEqual(bus.delay.delayTime.events.map(e => e[1]), [0.25, 0.5, 0.75])
  // The send is open only while the slice plays dry.
  assert.deepEqual(timeline(bus.send.gain, t0), [["set", 0, 0], ["set", 0, 0], ["ramp", 1, 0.003], ["set", 1, 0.247], ["ramp", 0, 0.25]])
  // The return alone plays from the end of the catch through the last lap.
  assert.deepEqual(timeline(bus.ret.gain, t0), [["set", 0, 0], ["set", 0, 0.247], ["ramp", 1, 0.25], ["set", 1, 0.997], ["ramp", 0, 1]])
  assert.deepEqual(timeline(deck.dry.gain, t0), [["set", 1, 0], ["set", 1, 0.25], ["ramp", 0, 0.253], ["set", 0, 0.997], ["ramp", 1, 1]])
  assert.deepEqual([events.at(-1).state, events.at(-1).durationMs], ["on", 1_150])
  at(600) // mid-loop: dry at 0, loop at 1
  deck.dry.gain.value = 0
  bus.ret.gain.value = 1
  fx.fire("repete", {})
  assert.deepEqual(lastOps(deck.dry.gain), [["cancel", ctx.currentTime], ["set", 0], ["target", 1]])
  for (const param of [bus.ret.gain, bus.send.gain]) assert.deepEqual(lastOps(param, 1), [["target", 0]])
})

test("repete's loop is a whole number of samples and follows the deck's rate", t => {
  const {ctx, deck, fx, at} = remixRig(t, {rate: 2})
  ctx.sampleRate = 44_100
  fx.fire("repete", block(10_000, 11_000))
  deck.position += 700; ctx.currentTime += 0.35; t.mock.timers.tick(350) // the record runs twice as fast as the clock
  const bus = fx.rack().repete, t0 = ctx.currentTime + 0.15
  // Each turn is rounded from the grid; rounding one slice repeatedly would drift a sample.
  assert.deepEqual(bus.delay.delayTime.events.map(([, seconds]) => Math.round(seconds * 44_100)), [5513, 11025, 16538])
  assert.deepEqual(timeline(deck.dry.gain, t0).at(-1), ["ramp", 1, 0.5])
})

test("Auto's Repete is one bar: two beats twice or one beat four times, and never a broken count", t => {
  const {ctx, deck, events, fx, at} = remixRig(t)
  const bar = (fromMs, sliceBeats) => ({move: {id: `repete@${fromMs + 2_000}`, fromMs, landMs: fromMs + 2_000, label: null, sliceBeats}})
  assert.equal(fx.fire("repete", bar(10_000, 2)).ok, true)
  at(850)
  const bus = fx.rack().repete, t0 = ctx.currentTime + 0.15
  assert.deepEqual(bus.delay.delayTime.events.map(e => e[1]), [1], "one lap: the two beats play twice in all")
  assert.deepEqual(timeline(deck.dry.gain, t0), [["set", 1, 0], ["set", 1, 1], ["ramp", 0, 1.003], ["set", 0, 1.997], ["ramp", 1, 2]])
  assert.equal(events.at(-1).plan.plays, 2)
  at(2_200)
  assert.equal(fx.fire("repete", bar(13_000, 1)).ok, true)
  at(850)
  assert.deepEqual(fx.rack().repete.delay.delayTime.events.map(e => e[1]), [0.5, 1, 1.5], "three laps: the beat plays four times")
  assert.equal(events.at(-1).plan.plays, 4)
  at(2_200)
  // The needle is already inside the bar: three and a bit beats cannot be counted in twos or fours.
  assert.deepEqual(fx.fire("repete", bar(deck.position - 300, 1)), {ok: false, reason: "sem-ponto"})
  assert.equal(fx.state("repete"), "off")
})

test("a shortened Repete cannot take the dry lane even when the remaining beats divide evenly", t => {
  const {deck, fx, at} = remixRig(t)
  const bar = {move: {id: "repete@12000", fromMs: 10_000, landMs: 12_000, sliceBeats: 1}}
  const refused = {ok: false, reason: "sem-ponto"}
  deck.durationMs = 11_500
  fx.fire("tremolo", block(9_500, 11_500))
  at(350)
  assert.equal(fx.state("tremolo"), "on")
  assert.deepEqual(fx.fire("repete", {beats: 4}), refused, "three beats left cannot replace the four a hand chose")
  deck.durationMs = 11_000
  assert.deepEqual(fx.fire("repete", bar), refused, "the recording ends halfway through Auto's bar")
  deck.durationMs = 12_000
  at(1_530)
  assert.deepEqual(fx.fire("repete", bar), refused, "the needle leaves only the last two beats of Auto's bar")
  assert.equal(fx.state("tremolo"), "on")
})

test("a Repete that cannot fit before the record ends leaves the current Tremolo playing", t => {
  const {deck, fx, at, events} = remixRig(t)
  deck.durationMs = 11_000
  fx.fire("tremolo", block(10_000, 11_000))
  at(850)
  at(1_050) // 100 ms of the record left
  assert.equal(fx.state("tremolo"), "on")

  assert.deepEqual(fx.fire("repete"), {ok: false, reason: "sem-ponto"})
  assert.equal(fx.state("tremolo"), "on")
  at(101)
  assert.equal(fx.state("tremolo"), "off")
  assert.equal(events.at(-1).reason, "done")
})

test("unmount disconnects the active peak correction before the deck stops", t => {
  const {ctx, deck, fx, at} = remixRig(t)
  const curve = new Node()
  ctx.createWaveShaper = () => curve
  const removeInput = t.mock.method(deck.remixOutput, "disconnect")
  const disconnect = t.mock.method(curve, "disconnect")
  fx.fire("jato", block(10_000, 12_000))
  at(850)
  assert.equal(fx.state("jato"), "on")

  fx.destroy()
  fx.reset() // The engine pauses the deck after tearing down its effects.
  assert.equal(fx.state("jato"), "off")
  assert.equal(removeInput.mock.callCount(), 1)
  assert.equal(disconnect.mock.callCount(), 1)
})

test("the dry has one owner: a second dry effect takes it, a transition refuses and cancels all three of its tools", t => {
  let taken = false
  const {deck, events, fx, at} = remixRig(t, {taken: () => taken})
  fx.fire("tremolo", block(10_000, 11_000))
  at(850)
  assert.equal(fx.state("tremolo"), "on")
  deck.dry.gain.value = 0
  assert.equal(fx.fire("repete", block(12_000, 13_000)).ok, true)
  assert.equal(fx.state("tremolo"), "off")
  assert.deepEqual(lastOps(deck.dry.gain, 1), [["target", 1]], "the gate lets go before the loop is armed")
  taken = true
  at(2_000) // repete lands inside a transition
  assert.deepEqual([events.at(-1).kind, events.at(-1).state, events.at(-1).reason], ["repete", "off", "filter"])
  for (const kind of ["tremolo", "repete", "varredura"]) assert.deepEqual(fx.fire(kind, {}), {ok: false, reason: "transicao"}, kind)
  for (const kind of ["dub", "jato"]) assert.equal(fx.fire(kind, {}).ok, true, `${kind} rings beside a transition`)
})

test("an effect that runs to its end leaves nothing scheduled past it and reports done", t => {
  const {ctx, deck, events, fx, at} = remixRig(t)
  for (const kind of ["tremolo", "repete", "varredura", "jato"]) {
    fx.fire(kind, block(deck.position + 1_000, deck.position + 3_000))
    at(850)
    const endS = ctx.currentTime + 2.15
    at(2_200)
    assert.deepEqual([events.at(-1).kind, events.at(-1).reason], [kind, "done"])
    const bus = fx.rack()?.[kind] ?? {}
    for (const param of [deck.dry.gain, deck.lpf.frequency, deck.lpf.Q, ...Object.values(bus).flatMap(n => [n.gain, n.delayTime])]) {
      assert.ok(param.events.every(e => e.at(-1) <= endS + 1e-9), `${kind} schedules nothing after its block`)
    }
    assert.deepEqual(timeline(deck.dry.gain, 0).at(-1)?.[1] ?? 1, 1, `${kind} leaves the dry open`)
  }
  assert.deepEqual(lastOps(deck.lpf.frequency, 1), [["exp", 20_000]])
  assert.deepEqual(lastOps(deck.lpf.Q, 1), [["target", 1]])
  assert.deepEqual(lastOps(fx.rack().repete.ret.gain, 1), [["ramp", 0]])
})

test("a first echo builds no room, stereo delays or band effects", t => {
  const {ctx, fx} = remixRig(t)
  const room = t.mock.method(ctx, "createConvolver")
  const panning = t.mock.method(ctx, "createStereoPanner")
  assert.equal(fx.fire("eco", {lyrics}).ok, true)
  const {echo} = fx.rack()
  assert.deepEqual(Object.keys(fx.rack()), ["echo"])
  assert.equal(room.mock.callCount(), 0)
  assert.equal(panning.mock.callCount(), 0)
  fx.reset()
  for (let i = 0; i < 2; i++) {
    assert.equal(fx.fire("salao", {lyrics}).ok, true)
    assert.equal(room.mock.callCount(), 1)
    fx.reset()
  }
  assert.equal(fx.fire("eco", {lyrics}).ok, true)
  assert.equal(fx.rack().echo, echo)
  assert.equal(panning.mock.callCount(), 0)
})

test("destroy disconnects every bus, the remix ones too", t => {
  const pcm = Float32Array.from({length: 15 * 8000}, (_, i) => 0.3 * Math.sin(2 * Math.PI * 1000 * i / 8000))
  const {fx} = newRig(t, {pcm})
  for (const kind of ["eco", "dub", "pingpong", "salao", "jato", "phaser", "repete", "reverso"]) {
    assert.equal(fx.fire(kind, {lyrics}).ok, true, kind)
    fx.reset()
  }
  const rack = fx.rack()
  assert.deepEqual(Object.keys(rack).sort(), ["dub", "echo", "jato", "phaser", "pingpong", "repete", "reverso", "room"])
  let gone = 0, nodes = 0
  for (const bus of Object.values(rack)) for (const node of Object.values(bus).flat()) { nodes++; node.disconnect = () => gone++ }
  fx.destroy()
  assert.equal(gone, nodes)
})

// Queda do grave, Eco reverso, Phaser and Tremolo (120 BPM: a beat is 500 ms, a bar 2 s).
test("the four new moves keep a count: one bar, whole bars, whole sweeps, the swell into its word", () => {
  assert.deepEqual([BED_BEATS.queda, BED_BEATS.phaser, BED_BEATS.tremolo, REVERSO_BEATS], [4, 8, 8, 2])
  assert.deepEqual(["queda", "reverso", "phaser", "tremolo"].map(kind => FX_GROUP[kind]), ["grave", "reverso", "phaser", "seco"])
  // A hand: the Queda is always its one bar into a phrase downbeat; the Tremolo takes whole bars only.
  for (const beats of [null, 1, 8, 16]) {
    const drop = findSpot("queda", {positionMs: 9_000, bpm: 120, beats})
    assert.deepEqual([drop.startMs, drop.endMs], [10_000, 12_000], `a hand holding ${beats}`)
  }
  const tremolo = beats => { const spot = findSpot("tremolo", {positionMs: 9_000, bpm: 120, beats}); return (spot.endMs - spot.startMs) / 500 }
  assert.deepEqual([null, 1, 2, 4, 8, 16].map(tremolo), [8, 8, 8, 4, 8, 16])
  assert.deepEqual(planFor({kind: "queda", startMs: 10_000, endMs: 12_000}, {bpm: 120}), {beatMs: 500, hz: 300, tailEndMs: 12_000})
  // Phaser: one sweep up and back every eight beats, ending where it started.
  const phaser = planFor({kind: "phaser", startMs: 8_000, endMs: 16_000}, {bpm: 120})
  assert.deepEqual([phaser.lowHz, phaser.highHz, phaser.cycles, phaser.cycleMs, phaser.mix, phaser.tailEndMs], [400, 2400, 2, 4_000, 0.5, 16_000])
  assert.equal(planFor({kind: "phaser", startMs: 8_000, endMs: 10_000}, {bpm: 120}).cycles, 1)
  // Tremolo: eighths counted back from the one; a block that starts late waits for the next eighth.
  const whole = planFor({kind: "tremolo", startMs: 8_000, endMs: 12_000}, {bpm: 120})
  assert.deepEqual([whole.depth, whole.stepMs, whole.steps, whole.fromMs, whole.tailEndMs], [0.35, 250, 16, 8_000, 12_000])
  const late = planFor({kind: "tremolo", startMs: 8_100, endMs: 12_000}, {bpm: 120})
  assert.deepEqual([late.steps, late.fromMs], [15, 8_250])
})

test("a reverse echo is found on the next line the voice comes back on after two beats of rest", () => {
  const verses = [{ms: 10_000, end_ms: 13_000, label: "um"}, {ms: 13_400, end_ms: 15_000, label: "dois"}, {ms: 17_000, end_ms: 19_000, label: "três"}]
  const spot = findSpot("reverso", {positionMs: 9_500, bpm: 120, lyrics: verses})
  assert.deepEqual([spot.startMs, spot.endMs, spot.anchor, spot.label], [16_000, 17_000, "voz", "três"], "not 'dois': the voice rested 400 ms before it")
  assert.deepEqual([findSpot("reverso", {positionMs: 8_000, bpm: 120, lyrics: verses}).label, findSpot("reverso", {positionMs: 16_500, bpm: 120, lyrics: verses})], ["um", null])
  const sized = sizeSpot(spot, {bpm: 120, beats: 8})
  assert.deepEqual([sized.startMs, sized.endMs, sized.beats, sized.recommendedBeats], [16_000, 17_000, 2, 2], "its length is the swell's, whatever block is held")
  assert.deepEqual(planFor(sized, {bpm: 120}), {beatMs: 500, swellMs: 1_000, takeMs: 500, level: 0.5, riseDb: 36, tailEndMs: 17_000})
})

// A record at 8 kHz that is silent until a 1 kHz voice starts at 2 s.
const sungAt2s = () => Float32Array.from({length: 4 * 8000}, (_, i) => i >= 16_000 ? 0.3 * Math.sin(2 * Math.PI * 1000 * i / 8000) * (0.6 + 0.4 * Math.sin(i / 300)) : 0)
const rms = (x, from, to) => Math.sqrt(x.subarray(from, to).reduce((sum, v) => sum + v * v, 0) / (to - from))

test("the swell is made of the line's own first beat, rises to its end and stays under the voice", () => {
  const pcm = sungAt2s(), swell = reverseSwell(pcm, 8000, {atMs: 2_000, swellMs: 1_000, takeMs: 500})
  assert.equal(swell.length, 8000)
  const word = rms(pcm, 16_000, 20_000), end = rms(swell, 7_200, 8_000), start = rms(swell, 0, 800)
  assert.ok(Math.abs(20 * Math.log10(end / word) + 6) < 1.5, `its last 100 ms are 6 dB under the word: ${20 * Math.log10(end / word)} dB`)
  assert.ok(20 * Math.log10(end / start) > 20, `it rises: ${20 * Math.log10(end / start)} dB from its first 100 ms to its last`)
  const tenths = Array.from({length: 10}, (_, k) => rms(swell, k * 800, (k + 1) * 800))
  assert.ok(tenths.every((level, k) => k === 0 || level > tenths[k - 1]), `every tenth is louder than the one before: ${tenths.map(v => v.toFixed(4))}`)
  assert.ok(Math.max(...swell.map(Math.abs)) < 0.3, "no sample over the word's own peak")
  assert.deepEqual([Math.abs(swell[0]), Math.abs(swell.at(-1))], [0, 0], "it starts and ends on zero: no click")
  // The same sound from the same record: nothing random in it.
  assert.deepEqual(reverseSwell(pcm, 8000, {atMs: 2_000, swellMs: 1_000, takeMs: 500}), swell)
  // Nothing sung there, a line past the record's end, or no record: no swell.
  assert.equal(reverseSwell(pcm, 8000, {atMs: 500, swellMs: 1_000, takeMs: 500}), null)
  assert.equal(reverseSwell(pcm, 8000, {atMs: 3_800, swellMs: 1_000, takeMs: 500}), null)
  assert.equal(reverseSwell(null, 8000, {atMs: 2_000, swellMs: 1_000, takeMs: 500}), null)
})

function newRig(t, {pcm = null, audio = null} = {}) {
  const {ctx, deck, at} = rig(t)
  deck.dry = new Node()
  deck.dry.gain.value = 1
  const sources = []
  ctx.createBuffer = (channels, length, sampleRate) => {
    const data = new Float32Array(length)
    return {length, sampleRate, duration: length / sampleRate, getChannelData: () => data}
  }
  ctx.createChannelSplitter = () => new Node()
  ctx.createChannelMerger = () => new Node()
  ctx.createBufferSource = () => {
    const source = Object.assign(new Node(), {playbackRate: new Param(), started: [], stopped: [], start(when) { this.started.push(when) }, stop(when) { this.stopped.push(when) }})
    sources.push(source)
    return source
  }
  const events = []
  let taken = false
  const fx = createOneClickFx(ctx, deck, (name, payload) => events.push(payload), () => ({db: 0, peaks: [0.1, 0.1]}), () => taken, () => true,
    () => ({pcm, audio, sampleRate: 8000}))
  return {ctx, deck, events, fx, at, sources, take: () => { taken = true }}
}

test("queda switches to its own pair of high-passes for the bar and is whole again on the one", t => {
  const {ctx, deck, events, fx, at} = newRig(t)
  fx.fire("varredura", block(10_000, 14_000))
  assert.equal(fx.fire("queda", block(10_000, 12_000)).ok, true)
  assert.equal(fx.state("varredura"), "armed", "the lows are their own group: the filter's sweep carries on")
  const drop = fx.rack().queda
  assert.deepEqual([drop.first.frequency.value, drop.second.frequency.value], [300, 300])
  assert.ok(Math.abs(10 ** (drop.first.Q.value / 20) - 0.5412) < 1e-3 && Math.abs(10 ** (drop.second.Q.value / 20) - 1.3066) < 1e-3, "a Butterworth pair")
  at(850)
  const t0 = ctx.currentTime + 0.15
  assert.deepEqual(timeline(drop.wet.gain, t0), [["set", 0, 0], ["set", 0, 0], ["ramp", 1, 0.003], ["set", 1, 1.997], ["ramp", 0, 2]])
  assert.deepEqual(timeline(drop.dry.gain, t0), [["set", 1, 0], ["set", 1, 0], ["ramp", 0, 0.003], ["set", 0, 1.997], ["ramp", 1, 2]])
  assert.deepEqual([deck.hpf.frequency.events.length, deck.dry.gain.events.length], [0, 0], "neither the DJ's high-pass nor the dry is its business")
  assert.deepEqual(events.filter(e => e.kind === "queda").at(-1).plan.bandPeaks, [0.1, 0.1], "the wave gets what is left without the lows")
  at(1_000) // half way through the bar a transition takes the deck
  drop.wet.gain.value = 1
  drop.dry.gain.value = 0
  fx.reset()
  assert.deepEqual([lastOps(drop.wet.gain), lastOps(drop.dry.gain)], [[["cancel", ctx.currentTime], ["set", 1], ["target", 0]], [["cancel", ctx.currentTime], ["set", 0], ["target", 1]]])
})

test("tremolo breathes on the eighths, 35% down between them, whole on every eighth and on the one", t => {
  const {ctx, deck, events, fx, at, take} = newRig(t)
  fx.fire("repete", block(10_000, 14_000))
  assert.equal(fx.fire("tremolo", block(10_000, 12_000)).ok, true)
  assert.equal(fx.state("repete"), "off", "the dry has one owner")
  assert.equal(fx.holds("dry"), true)
  at(850)
  const t0 = ctx.currentTime + 0.15, dry = timeline(deck.dry.gain, t0).slice(-66)
  assert.deepEqual(dry.slice(0, 2), [["set", 1, 0], ["set", 1, 0]])
  const ramps = dry.slice(2)
  assert.equal(ramps.length, 8 * 8, "four beats: eight eighths, eight short lines each")
  for (const [k, [op, value, time]] of ramps.entries()) {
    const part = (k % 8 + 1) / 8
    assert.deepEqual([op, time], ["ramp", Math.round((Math.floor(k / 8) + part) * 0.25 * 1e4) / 1e4])
    assert.ok(Math.abs(value - (1 - 0.35 * (1 - Math.cos(2 * Math.PI * part)) / 2)) < 1e-6, `line ${k}: ${value}`)
  }
  assert.deepEqual([Math.min(...ramps.map(e => e[1])), ramps[3][2], ramps[7].slice(1), ramps.at(-1).slice(1)], [0.65, 0.125, [1, 0.25], [1, 2]])
  at(300)
  deck.dry.gain.value = 0.7
  fx.reset()
  assert.deepEqual(lastOps(deck.dry.gain), [["cancel", ctx.currentTime], ["set", 0.7], ["target", 1]])
  take()
  assert.deepEqual(fx.fire("tremolo", {}), {ok: false, reason: "transicao"}, "the dry is a transition's tool")
  for (const kind of ["queda", "phaser"]) assert.equal(fx.fire(kind, {}).ok, true, `${kind} sounds beside a transition`)
  assert.equal(events.some(e => e.kind === "tremolo" && e.state === "on"), true)
})

test("phaser sweeps four all-pass stages up and back, half record and half turned, on a bus of its own", t => {
  const {ctx, deck, fx, at} = newRig(t)
  fx.fire("jato", block(10_000, 14_000))
  assert.equal(fx.fire("phaser", block(10_000, 14_000)).ok, true)
  assert.equal(fx.state("jato"), "armed", "the jet and the phaser are two buses")
  at(850)
  const bus = fx.rack().phaser, t0 = ctx.currentTime + 0.15
  assert.equal(bus.stages.length, 4)
  for (const stage of bus.stages) {
    assert.deepEqual([stage.type, stage.Q.value], ["allpass", 2])
    assert.deepEqual(timeline(stage.frequency, t0), [["set", 400, 0], ["exp", 2400, 2], ["exp", 400, 4]])
  }
  assert.deepEqual([bus.wet.gain.value, bus.cancel.gain.value], [0.5, -0.5], "with the dry: half the record, half the stages")
  const send = timeline(bus.send.gain, t0)
  assert.deepEqual(send.slice(0, 3), [["set", 0, 0], ["ramp", 1, 0.0625], ["set", 1, 3]])
  assert.deepEqual(send.at(-1), ["ramp", 0, 4], "the send is shut on the block's end: nothing rings past it")
  assert.equal(deck.dry.gain.events.length, 0, "the record's own path is untouched")
  at(1_000)
  bus.send.gain.value = 1
  fx.fire("phaser")
  assert.deepEqual(lastOps(bus.send.gain), [["cancel", ctx.currentTime], ["set", 1], ["target", 0]])
})

test("the reverse echo plays a swell made from the record so that it ends on the line's first word", t => {
  const verse = [{ms: 11_000, end_ms: 12_500, label: "vem"}]
  const {ctx, deck, events, fx, at, sources} = newRig(t, {pcm: Float32Array.from({length: 13 * 8000}, (_, i) => i >= 88_000 ? 0.3 * Math.sin(2 * Math.PI * 1000 * i / 8000) : 0)})
  deck.playbackRate = 1.25
  assert.equal(fx.fire("reverso", {lyrics: verse}).ok, true)
  const armed = events.at(-1)
  assert.deepEqual([armed.state, armed.startMs, armed.endMs, armed.landMs, armed.label], ["armed", 10_000, 11_000, 11_000, "vem"])
  assert.equal(armed.plan.swellPeaks.length, 50, "the wave gets the swell's own envelope, 50 bins a second")
  assert.ok(armed.plan.swellPeaks.at(-2) > 4 * armed.plan.swellPeaks[5])
  at(700) // the needle is at 9 700: at 1.25x the swell starts 240 ms of clock from now, the word 1 040
  const [source] = sources, t0 = ctx.currentTime
  assert.equal(events.at(-1).state, "on")
  assert.deepEqual([source.buffer.length, source.buffer.sampleRate, source.playbackRate.value], [8000, 8000, 1.25])
  // A second of swell at 1.25x is 800 ms of clock: it ends on the word.
  assert.ok(Math.abs(source.started[0] - (t0 + 0.24)) < 1e-9 && Math.abs(source.started[0] + source.buffer.duration / 1.25 - (t0 + 1.04)) < 1e-9, `${source.started[0] - t0}`)
  assert.deepEqual(lastOps(fx.rack().reverso.ret.gain, 1), [["set", 1]])
  at(400)
  fx.rack().reverso.ret.gain.value = 1
  fx.moved() // a seek while it rises
  assert.deepEqual(lastOps(fx.rack().reverso.ret.gain), [["cancel", ctx.currentTime], ["set", 1], ["target", 0]])
  assert.deepEqual(source.stopped, [ctx.currentTime + 0.05], "let go by the bus, then stopped")
})

test("a reverse echo with no decoded record, or nothing sung where the line starts, is refused", t => {
  const verse = [{ms: 11_000, end_ms: 12_500, label: "vem"}]
  for (const pcm of [null, new Float32Array(13 * 8000)]) {
    const {events, fx, sources} = newRig(t, {pcm})
    assert.deepEqual(fx.fire("reverso", {lyrics: verse}), {ok: false, reason: "sem-audio"})
    assert.deepEqual([events.at(-1).state, events.at(-1).reason, fx.state("reverso"), sources.length], ["off", "sem-audio", "off", 0])
    t.mock.timers.reset()
  }
  // Auto's own swell sounds where the roteiro put it, shorter when the needle is already past its start.
  const {events, fx} = newRig(t, {pcm: Float32Array.from({length: 13 * 8000}, (_, i) => Math.sin(i))})
  assert.equal(fx.fire("reverso", {move: {id: "reverso@0", fromMs: 8_400, landMs: 9_800, label: "vem"}}).ok, true)
  assert.deepEqual([events.at(-1).startMs, events.at(-1).endMs, events.at(-1).plan.swellMs, events.at(-1).moveId], [9_120, 9_800, 680, "reverso@0"])
})

test("a throw counts the captured words and each return from their offbeat position on a changing grid", t => {
  const {fx, events} = rig(t)
  const beatTimes = [9000, 9500, 10000, 10500, 11000, 11500, 12000, 12400, 12800, 13280, 13840, 14400, 15000, 15600, 16200]
  for (const kind of ["eco", "pingpong"]) {
    fx.fire(kind, {beatTimes, lyrics: [{ms: 11000, voice_end_ms: 13040, gap_ms: 2600, label: "x"}]})
    const {startMs, endMs, plan} = events.at(-1)
    assert.equal(startMs, 12200) // halfway through the beat two beats before the stop
    assert.equal(endMs, 13100) // one eighth of the 480 ms beat following the catch
    assert.equal(plan.delayMs, 840)
    assert.deepEqual(plan.repeats.slice(0, 2).map(r => r.atMs), [13040, 14120])
  }
})

test("a tracked Repete with uneven beats plays its four slices and lands on the one", t => {
  const {fx, events} = rig(t)
  const beatTimes = [9000, 9500, 10000, 10500, 11000, 11500, 12000, 12500, 13000, 13500, 13900, 14300, 14860, 15420]
  const result = fx.fire("repete", {beatTimes, move: {id: "repeat", fromMs: 13000, landMs: 14860, sliceBeats: 1}})
  assert.ok(result.ok)
  const {plan} = events.at(-1)
  assert.equal(plan.plays, 4)
  assert.equal(plan.captureEndMs + 3 * plan.sliceMs, 14860)
})

test("a soft lyrical return starts half a capture earlier without shortening the words", t => {
  const {fx, events, at} = rig(t)
  const line = {ms: 12_000, voice_end_ms: 14_000, gap_ms: 2_300, label: "Gira, gira, gira"}
  const rest = {fromMs: 14_000, toMs: 16_300, nextVoiceMs: 16_600, softEntry: true}
  for (const kind of ["eco", "pingpong"]) {
    assert.ok(fx.fire(kind, {lyrics: [line], move: {id: kind, fromMs: 12_000, landMs: 14_000, rest}}).ok)
    const {plan, startMs} = events.at(-1)
    assert.equal(plan.catchBeats, 4)
    assert.equal(plan.delayMs, 1000)
    assert.equal(plan.softEntry.fromMs, startMs + 1000)
    assert.equal(plan.fadeFromMs, 14_000)
    if (kind === "pingpong") assert.equal(plan.panSpread, 1)
  }
  at(2850)
  const ramp = fx.rack().echo.ret.gain.events.filter(e => e[0] === "ramp")
  assert.ok(ramp.length >= 4, "gradual entrance, handoff and final fade")
  assert.equal(ramp.at(-1)[1], 0)
})

test("an extended soft Eco fades gently over the next entrance, without changing Ping-pong", t => {
  const {fx, events, at} = rig(t)
  const line = {ms: 12_000, voice_end_ms: 14_000, gap_ms: 2_300, label: "Gira, gira, gira"}
  const rest = {fromMs: 14_000, toMs: 16_300, nextVoiceMs: 16_600, softEntry: true, extendedTail: true}
  for (const kind of ["eco", "pingpong"]) {
    assert.ok(fx.fire(kind, {lyrics: [line], move: {id: kind, fromMs: 12_000, landMs: 14_000, rest}}).ok)
    const {plan} = events.at(-1)
    assert.equal(plan.catchBeats, 4)
    assert.equal(plan.fadeFromMs, 14_000)
    assert.equal(plan.tailEndMs, kind === "eco" ? 17_350 : 16_850)
    assert.equal(plan.feedback, kind === "eco" ? 0.58 : 0.45)
    assert.equal(plan.repeats[0].level, 1)
  }
  at(2850)
  const fade = fx.rack().echo.ret.gain.events.filter(e => e[0] === "ramp")
  const [entry, midpoint, end] = fade.slice(-3)
  assert.ok(Math.abs(midpoint[2] - entry[2] - 0.375) < 1e-8)
  assert.ok(Math.abs(end[2] - midpoint[2] - 0.375) < 1e-8)
  assert.ok(midpoint[1] > 0 && midpoint[1] < entry[1] / 2)
  assert.ok(Math.abs(entry[1] - events.find(e => e.kind === "eco" && e.state === "on").plan.returnLevel * 0.40) < 1e-8)
  assert.equal(end[1], 0)
})

test("a manual whole-phrase echo gets the same safe handoff as Auto and can be cancelled", t => {
  const {fx, events, at} = rig(t)
  const line = {ms: 12_000, voice_end_ms: 14_000, gap_ms: 2_300, label: "Gira, gira, gira"}
  const next = {ms: 16_600, voice_end_ms: 18_000, gap_ms: 0, label: "Outra entrada"}
  for (const kind of ["eco", "pingpong"]) {
    assert.ok(fx.fire(kind, {lyrics: [line, next]}).ok)
    const {plan, moveId} = events.at(-1)
    assert.equal(moveId, null, "still the DJ's move")
    assert.equal(plan.catchBeats, 4)
    assert.equal(plan.delayMs, 1000)
    assert.equal(plan.fadeFromMs, 14_000)
    assert.equal(plan.tailEndMs, kind === "eco" ? 17_350 : 16_850)
    assert.equal(!!plan.extendedTail, kind === "eco")
  }
  at(2850)
  assert.equal(fx.state("eco"), "on")
  assert.ok(fx.fire("eco").ok)
  assert.deepEqual(fx.rack().echo.ret.gain.events.at(-1).slice(0, 2), ["target", 0])
})

test("manual echo keeps the chosen block and never extends into an extra voice", t => {
  const {fx, events} = rig(t)
  const line = {ms: 12_000, voice_end_ms: 14_000, gap_ms: 2_300, label: "Gira, gira, gira"}
  const next = {ms: 16_600, voice_end_ms: 18_000, gap_ms: 0, label: "Outra entrada"}
  const harmony = {ms: 16_900, end_ms: 17_900, label: "Harmonia"}
  assert.ok(fx.fire("eco", {lyrics: [line, next, harmony]}).ok)
  assert.ok(events.at(-1).plan.softEntry)
  assert.equal(events.at(-1).plan.extendedTail, undefined)
  assert.equal(events.at(-1).plan.tailEndMs, 16_850)
  fx.fire("eco")
  assert.ok(fx.fire("eco", {lyrics: [line, next], beats: 2}).ok)
  assert.equal(events.at(-1).plan.catchBeats, 2)
  assert.equal(events.at(-1).plan.softEntry, undefined)
  fx.fire("eco")
  assert.ok(fx.fire("eco", {lyrics: [line]}).ok)
  assert.equal(events.at(-1).plan.softEntry, undefined, "no measured next entrance")
})

test("Salão swells and dissolves within a measured rest on the musical clock", t => {
  const {fx, events, at, ctx} = rig(t)
  const line = {ms: 11_000, voice_end_ms: 12_000, gap_ms: 2_000, label: "Uma frase"}
  const rest = {fromMs: 12_000, toMs: 14_000}
  assert.ok(fx.fire("salao", {lyrics: [line], move: {id: "room", fromMs: 11_750, landMs: 12_000, rest}}).ok)
  const plan = events.at(-1).plan
  assert.equal(plan.tailEndMs, 14_000)
  at(2600)
  const ramp = fx.rack().room.ret.gain.events.filter(e => e[0] === "ramp")
  assert.ok(ramp[0][1] < plan.returnLevel * 0.05)
  assert.ok(ramp.some(e => Math.abs(e[1] - plan.returnLevel) < 1e-9 && Math.abs(e[2] - (ctx.currentTime + 0.65)) < 1e-9))
  assert.ok(ramp.at(-2)[1] < plan.returnLevel * 0.05)
  assert.deepEqual(ramp.at(-1).slice(0, 2), ["ramp", 0])
  assert.ok(Math.abs(ramp.at(-1)[2] - (ctx.currentTime + 2.4)) < 1e-9)
})

test("a measured manual Salão uses the same bounded ambience without overriding a held block", t => {
  const {fx, events} = rig(t)
  const line = {ms: 11_000, voice_end_ms: 12_000, gap_ms: 2_000, label: "Uma frase"}
  const next = {ms: 14_000, voice_end_ms: 15_000, gap_ms: 0, label: "Outra frase"}
  assert.ok(fx.fire("salao", {lyrics: [line, next]}).ok)
  assert.equal(events.at(-1).plan.tailEndMs, 14_000)
  fx.fire("salao")
  assert.ok(fx.fire("salao", {lyrics: [line, next], beats: 4}).ok)
  assert.equal(events.at(-1).beats, 4)
  assert.ok(events.at(-1).plan.tailEndMs > 14_000)
})

test("a planned echo can breathe quietly across a located next voice without capturing it", t => {
  const {fx, events, at} = rig(t)
  const line = {ms: 12_000, voice_end_ms: 13_000, gap_ms: 2_000, label: "Uma frase"}
  const rest = {fromMs: 13_000, toMs: 15_000, nextVoiceMs: 15_600}
  const move = {id: "answer", fromMs: 12_000, landMs: 13_000, rest}
  assert.ok(fx.fire("eco", {lyrics: [line], move}).ok)
  const plan = events.at(-1).plan
  assert.equal(plan.tailEndMs, 15_850)
  assert.equal(plan.fadeFromMs, 13_000, "the send still shuts at the old phrase")
  at(2850)
  const envelope = fx.rack().echo.ret.gain.events
  const fade = envelope.filter(e => e[0] === "ramp")
  assert.ok(fade.some(e => e[1] > 0 && e[1] < plan.returnLevel * 0.4), "quiet handoff before the final fade")
  assert.equal(fade.at(-1)[1], 0)
})

test("voice returns are already quiet at the measured onset of the next phrase", t => {
  const {fx, at} = rig(t)
  for (const kind of ["eco", "pingpong", "salao"]) fx.fire(kind, {lyrics: located})
  at(6250)
  at(800)
  const rack = fx.rack()
  for (const bus of [rack.echo, rack.pingpong, rack.room]) {
    const envelope = bus.ret.gain.events
    const end = envelope.find(e => e[0] === "exp")
    assert.ok(end && end[1] <= 0.02, "the voice return is down at least 34 dB")
    assert.ok(Math.abs(end[2] - 109) < 0.001, "fade finishes when the next phrase begins")
  }
})

test("voice throws use less return when the actual stereo words already fill the AM band", t => {
  const sampleRate = 8000
  const pcm = new Float32Array(sampleRate * 17)
  const audio = {numberOfChannels: 2, getChannelData: () => pcm}
  const {fx, events} = rig(t, () => ({pcm, audio, sampleRate}))
  for (const kind of ["eco", "pingpong"]) {
    const level = bass => {
      for (let i = 0; i < pcm.length; i++) {
        const phase = 2 * Math.PI * i / sampleRate
        pcm[i] = 0.12 * Math.sin(1000 * phase) + bass * Math.sin(70 * phase)
      }
      fx.fire(kind, {lyrics: located})
      const gain = events.at(-1).plan.returnLevel
      fx.fire(kind)
      return gain
    }
    assert.ok(level(0) < level(0.2) * 0.8, kind)
  }
})

test("when both timings are available a throw respects the earlier next sung line", () => {
  const lyrics = [{ms: 10000, voice_end_ms: 12000, gap_ms: 1800, label: "a"},
    {ms: 13000, end_ms: 14000, label: "b"}]
  const context = {positionMs: 9000, bpm: 120, lyrics}
  assert.equal(findSpot("eco", context).voiceAtMs, 13000)
  assert.equal(findSpot("salao", context), null, "the room needs a longer rest")
})

test("arming late cannot turn a planned full verse into its last two seconds", () => {
  const move = {verse: true, fromMs: 10000, landMs: 10000, tailMs: 24000}
  assert.equal(plannedSpot("salao", move, {bpm: 120, positionMs: 21900}), null)
  assert.equal(plannedSpot("salao", move, {bpm: 120, positionMs: 8000, durationMs: 16100}), null)
})

test("a retired effect cannot arm or change the audio graph", t => {
  const {fx, events, deck} = remixRig(t)
  const before = deck.dry.gain.events.slice()
  assert.deepEqual(fx.fire("picote", {}), {ok: false, reason: "desconhecido"})
  assert.equal(fx.state("picote"), "off")
  assert.deepEqual(deck.dry.gain.events, before)
  assert.deepEqual(events, [])
  assert.equal(findSpot("picote", {positionMs: 0, bpm: 120}), null)
  assert.equal(plannedSpot("picote", {fromMs: 4000, landMs: 8000}, {positionMs: 0, bpm: 120}), null)
  for (const registry of [FX_NAMES, FX_GROUP, BED_BEATS]) assert.ok(!Object.hasOwn(registry, "picote"))
  assert.ok(!ONE_CLICK_FX.includes("picote"))
})

function stereoRecord(mono = false) {
  const rate = 8000, left = new Float32Array(rate * 18), right = new Float32Array(left.length)
  for (let i = 0; i < left.length; i++) {
    const mid = .25 * Math.sin(2 * Math.PI * 440 * i / rate)
    const side = mono ? 0 : .10 * Math.sin(2 * Math.PI * 880 * i / rate)
    left[i] = mid + side; right[i] = mid - side
  }
  return {sampleRate: rate, length: left.length, numberOfChannels: 2, getChannelData: ch => ch === 0 ? left : right}
}
test("Horizonte widens a stereo passage and restores its parallel path on cancel", t => {
  const {fx, ctx, at, events} = newRig(t, {audio: stereoRecord()})
  assert.equal(fx.fire("horizonte", block(10_000, 14_000)).ok, true)
  at(850)
  const {plan} = events.at(-1), gain = fx.rack().horizonte.send.gain
  assert.ok(plan.sideGain > 0 && plan.sideGain <= 1.2)
  assert.equal(timeline(gain, ctx.currentTime + .15).at(-1)[1], 0)
  // Closed until the block, widest on its middle beat, closed again on its last.
  assert.equal(plan.sideGain, 1.2, "a quiet side takes the whole widening")
  assert.deepEqual(timeline(gain, ctx.currentTime + .15).slice(-3), [["set", 0, 0], ["ramp", 1.2, 2], ["ramp", 0, 4]])
  gain.value = plan.sideGain
  fx.reset()
  assert.equal(fx.state("horizonte"), "off")
  assert.deepEqual(lastOps(gain, 1), [["target", 0]])
})
test("arming a later climb leaves the isolated passage sounding to its last beat", t => {
  const {fx, at, events} = newRig(t, {audio: stereoRecord()})
  assert.equal(fx.fire("horizonte", block(10_000, 14_000)).ok, true)
  at(850)
  at(3_750)
  assert.equal(fx.fire("subida", block(15_800, 17_800)).ok, true)
  assert.equal(fx.state("horizonte"), "on")
  assert.equal(fx.state("subida"), "armed")
  at(410)
  assert.equal(events.find(e => e.kind === "horizonte" && e.state === "off")?.reason, "done")
})

test("a future isolated passage can arm behind another band move but cannot overlap it", t => {
  const {fx, at} = newRig(t, {audio: stereoRecord()})
  assert.equal(fx.fire("subida", block(10_000, 12_000)).ok, true)
  at(850)
  assert.deepEqual(fx.fire("horizonte", block(11_500, 15_500)), {ok: false, reason: "ocupado"})
  assert.equal(fx.fire("horizonte", block(12_000, 16_000)).ok, true)
  assert.equal(fx.state("subida"), "on")
})

test("Horizonte refuses a mono recording instead of reporting an inaudible gesture", t => {
  const {fx, events} = newRig(t, {audio: stereoRecord(true)})
  assert.deepEqual(fx.fire("horizonte", block(10_000, 14_000)), {ok: false, reason: "sem-estereo"})
  assert.equal(fx.state("horizonte"), "off")
  assert.equal(events.at(-1).reason, "sem-estereo")
})

test("Horizonte needs useful side energy and peak headroom in the whole requested window", () => {
  assert.equal(horizonGain(null, 0, 4000), null)
  assert.equal(horizonGain(stereoRecord(true), 0, 4000), null)
  const nearly = stereoRecord()
  const l = nearly.getChannelData(0), r = nearly.getChannelData(1)
  for (let i = 0; i < l.length; i++) r[i] = .999 * l[i] + .001 * r[i]
  assert.equal(horizonGain(nearly, 0, 4000), null)
  const hot = stereoRecord()
  hot.getChannelData(0)[8001] = .999
  assert.equal(horizonGain(hot, 0, 4000), null)
  assert.equal(horizonGain(stereoRecord(), 17_000, 19_000), null)
  assert.equal(plannedSpot("horizonte", {fromMs: 10_000, landMs: 14_000}, {positionMs: 11_000, bpm: 120}), null)
})

function accentRecord() {
  const sampleRate = 8000, data = new Float32Array(sampleRate * 18)
  for (const ms of [10_500, 11_500]) for (let i = 0; i < 800; i++) {
    data[Math.round(ms * sampleRate / 1000) + i] = .24 * Math.sin(2 * Math.PI * 600 * i / sampleRate) * Math.exp(-i / 300)
  }
  return {sampleRate, numberOfChannels: 2, getChannelData: () => data}
}
test("Acento only lifts the record's own located attacks and releases the support bus", t => {
  const {fx, at, events} = newRig(t, {audio: accentRecord()})
  assert.equal(fx.fire("acento", block(10_000, 12_000)).ok, true)
  at(850)
  const {plan} = events.at(-1)
  assert.equal(plan.accents.length, 2)
  assert.ok(plan.accents.every((a,i) => Math.abs(a.attackMs-[10500,11500][i]) < 35))
  assert.equal(fx.rack().acento.send.gain.events.at(-1)[1], 0)
  // Each stroke opens the send by the whole lift (the strokes are quiet) and shuts it again.
  assert.deepEqual(plan.accents.map(a => a.gain), [0.85, 0.85])
  assert.deepEqual(fx.rack().acento.send.gain.events.filter(e => e[0] === "ramp").map(e => e[1]), [0.85, 0, 0.85, 0])
  fx.reset()
  assert.equal(fx.state("acento"), "off")
})
test("Acento refuses a passage without a measurable attack", t => {
  const {fx} = newRig(t, {audio: stereoRecord(true)})
  assert.deepEqual(fx.fire("acento", block(10_000, 12_000)), {ok: false, reason: "sem-ataque"})
})

test("a main effect takes precedence over an armed Acento", t => {
  const {fx} = newRig(t, {audio: accentRecord()})
  assert.equal(fx.fire("acento", block(10_000, 12_000)).ok, true)
  assert.equal(fx.fire("jato", block(10_000, 14_000)).ok, true)
  assert.equal(fx.state("acento"), "off")
  assert.equal(fx.state("jato"), "armed")
})

test("a measured Acento can accompany Horizonte without replacing its bus", t => {
  const audio = stereoRecord(), pulse = accentRecord().getChannelData(0)
  for (let i = 0; i < pulse.length; i++) for (let ch = 0; ch < 2; ch++) audio.getChannelData(ch)[i] = audio.getChannelData(ch)[i] * .3 + pulse[i]
  const {fx, at} = newRig(t, {audio})
  assert.equal(fx.fire("horizonte", block(10_000, 14_000)).ok, true)
  assert.equal(fx.fire("acento", block(10_000, 12_000)).ok, true)
  at(850)
  assert.equal(fx.state("horizonte"), "on")
  assert.equal(fx.state("acento"), "on")
  assert.notEqual(fx.rack().acento.send, fx.rack().horizonte.send)
})

function warmthRecord(noisy = false, hot = false) {
  const rate = 44100, data = new Float32Array(rate * 16)
  for (let i = 0; i < data.length; i++) {
    const t = i / rate, u = t % .5, swell = Math.exp(-u * 20)
    const music = (.32 * Math.sin(2 * Math.PI * 880 * t) + .16 * Math.sin(2 * Math.PI * 60 * t)) * swell
    data[i] = music + (noisy ? .25 * Math.sin(2 * Math.PI * 7600 * t) : 0)
  }
  if (hot) data[rate * 11] = .99
  return {sampleRate: rate, numberOfChannels: 1, getChannelData: () => data}
}
test("Calor adds a measured non-linear colour and closes its parallel bus", t => {
  const {fx, at, events, ctx} = newRig(t, {audio: warmthRecord()})
  assert.equal(fx.fire("calor", block(10_000, 14_000)).ok, true)
  at(850)
  const {plan} = events.at(-1), send = fx.rack().calor.send.gain
  assert.ok(plan.drive > 0 && plan.returnGain > 0)
  assert.equal(timeline(send, ctx.currentTime + .15).at(-1)[1], 0)
  // The colour this record takes: its residual sits 0.48 of the band's level. In by the middle beat, out on the last.
  assert.ok(Math.abs(plan.returnGain - 2.7213) < 0.01, `returnGain ${plan.returnGain}`)
  assert.deepEqual(timeline(send, ctx.currentTime + .15).slice(-3),
    [["set", 0, 0], ["ramp", Math.round(plan.returnGain * 1e6) / 1e6, 2], ["ramp", 0, 4]])
  fx.reset()
  assert.deepEqual(lastOps(send, 1), [["target", 0]])
})
test("Calor does not colour a high-frequency-heavy record", t => {
  const {fx} = newRig(t, {audio: warmthRecord(true)})
  assert.deepEqual(fx.fire("calor", block(10_000, 14_000)), {ok: false, reason: "sem-margem"})
})
test("Calor refuses a hot master", t => {
  const {fx} = newRig(t, {audio: warmthRecord(false, true)})
  assert.deepEqual(fx.fire("calor", block(10_000, 14_000)), {ok: false, reason: "sem-margem"})
})

for (const kind of ["subida", "queda"]) {
  test(`first arming ${kind} adds only its wet branch without interrupting either dry path`, t => {
    const connect = t.mock.method(Node.prototype, "connect")
    const {deck, fx} = rig(t)
    assert.equal(fx.rack(), null, "filters and wet buses stay lazy")
    const hpf = t.mock.method(deck.hpf, "disconnect")
    const lpf = t.mock.method(deck.lpf, "disconnect")
    const targets = from => connect.mock.calls.filter(c => c.this === from).map(c => c.arguments[0])
    const [climb] = targets(deck.hpf), [drop] = targets(deck.lpf)

    assert.equal(fx.fire(kind, block(11000, 13000)).state, "armed")
    assert.equal(hpf.mock.callCount(), 0)
    assert.equal(lpf.mock.callCount(), 0)
    assert.equal(fx.rack()[kind].dry, kind === "subida" ? climb : drop)
    assert.deepEqual(Object.keys(fx.rack()), [kind])
    for (const [dry, to] of [[climb, deck.lpf], [drop, deck.voice]]) {
      assert.equal(dry.gain.value, 1)
      assert.deepEqual(dry.gain.events, [])
      assert.equal(targets(dry)[0], to)
      t.mock.method(dry, "disconnect")
    }
    fx.destroy()
    fx.reset()
    fx.destroy()
    assert.equal(hpf.mock.callCount(), 1, "restore only once, even after the engine pauses")
    for (const [from, dry, to] of [[deck.hpf, climb, deck.lpf], [deck.lpf, drop, deck.voice]]) {
      assert.ok(from.disconnect.mock.calls.some(c => c.arguments[0] === dry))
      assert.equal(dry.disconnect.mock.callCount(), 1, "release even the unused dry route")
      assert.equal(targets(from).at(-1), to, "restore the original EQ")
    }
  })
}

test("a later manual sweep leaves the earlier automatic stereo passage intact", t => {
  const {fx} = newRig(t, {audio: stereoRecord()})
  assert.ok(fx.fire("horizonte", block(10_000, 12_000)).ok)
  const sweep = fx.fire("varredura", {})
  assert.equal(sweep.spot.startMs, 12_000)
  assert.equal(fx.state("horizonte"), "armed")
  assert.equal(fx.state("varredura"), "armed")
})

test("a manual loop keeps a running Auto send on the audio clock until its own tail", t => {
  const {fx, deck, at} = newRig(t)
  assert.ok(fx.fire("jato", block(10_000, 14_000)).ok)
  at(850)
  at(1000)
  deck.position = 10_350
  fx.moved({loopWrap: true})
  assert.equal(fx.state("jato"), "on")
  assert.equal(Math.round(fx.audioPositionMs("jato")), 10_850)
  at(3200)
  assert.equal(fx.state("jato"), "off")
})

test("after a loop the next jet can arm at the accent's actual release", t => {
  const {fx, deck, at, events} = newRig(t, {audio: accentRecord()})
  assert.ok(fx.fire("acento", block(10_000, 12_000)).ok)
  at(850)
  at(1000)
  deck.position -= 500
  fx.moved({loopWrap: true})
  assert.ok(fx.fire("jato", block(11_500, 13_500)).ok)
  assert.equal(fx.state("acento"), "on")
  at(1000)
  at(300)
  at(2200)
  assert.deepEqual(events.filter(e => e.state === "off").map(e => [e.kind, e.reason]),
    [["acento", "done"], ["jato", "done"]])
})

test("only hand sweeps whose phrase is out of reach borrow the pad pulse", () => {
  const context = {positionMs: 9_200, bpm: 120, lyrics, beats: 4}
  const loop = {on: true, startMs: 9_130, endMs: 9_630, beats: 1}
  for (const kind of ["subida", "jato", "phaser"]) {
    const phrase = findSpot(kind, context)
    for (const variant of [{on: false}, {beats: null}, {beats: 8, endMs: 13_130}]) {
      assert.deepEqual(findSpot(kind, {...context, loop: {...loop, ...variant}}), phrase)
    }
    for (const beats of [0.5, 1, 2, 4, 8]) {
      const pad = {...loop, beats, endMs: loop.startMs + beats * 500}
      const spot = findSpot(kind, {...context, positionMs: pad.endMs - 180, loop: pad})
      assert.deepEqual([spot.startMs, spot.endMs], [pad.endMs, pad.endMs + 2_000])
    }
  }
  for (const kind of ["eco", "repete", "tremolo", "radio"]) {
    assert.deepEqual(findSpot(kind, {...context, loop}), findSpot(kind, context))
  }
})

test("the forward swell exposes more of the lead-in without changing its last 100 ms or boosting a hot bed", () => {
  const pcm = sungAt2s(), span = {atMs: 2000, swellMs: 1000, takeMs: 500}
  const plain = reverseSwell(pcm, 8000, span)
  const audio = stereoRecord()
  const lead = reverseSwell(pcm, 8000, {...span, leadAudio: audio})
  assert.ok(rms(lead, 3200, 4800) > 2 * rms(plain, 3200, 4800))
  assert.deepEqual(lead.slice(7200), plain.slice(7200))
  assert.equal(Math.abs(lead[0]), 0)
  audio.getChannelData(1).fill(0.95, 8000, 15200)
  assert.deepEqual(reverseSwell(pcm, 8000, {...span, leadAudio: audio}), plain)
})

test("an extended Horizonte holds its measured width on the middle beats and releases on time", t => {
  const audio = stereoRecord(), {fx, at, events} = newRig(t, {audio})
  const base = horizonGain(audio, 10000, 14000)
  assert.ok(fx.fire("horizonte", {...block(10000, 14000), extendedEnvelope: true}).ok)
  at(850)
  const {plan} = events.at(-1)
  assert.equal(plan.sideGain, base)
  assert.equal(plan.wideAtMs, 10500)
  assert.equal(plan.releaseAtMs, 13500)
  const ramps = fx.rack().horizonte.send.gain.events.filter(e => e[1] === base)
  assert.equal(ramps.length, 2)
  assert.equal(fx.rack().horizonte.send.gain.events.at(-1)[1], 0)
  fx.reset()
  assert.equal(fx.state("horizonte"), "off")
})

test("Horizonte keeps the shorter envelope when a loud early side peak rules out a hold", t => {
  const audio = stereoRecord()
  const peak = 10500 * 8
  audio.getChannelData(0)[peak] = 0.77
  audio.getChannelData(1)[peak] = -0.1
  const {fx, events} = newRig(t, {audio})
  assert.ok(fx.fire("horizonte", {...block(10000, 14000), extendedEnvelope: true}).ok)
  const {plan} = events.at(-1)
  assert.equal(plan.sideGain, horizonGain(audio, 10000, 14000))
  assert.equal(plan.wideAtMs, 12000)
  assert.equal(plan.releaseAtMs, undefined)
})

test("high Auto presence raises the approach but preserves the last 100 ms and respects the channel ceiling", () => {
  const pcm = sungAt2s(), audio = stereoRecord()
  const span = {atMs: 2000, swellMs: 1000, takeMs: 500, leadAudio: audio}
  const base = reverseSwell(pcm, 8000, span)
  const high = reverseSwell(pcm, 8000, {...span, presence: "muito"})
  assert.ok(rms(high, 3200, 4800) > 1.45 * rms(base, 3200, 4800))
  assert.deepEqual(high.slice(7200), base.slice(7200))
  audio.getChannelData(0).fill(0.97, 8000, 15200)
  assert.deepEqual(reverseSwell(pcm, 8000, {...span, presence: "muito"}), reverseSwell(pcm, 8000, {...span, leadAudio: null}))
})

test("the three Forrodélico Alta bar settings produce distinct bounded side returns", t => {
  const audio = stereoRecord()
  const l = audio.getChannelData(0), r = audio.getChannelData(1)
  for (let i = 0; i < audio.length; i++) {
    const mid = (l[i] + r[i]) / 2
    l[i] = (mid + l[i]) / 2
    r[i] = (mid + r[i]) / 2
  }
  const {fx, events} = newRig(t, {audio})
  const levels = ["pouco", "normal", "muito"].map(presence => {
    fx.reset()
    assert.ok(fx.fire("horizonte", {...block(10000, 14000), extendedEnvelope: true, presence}).ok)
    return events.at(-1).plan.sideGain
  })
  assert.ok(levels[0] < levels[1] && levels[1] < levels[2] && levels[2] <= 2, levels.join(", "))
})

test("a planned vocal rest uses the beat at the word, independent of when Auto arms", t => {
  const {fx, deck, events, at} = rig(t)
  const beatTimes = Array.from({length: 80}, (_, i) => i <= 22 ? i * 520 : 11440 + (i - 22) * 490)
  const line = {ms: 12000, end_ms: 14000, voice_end_ms: 14000, gap_ms: 500, label: "Passo ligeiro"}
  const move = {id: "voz@0", fromMs: 13510, landMs: 14000, rest: {fromMs: 14000, toMs: 14500}}
  const fire = () => fx.fire("eco", {lyrics: [line], beatTimes, move})
  deck.position = 9900
  assert.equal(fire().state, "armed")
  at(3600)
  assert.ok(events.some(e => e.state === "on" && e.moveId === move.id && e.plan.beatMs === 490))
})

test("a slower landing refuses a planned echo even if the current beat fits", t => {
  const {fx} = rig(t)
  const beatTimes = Array.from({length: 80}, (_, i) => i <= 22 ? i * 480 : 10560 + (i - 22) * 520)
  const line = {ms: 12000, end_ms: 14000, voice_end_ms: 14000, gap_ms: 500, label: "Passo lento"}
  const move = {id: "voz@0", fromMs: 13480, landMs: 14000, rest: {fromMs: 14000, toMs: 14500}}
  assert.equal(fx.fire("eco", {lyrics: [line], beatTimes, move}).ok, false)
})

test("a filtered Repete answer leaves the original gain untouched even on cancellation", t => {
  const {ctx, deck, events, fx, at} = remixRig(t)
  const move = {id: "answer", fromMs: 10_000, landMs: 12_000, sliceBeats: 2, answer: true}
  assert.ok(fx.fire("repete", {move}).ok)
  at(850)
  assert.deepEqual(deck.dry.gain.events, [])
  const bus = fx.rack().repete
  assert.equal(events.at(-1).plan.answerGain, 0.6)
  assert.deepEqual(timeline(bus.answerFilter.frequency, ctx.currentTime + 0.15).slice(-2),
    [["set", 3600, 1], ["exp", 900, 2]])
  assert.deepEqual(timeline(bus.ret.gain, ctx.currentTime + 0.15).filter(([op]) => op === "ramp"),
    [["ramp", 0.6, 1.025], ["ramp", 0, 2]])
  at(1300)
  fx.fire("repete")
  assert.equal(fx.state("repete"), "off")
  assert.deepEqual(deck.dry.gain.events, [])
  assert.deepEqual(lastOps(bus.ret.gain, 1), [["target", 0]])
})

test("the reply requires room in both channels and a quieter second half", async () => {
  const {canAnswer} = await import("../../assets/js/dj/one_click_fx.js")
  const input = (level, spike = false) => {
    const left = Float32Array.from({length: 16000}, (_, i) =>
      (i < 8000 ? 0.2 : level) * Math.sin(i * Math.PI * 800 / 4000) + 0.2 * Math.sin(i * Math.PI * 70 / 4000))
    const right = left.slice()
    if (spike) right[12000] = 0.99
    return {sampleRate: 8000, numberOfChannels: 2, length: left.length, getChannelData: c => c ? right : left}
  }
  assert.ok(canAnswer(input(0.14), 0, 2000))
  for (const audio of [null, input(0.14, true), input(0.2), input(0.3), input(0.01)]) {
    assert.ok(!canAnswer(audio, 0, 2000))
  }
})

test("a loop that wraps in the lead of a throw keeps the press armed for when the record gets there", t => {
  const {ctx, deck, fx, at} = rig(t)
  const {spot} = fx.fire("eco", {lyrics: located})
  at(spot.startMs - 9_000 - 100)
  assert.equal(fx.state("eco"), "on", "scheduled 100 ms ahead, not sounding yet")
  deck.position -= 1_000
  fx.moved({loopWrap: true})
  assert.equal(fx.state("eco"), "armed", "nobody heard it: the throw still waits for its word")
  at(1_000)
  assert.equal(fx.state("eco"), "on")
  const opens = fx.rack().echo.send.gain.events.findLast(([name, value]) => name === "ramp" && value === 1)
  assert.ok(opens[2] > ctx.currentTime, "and opens on the word, after the loop let it through")
})

test("a move past a loop stays armed through its laps instead of being handed back on every one", t => {
  const {deck, events, fx, at} = rig(t)
  assert.equal(fx.fire("jato", {move: {id: "jato@16000", fromMs: 12_000, landMs: 16_000}}).ok, true)
  for (let lap = 0; lap < 4; lap++) {
    at(500)
    deck.position -= 500
    fx.moved({loopWrap: true})
  }
  assert.deepEqual(events.map(e => e.state), ["armed"])
  at(3_000)
  assert.deepEqual(events.map(e => [e.state, e.startMs]), [["armed", 12_000], ["on", 12_000]], "and lands in its place")
})
