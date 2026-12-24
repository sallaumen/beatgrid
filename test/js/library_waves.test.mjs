import test from "node:test"
import assert from "node:assert/strict"
import {RULER_MS, silhouette} from "../../assets/js/library_waves.js"

const levels = new Uint8Array(600).fill(200)

test("the same minute is as wide in every record, and the ruler cuts the longest", () => {
  const bars = ms => silhouette(levels, ms, 600).length
  assert.equal(bars(RULER_MS), 200)
  assert.equal(bars(RULER_MS / 2), 100)
  assert.equal(bars(RULER_MS * 3), 200)
  assert.equal(bars(0), 0)
})

test("height is loudness, not the record's own peak", () => {
  const quiet = silhouette(new Uint8Array(600).fill(60), 180_000, 600)
  const loud = silhouette(levels, 180_000, 600)
  assert(quiet[10] < loud[10] * .6 && quiet.every(level => level === quiet[0]))
  assert(loud.every(level => level > 0 && level <= 1))
})

test("each bar reads its own stretch, also past what the ruler shows", () => {
  const half = Uint8Array.from({length: 600}, (_, n) => n < 300 ? 0 : 255)
  const bars = silhouette(half, 180_000, 600)
  assert.equal(bars.length, 120)
  assert.equal(bars[58], 0)
  assert.equal(bars[61], 1)
  // Ten minutes: the ruler ends at the half, before the sound arrives.
  assert(silhouette(half, RULER_MS * 2, 600).every(level => level === 0))
})
