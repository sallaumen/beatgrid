import assert from "node:assert/strict"
import {execFileSync} from "node:child_process"

// Tap the actual studio source in parallel with its normal destination. Never start or seek it here.
export function observeStudioSignal() {
  window.studioTaps = []
  const original = AudioBufferSourceNode.prototype.connect
  AudioBufferSourceNode.prototype.connect = function(destination, ...args) {
    const result = original.call(this, destination, ...args)
    if (destination !== this.context.destination) return result
    const meter = this.context.createScriptProcessor(1024, 2, 1)
    const tap = {context: this.context, frames: [], length: this.buffer.duration}
    window.studioTaps.push(tap)
    meter.onaudioprocess = ({inputBuffer}) => {
      if (tap.frames.length >= 60) return
      const left = inputBuffer.getChannelData(0), right = inputBuffer.getChannelData(1)
      tap.frames.push(Float32Array.from(left, (v, i) => (v + right[i]) / 2))
    }
    original.call(this, meter)
    meter.connect(destination)
    return result
  }
}

const rate = 8000
function filtered(args, input) {
  const bytes = execFileSync("ffmpeg", ["-nostdin", "-v", "error", ...args, "-af",
    "highpass=f=180,lowpass=f=3200", "-ac", "1", "-ar", String(rate), "-f", "f32le", "pipe:1"], {input})
  return new Float32Array(bytes.buffer, bytes.byteOffset, bytes.byteLength / 4)
}

function locate(reference, sample) {
  let best = -Infinity, at = 0, energy = 0, targetEnergy = 0
  for (let i = 0; i < sample.length; i++) {
    targetEnergy += sample[i] ** 2
    energy += reference[i] ** 2
  }
  for (let offset = 0; offset + sample.length <= reference.length; offset++) {
    let dot = 0
    for (let i = 0; i < sample.length; i++) dot += reference[offset + i] * sample[i]
    const score = dot / Math.sqrt(Math.max(1e-14, energy * targetEnergy))
    if (score > best) { best = score; at = offset }
    if (offset + sample.length < reference.length) energy += reference[offset + sample.length] ** 2 - reference[offset] ** 2
  }
  return {at, score: best}
}

export async function measure(page, index, source, targetMs, description) {
  await page.waitForFunction(i => window.studioTaps[i]?.frames.length >= 56, index)
  const capture = await page.evaluate(i => {
    const tap = window.studioTaps[i]
    const bytes = new Uint8Array(tap.frames.length * tap.frames[0].byteLength)
    tap.frames.forEach((frame, n) => bytes.set(new Uint8Array(frame.buffer), n * frame.byteLength))
    let text = ""
    for (let n = 0; n < bytes.length; n += 8192) text += String.fromCharCode(...bytes.subarray(n, n + 8192))
    return {pcm: btoa(text), rate: tap.context.sampleRate, length: tap.length}
  }, index)
  const pcm = filtered(["-f", "f32le", "-ar", String(capture.rate), "-ac", "1", "-i", "pipe:0"], Buffer.from(capture.pcm, "base64"))
  const first = pcm.findIndex(v => Math.abs(v) > 0.001)
  assert(first >= 0, "studio output is silent")
  const startMs = Math.max(0, targetMs - 500)
  const reference = filtered(["-i", source, "-ss", String(startMs / 1000), "-t", "2"])
  for (const ms of [50, 250, 500]) {
    const i = first + ms * rate / 1000
    const sample = pcm.subarray(i, i + rate / 5)
    assert.equal(sample.length, rate / 5)
    const {at, score} = locate(reference, sample)
    const error = startMs + at * 1000 / rate - ms - targetMs
    console.log(JSON.stringify({description, windowMs: ms, errorMs: error, correlation: +score.toFixed(4)}))
    assert(Math.abs(error) <= 10 && score >= 0.90, "studio output must line up with the reference MP3")
  }
  return capture.length
}
