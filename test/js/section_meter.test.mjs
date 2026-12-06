import assert from "node:assert/strict"
import test from "node:test"
import {bassAttacks, sectionAnchors} from "./support/section_meter.mjs"

test("two sung sections can resolve different ones even with a louder syncopated accent", () => {
  const beats = Array.from({length: 72}, (_, i) => 500 + i * 500)
  const rate = 2000, pcm = new Float32Array(37 * rate)
  for (const [i, ms] of beats.entries()) {
    const phase = i < 32 ? 1 : 2
    const amplitude = i % 4 === phase ? .55 : .18
    for (let n = 0; n < 180; n++) {
      const envelope = Math.exp(-n / 45) * Math.sin(2 * Math.PI * 75 * n / rate)
      pcm[ms * 2 + n] += amplitude * envelope
      pcm[(ms + 375) * 2 + n] += .85 * envelope
    }
  }
  const lines = [1, 9, 17, 25, 34, 42, 50, 58, 66].map(i => beats[i] + 30)
  const attacks = bassAttacks(beats, pcm, rate)
  assert.ok(attacks[1] > attacks[2])
  const anchors = sectionAnchors(beats, attacks, [lines[0], lines[4]], lines, beats[0])
  assert.deepEqual(anchors.map(a => a.phase), [1, 2])
  assert.deepEqual(anchors.map(a => a.index), [1, 34])
})

test("an ambiguous section retains the preceding count", () => {
  const beats = Array.from({length: 50}, (_, i) => 100 + i * 480)
  const anchors = sectionAnchors(beats, beats.map(() => 1), [beats[10]], [], beats[3])
  assert.equal(anchors[0].phase, 3)
})
