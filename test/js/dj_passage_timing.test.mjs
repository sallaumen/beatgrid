import assert from "node:assert/strict"
import test from "node:test"
import {autoTransition, clampExitMs, endingRestHeardMs, fitScale, introWindowS, openingRestMs, passageExit, remainingRestMs, silentLeadMs} from "../../assets/js/dj/passage_timing.js"

// A 200 s record whose last sound is at 197 s, alone in the room at its own speed.
const playing = (facts = {}, ending = {}) => ({durationS: 200, positionMs: 190_000, rate: 1, looping: false, program: true,
  ringing: false, effects: false, dry: true, waiting: false,
  ending: {durationS: 200, firstSoundS: 0, lastSoundS: 197, fades: false, ...ending}, ...facts})
// The next one waits at its start, with 300 ms of recorded silence.
const waiting = (facts = {}, ending = {}) => playing({program: false, waiting: true, ...facts}, {firstSoundS: 0.3, ...ending})

const natural = {type: "cut", finish_at_end: true, ending_gap_ms: 500, from_ms: 200_000, to_ms: 0, pair_rest: true}
const breather = {type: "echo", breather: 3, from_ms: 150_000}
const marked = {type: "crossfade", from_ms: 150_000}
const exit = (transition, from, to = waiting(), postponeMs) => passageExit(transition, from, to, postponeMs).ms

test("a marked exit is kept inside the real file, and W pushes it", () => {
  assert.equal(exit(marked, playing()), 150_000)
  assert.equal(exit(marked, playing(), waiting(), 8000), 158_000)
  assert.equal(exit({type: "fade", from_ms: 240_000}, playing()), 198_500, "never past the last second and a half")
  assert.equal(exit({type: "fade", from_ms: 20_000}, playing()), 100_000, "never in the first half")
  assert.equal(exit({type: "fade", from_ms: null}, playing()), 192_000, "no mark: eight seconds before the end")
  assert.equal(clampExitMs(150_000, NaN), 150_000, "before the media reports a length, the server's mark stands")
  assert.equal(clampExitMs(null, NaN), Infinity)
})

test("a natural ending leaves at the end, or after its rest when the file ends in silence", () => {
  assert.equal(exit(natural, playing({}, {lastSoundS: 199.5})), 200_000, "a short breath stays intact")
  assert.equal(exit(natural, playing()), 197_200, "500 ms of rest, 300 of them recorded before the next one")
  assert.equal(exit({...natural, pair_rest: false}, playing()), 197_500, "nothing recorded counts without the server's word")
  assert.equal(exit(natural, playing({rate: 1.25})), 197_250, "the rest is room time: a faster record covers more of itself")
})

test("anything that contradicts the measurement sends a natural ending back to the end", () => {
  const cases = {
    "another file's measurement": playing({}, {durationS: 200.3}),
    "no measurement": playing({ending: null}),
    "echo still in the air": playing({ringing: true}),
    "an effect sounding": playing({effects: true}),
    "two records in the room": playing({program: false}),
  }
  for (const [why, from] of Object.entries(cases)) assert.equal(exit(natural, from), 200_000, why)
})

test("a breather leaves four seconds before the end, or at the last sound of a long silence", () => {
  assert.deepEqual(passageExit(breather, playing(), waiting()), {ms: 196_000, padded: false})
  const long = {lastSoundS: 190}
  assert.deepEqual(passageExit(breather, playing({}, long), waiting()), {ms: 190_000, padded: true})
  assert.equal(passageExit(breather, playing({ringing: true}, long), waiting()).padded, false)
  assert.equal(passageExit(breather, playing({rate: 3}, long), waiting()).padded, false, "ten recorded seconds last 3.3 in the room")
})

