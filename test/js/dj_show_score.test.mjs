import test from "node:test"
import assert from "node:assert/strict"
import {createShow, planShow} from "../../assets/js/dj/show_score.js"

const cue = ms => ({ms, type: "cue", source: "auto", role: "repeated_section", repeat_ms: ms + 12_000})
const track = {
  id: "record", bpm: 120, duration_ms: 120_000,
  markers: [cue(94_000), cue(30_000), cue(65_000), cue(30_100), cue(3_000),
    {ms: 105_000, type: "outro", source: "auto"}, cue(106_000)]
}

function recording() {
  const sampleRate = 1000, duration = 120
  const pcm = Float32Array.from({length: duration * sampleRate}, (_, n) => {
    const level = n >= 65_000 && n < 70_000 ? 0.08 : 0.35
    return level * Math.sin(2 * Math.PI * 80 * n / sampleRate)
  })
  return {duration, sampleRate, numberOfChannels: 1, getChannelData: () => pcm}
}

test("analyzed sections receive a sparse lead that resolves on the measured beat, shaped by the recorded energy", () => {
  const plan = planShow(track, recording())
  assert.deepEqual(plan.map(({kind, atMs, endMs}) => [kind, atMs, endMs]), [
    ["bass_lift", 29_000, 30_000], ["beat_tuck", 64_000, 65_000], ["bass_lift", 93_000, 94_000]
  ])
  assert.equal(new Set(plan.map(e => e.id)).size, plan.length)
})

test("a legacy hot cue or invalid repeat supplies no effect; a DJ-marked chorus does", () => {
  const marks = [
    {ms: 24_000, type: "cue", source: "auto"},
    {...cue(28_000), repeat_ms: 150_000},
    {...cue(29_000), repeat_ms: 28_000},
    {ms: 42_000, type: "cue", source: "manual", label: "refrão"},
    cue(44_000),
    {ms: 48_000, type: "cue", source: "manual", role: "chorus"},
    {...cue(85_000), role: "repeated_vocal"},
  ]
  assert.deepEqual(planShow({...track, markers: marks}, recording()).map(e => e.endMs), [48_000, 85_000])
})

test("no candidates is a decision only after audio analysis is available", t => {
  let audio = null
  const deck = {showTrack: {...track, markers: []}, positionMs: () => 0}
  const show = createShow({}, () => ({deck}), () => audio)
  t.after(() => show.setArmed(false))
  show.setArmed(true)
  assert.equal(show.snapshot().awaitingAudio, true)
  audio = recording()
  show.tick()
  assert.equal(show.snapshot().awaitingAudio, false)
  assert.deepEqual(show.snapshot().events, [])
})

test("a tempo measured after the record was loaded still brings its gestures", t => {
  const deck = {showTrack: {...track, bpm: null}, positionMs: () => 0}
  const show = createShow({}, () => ({deck, until: Infinity}), recording)
  t.after(() => show.setArmed(false))
  show.setArmed(true)
  assert.deepEqual(show.snapshot().events, [])
  deck.showTrack.bpm = track.bpm // what the engine's supplyTempo does
  show.tick()
  assert.deepEqual(show.snapshot().events.map(e => e.endMs), [30_000, 65_000, 94_000])
})
