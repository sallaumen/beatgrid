import assert from "node:assert/strict"
import test from "node:test"
import {scratchPulse} from "../../assets/js/dj/scratch.js"

const sampleRate = 12000
const period = .625
const first = .17

test("a bass attack under sustained harmony and offbeat metal sets the pad pulse", () => {
  const pcm = new Float32Array(8 * sampleRate)
  for (let i = 0; i < pcm.length; i++) {
    const t = i / sampleRate
    const phase = ((t - first) % period + period) % period
    const offbeat = (phase + period * .5) % period
    pcm[i] = .36 * Math.sin(2 * Math.PI * 417 * t + .27 * Math.sin(7 * t)) +
      .14 * Math.sin(2 * Math.PI * 50 * t) * Math.exp(-15 * phase) +
      .28 * Math.sin(2 * Math.PI * 3100 * t) * Math.exp(-48 * offbeat)
  }
  const grid = scratchPulse(pcm, sampleRate, 4, 96)
  assert.ok(grid)
  assert.ok(Math.abs(grid.period - period) < .018, "stay on the marked tactus")
  const error = (grid.origin - first) / period
  assert.ok(Math.abs(error - Math.round(error)) * period < .045, "phase follows bass attacks")
})

test("a BPM tag alone gives sustained audio no measured phase", () => {
  const pcm = Float32Array.from({length: 8 * sampleRate}, (_, i) => .25 * Math.sin(2 * Math.PI * 360 * i / sampleRate))
  assert.equal(scratchPulse(pcm, sampleRate, 4, 96), null)
})
