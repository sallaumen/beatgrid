import assert from "node:assert/strict"
import {scratchPulse} from "../../../assets/js/dj/scratch.js"

// Synthetic measurement signals. Keep the sample rate of the rig so a scratch
// can find a local pulse and the decoded clock matches the media clock.
const rate = 8000
const recordings = Object.fromEntries(Array.from({length: 9}, (_, i) => {
  const n = i + 1, bpm = 90 + 5 * n, period = 60 * rate / bpm
  const pcm = Float32Array.from({length: 30 * rate}, (_, j) =>
    .06 * Math.sin(2 * Math.PI * 100 * j / rate) + (j % period < 60 ? .7 : 0))
  assert.ok(scratchPulse(pcm, rate, 18, bpm), `missing pulse at ${bpm} BPM`)
  const channels = [pcm, pcm.slice()]
  return [`r${n}`, {duration: 30, length: pcm.length, sampleRate: rate, numberOfChannels: 2, getChannelData: ch => channels[ch]}]
}))

export function decode(t, ctx) {
  t.mock.method(globalThis, "fetch", async src => ({ok: true, arrayBuffer: async () => src}))
  ctx.decodeAudioData = async src => recordings[src]
  t.after(() => { delete ctx.decodeAudioData })
}
