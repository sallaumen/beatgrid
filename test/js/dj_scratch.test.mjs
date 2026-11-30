import test from "node:test"
import assert from "node:assert/strict"
import vm from "node:vm"
import {ensureScratchModule, scratchPhrase, scratchPosition, SCRATCH_WORKLET} from "../../assets/js/dj/scratch.js"

function loadRecord(sampleRate, toneHz) {
  let Processor
  const clock = {sampleRate, currentTime: 0, AudioWorkletProcessor: class { port = {} },
    registerProcessor(_, type) { Processor = type }}
  vm.runInNewContext(SCRATCH_WORKLET, clock)
  const scratch = new Processor()
  const send = data => scratch.port.onmessage({data})
  const pcm = Float32Array.from({length: sampleRate * 3}, (_, i) => .7 * Math.sin(2 * Math.PI * toneHz * i / sampleRate))
  send({type: "load", pcm})
  return {scratch, send, clock}
}

function stroke(sampleRate) {
  const {scratch, send} = loadRecord(sampleRate, 55)
  const block = new Float32Array(Math.round(.01 * sampleRate))
  let power = 0, count = 0
  for (let step = 0; step < 120; step++) {
    const t = step / 100
    const pos = 1 + Math.min(t, .7) - Math.max(0, Math.min(t - .7, .28))
    if (step <= 98) send({type: "scrub", position: pos * sampleRate, t: 1000 * t})
    scratch.process([], [[block]])
    if (step >= 30 && step < 70) {
      for (const s of block) power += s * s
      count += block.length
    }
  }
  return {db: 10 * Math.log10(power / count), position: scratch.x / sampleRate}
}

test("the same hand movement preserves low end and the held record position across sound-card rates", () => {
  const reference = stroke(48000)
  for (const rate of [24000, 44100, 96000]) {
    const actual = stroke(rate)
    assert.ok(Math.abs(actual.db - reference.db) < .15, rate + " Hz changed the bass level")
    assert.ok(Math.abs(actual.position - reference.position) < .001, rate + " Hz moved the held record")
  }
})

function quarterTurnHz(direction, {timestampStep = 0, batchSize = 1, clockScale = 1} = {}) {
  const sampleRate = 48000
  const moves = Array.from({length: 60}, (_, tick) => {
    const t = tick * 2.5
    const stamp = timestampStep ? Math.floor(t / timestampStep) * timestampStep : t
    return [Math.ceil(tick / batchSize) * batchSize * 2.5, direction * tick, stamp * clockScale]
  })
  const samples = handRecording(moves, 180)
  // Count periods in the middle of the sweep, after the needle has picked up speed.
  const crossings = []
  for (let i = sampleRate * .05; i < sampleRate * .115; i++) {
    if (samples[i] < 0 && samples[i + 1] >= 0) {
      crossings.push(i - samples[i] / (samples[i + 1] - samples[i]))
    }
  }
  return sampleRate * (crossings.length - 1) / (crossings.at(-1) - crossings[0])
}

test("a fast quarter turn plays at the hand's pitch in both directions", () => {
  // 59 ticks in 147.5 ms = 1/4 of the DJ2GO2 wheel = 450 ms of record.
  for (const direction of [-1, 1]) {
    const measuredHz = quarterTurnHz(direction)
    assert.ok(Math.abs(measuredHz - 671.19) < 35, direction + " gave " + measuredHz + " Hz")
  }
})

test("fast timestamped sweeps survive batched or millisecond-rounded MIDI delivery", () => {
  for (const timestampStep of [0, 1]) {
    const measuredHz = quarterTurnHz(1, {timestampStep, batchSize: 4})
    assert.ok(Math.abs(measuredHz - 671.19) < 35, timestampStep + " ms gave " + measuredHz + " Hz")
  }
})

test("a batch of unreadable intervals is as restrained as coincident input timestamps", () => {
  const frozen = quarterTurnHz(1, {timestampStep: 1000, batchSize: 4})
  const jitter = quarterTurnHz(1, {clockScale: .01, batchSize: 4})
  assert.ok(frozen > 0 && frozen < 671.19)
  assert.equal(jitter, frozen)
})

