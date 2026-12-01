import assert from "node:assert/strict"
import test from "node:test"
import {ROOM_TAIL_MS, roomImpulse} from "../../assets/js/dj/one_click_fx.js"

const RATE = 44_100
const db = x => 10 * Math.log10(x + 1e-20)
const energy = (data, fromS, toS) => {
  let sum = 0
  for (let i = Math.floor(fromS * RATE); i < Math.min(data.length, toS * RATE); i++) sum += data[i] * data[i]
  return sum
}
// A crude split good enough to compare how bands decay: a moving average keeps the lows,
// the first difference keeps the highs.
const lows = data => { const out = new Float32Array(data.length); let acc = 0
  for (let i = 0; i < data.length; i++) { acc += data[i] - (data[i - 32] ?? 0); out[i] = acc / 32 } return out }
const highs = data => Float32Array.from(data, (x, i) => x - (data[i - 1] ?? 0))

test("the room decays 60 dB over its stated tail, not before and not after", () => {
  const [left] = roomImpulse(RATE)
  const tail = ROOM_TAIL_MS / 1000
  // Energy per 50 ms window, relative to the loudest window.
  const windows = []
  for (let t = 0; t + .05 <= left.length / RATE; t += .05) windows.push(db(energy(left, t, t + .05)))
  const peak = Math.max(...windows)
  const at = s => windows[Math.round(s / .05)] - peak
  assert.ok(at(tail * .5) < -20 && at(tail * .5) > -40, `halfway: ${at(tail * .5).toFixed(1)} dB`)
  assert.ok(at(tail - .05) < -50, `at the stated tail: ${at(tail - .05).toFixed(1)} dB`)
})

test("the highs die before the lows, like air and walls do", () => {
  const [left] = roomImpulse(RATE)
  const fall = band => db(energy(band, 1.2, 1.5)) - db(energy(band, .1, .4))
  const high = fall(highs(left)), low = fall(lows(left))
  assert.ok(high < low - 10, `highs fall ${high.toFixed(1)} dB, lows ${low.toFixed(1)} dB`)
})

test("the first 80 ms carry discrete reflections, then a diffuse tail", () => {
  const [left] = roomImpulse(RATE)
  const early = left.subarray(0, Math.round(.08 * RATE))
  const rms = Math.sqrt(energy(left, 0, .08) / early.length)
  const peak = Math.max(...early.map(Math.abs))
  assert.ok(peak > 4 * rms, `reflections stand out (peak ${peak.toFixed(3)}, rms ${rms.toFixed(3)})`)
})

test("left and right are different rooms, so the tail is wide, and the room is the same every load", () => {
  const [left, right] = roomImpulse(RATE)
  let lr = 0, ll = 0, rr = 0
  for (let i = 0; i < left.length; i++) { lr += left[i] * right[i]; ll += left[i] ** 2; rr += right[i] ** 2 }
  assert.ok(Math.abs(lr / Math.sqrt(ll * rr)) < 0.3)
  const [again] = roomImpulse(RATE)
  assert.deepEqual(again.subarray(0, 64), left.subarray(0, 64))
})