test("AUTO blends a natural cut only over a measured fade that both decks still match", () => {
  const suggested = {...natural, blend_tail: true}
  const fading = (facts = {}, ending = {}) => playing(facts, {lastSoundS: 199.8, fades: true, ...ending})
  assert.deepEqual(autoTransition(suggested, fading(), waiting()),
    {...suggested, type: "crossfade", finish_at_end: false, from_ms: 195_000})

  const refused = {
    "the server did not suggest it": [natural, fading(), waiting()],
    "the file does not fade": [suggested, playing({}, {lastSoundS: 199.8}), waiting()],
    "too late to fit": [suggested, fading({positionMs: 195_600}), waiting()],
    "the outgoing record is pitched": [suggested, fading({rate: 1.02}), waiting()],
    "the outgoing record loops": [suggested, fading({looping: true}), waiting()],
    "the outgoing mix is coloured": [suggested, fading({dry: false}), waiting()],
    "the incoming mix is coloured": [suggested, fading(), waiting({dry: false})],
    "the DJ cued the next one": [suggested, fading(), waiting({waiting: false})],
    "the next one opens in a long silence": [suggested, fading(), waiting({}, {firstSoundS: 0.81})],
  }
  for (const [why, [transition, from, to]] of Object.entries(refused)) assert.equal(autoTransition(transition, from, to), transition, why)
  assert.equal(autoTransition(suggested, fading(), waiting(), 8000), suggested, "the DJ postponed it")
})

test("the next record's opening counts only while it waits where the set left it", () => {
  assert.equal(openingRestMs(natural, waiting()), 300)
  assert.equal(openingRestMs(natural, waiting({rate: 1.5})), 200)
  for (const to of [null, waiting({waiting: false}), waiting({looping: true}), waiting({}, {durationS: 201})]) assert.equal(openingRestMs(natural, to), null)
  assert.equal(openingRestMs({...natural, to_ms: 1200}, waiting()), null)
})

const pcm = (samples, right = samples) => ({sampleRate: 100, length: samples.length, duration: samples.length / 100,
  numberOfChannels: 2, getChannelData: channel => channel ? right : samples})

test("a cut skips digital silence at the start, never a sound", () => {
  const silent = new Float32Array(100), pickup = Float32Array.from(silent)
  pickup[10] = 0.0001
  assert.equal(silentLeadMs(natural, waiting(), pcm(silent)), 220, "80 ms of preroll stay")
  assert.equal(silentLeadMs(natural, waiting(), pcm(silent, pickup)), 0)
  assert.equal(silentLeadMs(natural, waiting(), null), 0)
  assert.equal(silentLeadMs(breather, waiting(), pcm(silent)), 0)
})

test("a rest already recorded is not counted twice", () => {
  const ending = quiet => Float32Array.from({length: 200}, (_, i) => i < 200 - quiet ? 0.5 : 0)
  const from = playing({durationS: 2})
  assert.equal(remainingRestMs(pcm(ending(20)), from, 500), 300)
  assert.equal(remainingRestMs(pcm(ending(20), ending(5)), from, 500), 450, "the louder channel ends the rest")
  assert.equal(remainingRestMs(pcm(ending(20)), playing({durationS: 3}), 500), 500, "another file says nothing")

  assert.equal(endingRestHeardMs(playing(), 10_000), 3000)
  assert.equal(endingRestHeardMs(playing(), 1200), 1200, "only what the room heard since the passage began")
  assert.equal(endingRestHeardMs(playing({effects: true}), 10_000), 0)
})

test("a transition shrinks to the runway left and to the next record's first section", () => {
  assert.equal(fitScale({lengthS: 8}), 1)
  assert.equal(fitScale({runwayS: 60, introS: 30, lengthS: 8}), 1)
  assert.equal(fitScale({runwayS: 4.3, lengthS: 8}), 0.5)
  assert.equal(fitScale({runwayS: 60, introS: 6, lengthS: 8, inRate: 1.5}), 0.5)
  assert.equal(fitScale({runwayS: 0.1, lengthS: 8}), 0.05, "always a short ramp")

  const chorus = ms => ({ms, type: "cue", source: "manual", role: "chorus"})
  const track = {duration_ms: 200_000, markers: [chorus(90_000), chorus(30_000), {ms: 20_000, type: "cue", source: "manual"}]}
  assert.equal(introWindowS(null, 0), null)
  assert.equal(introWindowS({markers: null}, 0), null)
  assert.equal(introWindowS(track, 12_000), 18, "a plain cue is not a section")
  assert.equal(introWindowS(track, 29_500), 60.5, "the section it enters on does not count")
})
