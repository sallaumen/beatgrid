import test from "node:test"
import assert from "node:assert/strict"
import {planShow} from "../../assets/js/dj/show_score.js"

const cue = ms => ({ms, type: "cue", source: "auto"})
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