function handRecording(moves, durationMs) {
  const sampleRate = 48000
  const {scratch, send} = loadRecord(sampleRate, 220)
  const audio = new Float32Array(Math.round(sampleRate * durationMs / 1000))
  let next = 0
  for (let i = 0; i < audio.length; i += 128) {
    while (next < moves.length && moves[next][0] <= i * 1000 / sampleRate) {
      const [arrival, ticks, stamp = arrival] = moves[next++]
      send({type: "scrub", position: (1.501 + ticks * 1.8 / 236) * sampleRate, t: stamp})
    }
    scratch.process([], [[audio.subarray(i, i + 128)]])
  }
  return audio
}

function peakBetween(audio, fromMs, toMs) {
  return audio.subarray(fromMs * 48, toMs * 48).reduce((p, sample) => Math.max(p, Math.abs(sample)), 0)
}

test("a stationary hand is silent, then the next stroke opens promptly", () => {
  const moves = [[0, 0]]
  for (let i = 1; i <= 60; i++) moves.push([40 + i * 2.5, i])
  for (let t = 200; t <= 440; t += 10) moves.push([t, 60])
  for (let i = 1; i <= 60; i++) moves.push([440 + i * 2.5, 60 - i])
  const audio = handRecording(moves, 600)
  assert.ok(peakBetween(audio, 0, 35) < .0001, "touch without travel")
  assert.ok(peakBetween(audio, 330, 440) < .0001, "held record")
  assert.ok(peakBetween(audio, 445, 455) > .04, "first 12 ms of the new motion")
})

test("the next stroke starts on the held groove after the scratch has gone silent", () => {
  const first = [[0, 0]]
  for (let i = 1; i <= 60; i++) first.push([40 + i * 2.5, i])
  const next = []
  for (let i = 1; i <= 16; i++) next.push([440 + i * 2.5, 60 - i])
  const fromRest = handRecording([[0, 60], ...next], 485)
  const fromMotion = handRecording([...first, ...next], 485)
  const difference = fromMotion.map((sample, i) => sample - fromRest[i])
  assert.ok(peakBetween(difference, 442, 482) < .001)
})

test("slow ticks and a late MIDI packet keep the record audible between movements", () => {
  for (const gaps of [[10, 8, 11, 12, 75], [70, 137, 121, 142], [175, 190, 210, 225]]) {
    const moves = [[0, 0]]
    let t = 0
    for (let tick = 0; tick < 12; tick++) {
      t += gaps[tick % gaps.length]
      moves.push([t, tick + 1])
    }
    const audio = handRecording(moves, t + 25)
    for (const [at] of moves.slice(4)) assert.ok(peakBetween(audio, at - 20, at) > .005)
  }
})

test("the scratch module reports an absent worklet without allocating a URL", async t => {
  const urls = t.mock.method(URL, "createObjectURL")
  assert.equal(await ensureScratchModule({}), false)
  assert.equal(urls.mock.callCount(), 0)
})

test("a refused scratch installation frees its URL and can retry on the next mount", async t => {
  const revoked = t.mock.method(URL, "revokeObjectURL")
  let calls = 0
  const ctx = {audioWorklet: {addModule() {
    calls++
    return calls === 1 ? Promise.reject(new Error("not available yet")) : Promise.resolve()
  }}}
  assert.equal(await ensureScratchModule(ctx), false)
  assert.equal(await ensureScratchModule(ctx), true)
  assert.equal(await ensureScratchModule(ctx), true)
  assert.equal(calls, 2)
  assert.equal(revoked.mock.callCount(), 2)
})

