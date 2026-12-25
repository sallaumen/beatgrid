// A diagnostic test tone from the rig, shaped by its measured dry-path gain.
// No wet tail, room response or device modelling. Never opens an output device.
import {readFileSync, writeFileSync} from "node:fs"
import {join} from "node:path"
import {stereoRecord} from "../js/support/sim_rig.mjs"
import assert from "node:assert/strict"

const dir = process.argv[2]
const rate = 16000
const input = stereoRecord(10, rate).getChannelData(0)
function tone(name) {
  const trace = JSON.parse(readFileSync(join(dir, name + ".json"), "utf8"))
  assert.equal(trace.length, 1150)
  const samples = new Int16Array(input.length)
  for (let i = 0; i < input.length; i++) {
    const time = Math.max(0, i * 100 / rate - 1)
    const a = Math.floor(time), f = time - a
    const gain = trace[a] * (1 - f) + trace[a + 1] * f
    assert.ok(gain >= 0 && gain <= 2)
    const edge = Math.min(1, i / 320, (input.length - i) / 320)
    samples[i] = Math.round(input[i] * gain * edge * 16000)
  }
  return samples
}
const before = tone("retry"), after = tone("candidate")
const samples = [...before, ...new Int16Array(rate), ...after]
const bytes = Buffer.alloc(44 + samples.length * 2)
bytes.write("RIFF")
bytes.writeUInt32LE(bytes.length - 8, 4)
bytes.write("WAVEfmt ", 8)
for (const [off, value] of [[16, 16], [24, rate], [28, rate * 2], [40, bytes.length - 44]]) {
  bytes.writeUInt32LE(value, off)
}
for (const [off, value] of [[20, 1], [22, 1], [32, 2], [34, 16]]) bytes.writeUInt16LE(value, off)
bytes.write("data", 36)
samples.forEach((sample, i) => bytes.writeInt16LE(sample, 44 + 2 * i))
writeFileSync(join(dir, "eco-antes-depois.wav"), bytes, {flag: "wx", mode: 0o600})
