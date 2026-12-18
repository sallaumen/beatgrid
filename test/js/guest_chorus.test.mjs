import test from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {runInNewContext} from "node:vm"

// Exercise the exact offline file the DJ opens. A separate module import
// would need a server for the file:// origin on the Mac.
const html = readFileSync(new URL("../../docs/guest-chorus.html", import.meta.url), "utf8")
const code = html.match(/<script id="renderer">([^]*?)<\/script>/)[1]
const {render, wav} = runInNewContext(code + "\n;({render, wav})")

const rate = 8000
function track(hz) {
  const data = Float32Array.from({length: rate * 10}, (_, i) => 0.5 * Math.cos(2 * Math.PI * i * hz / rate))
  return {sampleRate: rate, numberOfChannels: 1, length: data.length, getChannelData: () => data}
}

test("a guest phrase replaces the middle, keeping both sides of the original sample aligned", () => {
  const a = track(100), b = track(200)
  const {original, remix} = render(a, b, [3, 7], [1, 5])
  assert.equal(remix[0].length, 8 * rate)
  for (let channel = 0; channel < 2; channel++) {
    const dry = original[channel], wet = remix[channel]
    assert.deepEqual(wet.slice(0, 2 * rate), dry.slice(0, 2 * rate))
    assert.deepEqual(wet.slice(6 * rate), dry.slice(6 * rate))
    assert.equal(wet[3 * rate + 40], 0.5)
    assert.equal(dry[3 * rate + 40], -0.5)
  }
})

test("reject incompatible clocks, truncated returns, missing audio and non-finite cues", () => {
  const a = track(100), b = track(200)
  for (const range of [[1, 5], [5, 9], [3, 8], [4, 4], [3, NaN]]) {
    assert.throws(() => render(a, b, range, [1, 5]))
  }
  assert.throws(() => render(a, b, [3, 7], [-1, 3]))
  assert.throws(() => render(a, {...b, sampleRate: 44100}, [3, 7], [1, 5]))
  b.getChannelData(0).fill(0)
  assert.throws(() => render(a, b, [3, 7], [1, 5]))
})

test("bounded speed trim, guest level matching and common headroom do not shift the return", () => {
  const a = track(100), b = track(200)
  a.getChannelData(0)[rate] = 1
  b.getChannelData(0).forEach((v, i, data) => { data[i] = v * 1.5 })
  const {original, remix, trim, gain} = render(a, b, [3, 7], [1, 5.02])
  assert.ok(Math.abs(trim - 2/3) < 0.001)
  assert.ok(gain < 0.85 && gain > 0)
  assert.equal(original[0][0], remix[0][0])
  assert.deepEqual(original[0].slice(6 * rate), remix[0].slice(6 * rate))
  for (const samples of [...original, ...remix]) assert.ok(samples.every(s => Math.abs(s) < 0.85))
})

test("writes interleaved stereo 16-bit PCM, without autoplay or a network path", () => {
  const pcm = new DataView(wav([[.5, 0], [-.5, 0]], 48000))
  assert.equal(pcm.byteLength, 52)
  assert.equal(pcm.getUint16(22, true), 2)
  assert.equal(pcm.getUint32(24, true), 48000)
  assert.equal(pcm.getUint32(40, true), 8)
  assert.equal(pcm.getInt16(44, true), 16384)
  assert.equal(pcm.getInt16(46, true), -16384)
  assert.match(html, /default-src 'none'/)
  assert.doesNotMatch(html, /autoplay|\.play\(|https?:|\bfetch\(/i)
})