test("the render clock plays a quantized scratch, its answer, rest and two pickups without another JS tick", () => {
  const rate = 48000, {scratch, send, clock} = loadRecord(rate, 220)
  send({type: "pattern", name: "transform", center: rate, depth: rate * .14, start: .1, period: .4})
  const output = new Float32Array(rate * 1.8)
  for (let i = 0; i < output.length; i += 128) {
    clock.currentTime = i / rate
    scratch.process([], [[output.subarray(i, i + 128)]])
  }
  for (const [from, to] of [[100, 120], [303, 330], [510, 525], [1310, 1330], [1510, 1530]]) {
    assert.ok(peakBetween(output, from, to) > .03, `no attack at ${from} ms`)
  }
  for (const [from, to] of [[0, 100], [230, 295], [915, 1295]]) {
    assert.ok(peakBetween(output, from, to) < .0001, `unexpected audio at ${from} ms`)
  }
})

test("one press finishes its phrase and keeps the record silent until another trigger", () => {
  const rate = 48000, {scratch, send, clock} = loadRecord(rate, 220)
  const block = new Float32Array(128)
  for (const name of ["baby", "chop", "transform"]) {
    const start = clock.currentTime
    send({type: "pattern", name, center: rate, depth: rate * .14, start, period: .4})
    for (let i = 0; i < 5 * rate; i += block.length) {
      clock.currentTime = start + i / rate
      scratch.process([], [[block]])
      if (i > 2 * rate) assert.ok(block.every(sample => Math.abs(sample) < .0001),
        name + " restarted while held")
    }
  }
})

test("a pad released in its pickup produces no scheduled stroke", () => {
  const {scratch, send, clock} = loadRecord(48000, 220)
  send({type: "pattern", name: "baby", center: 48000, depth: 8000, start: .2, period: .6})
  send({type: "stop"})
  clock.currentTime = .25
  const output = new Float32Array(128)
  scratch.process([], [[output]])
  assert.ok(output.every(sample => sample === 0))
})

test("slow subdivisions leave the second Baby on its beat, with time to regrip", () => {
  const rate = 48000, {scratch, send, clock} = loadRecord(rate, 220)
  send({type: "pattern", name: "baby", center: rate, depth: rate * .16, start: 0, period: 1.4})
  const output = new Float32Array(rate * 3)
  for (let i = 0; i < output.length; i += 128) {
    clock.currentTime = i / rate
    scratch.process([], [[output.subarray(i, i + 128)]])
  }
  assert.ok(peakBetween(output, 1100, 1380) < .0001, "keep the space before the reply")
  assert.ok(peakBetween(output, 1415, 1460) > .03)
})

test("a long DROP coasts into the catch without an abrupt change of speed", () => {
  const sr = 48000, dt = 1 / 2000
  for (const name of ["scratch_cut", "scribble", "chirp", "spinback", "transform"]) {
    for (const period of [.13, .59, 1.4]) {
      const phrase = scratchPhrase(name, {sampleRate: sr, length: 60 * sr, center: 5 * sr,
        start: 0, period, beats: 8, phase: .7, drop: true, rate: 1.2})
      let previous = phrase.center / sr, speed
      for (let t = dt; t < phrase.end; t += dt) {
        const head = scratchPosition(phrase, t) / sr, next = (head - previous) / dt
        assert.ok(Math.abs(next) <= 2.61, name + " exceeded the stroke speed")
        if (speed != null) assert.ok(Math.abs(next - speed) / dt < 66, name + " changed speed without braking")
        previous = head
        speed = next
      }
    }
  }
})

test("a Baby brings the groove back audibly while a Chop hides that same direction of travel", () => {
  const rate = 48000
  for (const name of ["baby", "chop"]) {
    const {scratch, send, clock} = loadRecord(rate, 330)
    send({type: "pattern", name, center: rate, depth: rate * .16, start: 0, period: .5})
    const output = new Float32Array(rate / 2)
    for (let i = 0; i < output.length; i += 128) {
      clock.currentTime = i / rate
      scratch.process([], [[output.subarray(i, i + 128)]])
    }
    assert.ok(peakBetween(output, 45, 130) > .05, "outgoing attack")
    const pull = peakBetween(output, 300, 370)
    assert.ok(name === "baby" ? pull > .05 : pull < .0001, "fader on return")
  }
})
