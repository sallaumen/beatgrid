import test from "node:test"
import assert from "node:assert/strict"
import { suspensionProfile } from "../../assets/js/dj/fx_tonal.js"

const rate = 44100
const audio = fn => {
  const pcm = Float32Array.from({length: 4 * rate}, (_, i) => fn(i / rate))
  return {sampleRate: rate, numberOfChannels: 1, getChannelData: () => pcm}
}
test("Suspensão sustains the measured spectral family rather than replaying its notes", () => {
  const input = audio(t => .21 * Math.sin(2 * Math.PI * 440 * t) +
    .08 * Math.sin(2 * Math.PI * 880 * t) + .08 * Math.sin(2 * Math.PI * 73 * t) * Math.exp(-(t % .5) / .05))
  const profile = suspensionProfile(input, 0, 4000)
  assert.ok(profile)
  assert.ok(profile.partials.some(p => Math.abs(p.hz - 440) < 3))
  assert.ok(profile.partials.some(p => Math.abs(p.hz - 880) < 3))
  assert.ok(profile.partials.every(p => p.hz >= 260 && p.hz <= 1900 && p.gain > 0))
  assert.equal(suspensionProfile(input, 0, 4000), profile)
})
test("Suspensão declines a silent, unpitched or changing passage", () => {
  let seed = 2
  const noise = () => {seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0; return .2 * (seed / 2**32 - .5)}
  assert.equal(suspensionProfile(audio(() => 0), 0, 4000), null)
  assert.equal(suspensionProfile(audio(noise), 0, 4000), null)
  assert.equal(suspensionProfile(audio(t => .2 * Math.sin(2 * Math.PI * (300 * t + 150 * t * t))), 0, 4000), null)
})
