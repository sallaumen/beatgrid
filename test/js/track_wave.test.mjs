import assert from "node:assert/strict"
import test from "node:test"
import {mountTrackWave} from "../../assets/js/track_wave.js"

function fixture(t, view) {
  const bars = [], answers = {}
  const pen = {scale() {}, fillRect: (x, y, w, h) => bars.push(h)}
  const canvas = {clientWidth: 9, clientHeight: 10, getContext: () => pen}
  const globals = {
    devicePixelRatio: 1, getComputedStyle: () => ({color: "#fff"}),
    ResizeObserver: class { observe() {} disconnect() {} },
    fetch: url => new Promise(resolve => { answers[url] = resolve }),
  }
  for (const [key, value] of Object.entries(globals)) {
    const old = Object.getOwnPropertyDescriptor(globalThis, key)
    Object.defineProperty(globalThis, key, {configurable: true, value})
    t.after(() => old ? Object.defineProperty(globalThis, key, old) : delete globalThis[key])
  }
  const reply = (url, levels) =>
    answers[url]({ok: Boolean(levels), arrayBuffer: async () => Uint8Array.from(levels).buffer})
  return {wave: mountTrackWave(canvas, view), bars, reply}
}

test("each bar takes the loudest slice it covers, against the record's own peak", async t => {
  const {wave, bars, reply} = fixture(t)
  const shown = wave.show("/a")
  reply("/a", [10, 50, 0, 100, 25, 5])
  assert.equal(await shown, true)
  assert.deepEqual(bars, [5, 10, 2.5])
})

test("a slow answer for the previous record never lands on the next one", async t => {
  const {wave, bars, reply} = fixture(t)
  const first = wave.show("/a"), second = wave.show("/b")
  reply("/b", null)
  assert.equal(await second, false)
  reply("/a", [100, 100, 100])
  assert.equal(await first, false)
  assert.deepEqual(bars, [])
})

test("a stretch that starts before the record leaves that part blank", async t => {
  const {wave, bars, reply} = fixture(t, {from: -.5, to: 1})
  const shown = wave.show("/a")
  reply("/a", [100, 50])
  await shown
  assert.deepEqual(bars, [10, 5])
})
