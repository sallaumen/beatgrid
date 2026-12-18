// A Web Audio stand-in for tests that must see a param DURING its automation: AudioParam
// timelines evaluated the way the Web Audio spec (§1.6 AudioParam, "Computation of Value")
// describes them, a context clock the test advances, scheduled sources that fire onended and
// a connection registry. The other fakes in this suite jump to the last value written, so a
// release that a later cancelScheduledValues removes looks finished to them.
// It renders no audio. It answers "what value does this param have at time t?" and
// "which nodes are still connected?". Its `.value` is exact and reflects a write made in the
// same task, which a browser's does not. A browser still has the last word on sound.

export class SimParam {
  constructor(ctx, value, name) {
    this.ctx = ctx
    this.name = name
    this.intrinsic = value // [[current value]] when no event governs
    this.events = [] // sorted by time, stable
    this.calls = [] // every automation call, for inspection
  }

  get value() { return this.valueAt(this.ctx.currentTime) }
  // Spec: setting .value assigns the slot and calls setValueAtTime(value, currentTime).
  set value(v) { this.setValueAtTime(v, this.ctx.currentTime, "value=") }

  #insert(event) {
    if (!(event.time >= 0)) throw new RangeError(`${this.name}: negative or NaN time ${event.time}`)
    if (!Number.isFinite(event.value)) throw new TypeError(`${this.name}: non-finite value ${event.value}`)
    let i = this.events.length
    while (i > 0 && this.events[i - 1].time > event.time) i--
    this.events.splice(i, 0, event)
  }

  setValueAtTime(value, time, via = "set") {
    this.calls.push([via, value, time, this.ctx.currentTime])
    this.#insert({type: "set", value, time})
    return this
  }

  linearRampToValueAtTime(value, time) {
    this.calls.push(["linear", value, time, this.ctx.currentTime])
    this.#insert({type: "linear", value, time, callTime: this.ctx.currentTime, callValue: this.value})
    return this
  }

  exponentialRampToValueAtTime(value, time) {
    if (value === 0) throw new RangeError(`${this.name}: exponential ramp to 0`)
    this.calls.push(["exp", value, time, this.ctx.currentTime])
    this.#insert({type: "exp", value, time, callTime: this.ctx.currentTime, callValue: this.value})
    return this
  }

  setTargetAtTime(value, time, tau) {
    if (!(tau >= 0)) throw new RangeError(`${this.name}: bad time constant ${tau}`)
    this.calls.push(["target", value, time, this.ctx.currentTime, tau])
    this.#insert({type: "target", value, time, tau})
    return this
  }

  // Spec: removes every event whose time is >= cancelTime. A ramp in flight whose END is
  // after cancelTime is removed too, and the value falls back to the event before it.
  cancelScheduledValues(time) {
    if (!(time >= 0)) throw new RangeError(`${this.name}: negative cancel time`)
    const held = this.valueAt(this.ctx.currentTime)
    this.calls.push(["cancel", null, time, this.ctx.currentTime])
    this.events = this.events.filter(e => e.time < time)
    if (!this.events.length) this.intrinsic = held
    return this
  }

  valueAt(t) {
    const target = (a, at) => a.tau === 0 ? a.target : a.target + (a.v0 - a.target) * Math.exp(-(at - a.t0) / a.tau)
    let value = this.intrinsic, time = -Infinity, active = null
    for (let i = 0; i < this.events.length; i++) {
      const e = this.events[i]
      if (e.type === "set") {
        if (e.time > t) break
        value = e.value; time = e.time; active = null
      } else if (e.type === "target") {
        if (e.time > t) break
        const v0 = active ? target(active, e.time) : value
        active = {target: e.value, tau: e.tau, t0: e.time, v0}
        value = v0; time = e.time
      } else {
        let t0, v0
        if (i === 0) { t0 = e.callTime; v0 = e.callValue }
        else if (active) {
          if (e.callTime >= active.t0) { t0 = e.callTime; v0 = target(active, e.callTime) }
          else { t0 = active.t0; v0 = active.v0 }
        } else { t0 = time; v0 = value }
        if (t < t0) break
        if (t >= e.time || e.time <= t0) { value = e.value; time = e.time; active = null; continue }
        const x = (t - t0) / (e.time - t0)
        if (e.type === "linear") return v0 + (e.value - v0) * x
        return v0 > 0 === e.value > 0 && v0 !== 0 ? v0 * (e.value / v0) ** x : v0
      }
    }
    return active ? target(active, t) : value
  }
}

const DEFAULTS = {gain: 1, frequency: 350, Q: 1, delayTime: 0, pan: 0, detune: 0, threshold: -24, ratio: 12,
  knee: 30, attack: 0.003, release: 0.25, offset: 1, playbackRate: 1}

let serial = 0
export class SimNode {
  constructor(ctx, type) {
    this.ctx = ctx
    this.type = type
    this.id = ++serial
    this.outputs = new Set()
    this.inputs = new Set()
    for (const [name, value] of Object.entries(DEFAULTS)) this[name] = new SimParam(ctx, value, `${type}#${this.id}.${name}`)
    ctx.nodes.add(this)
  }
  connect(dest) {
    if (dest instanceof SimNode) { this.outputs.add(dest); dest.inputs.add(this) }
    return dest
  }
  disconnect(dest) {
    if (dest === undefined) {
      for (const d of this.outputs) d.inputs.delete(this)
      this.outputs.clear()
    } else if (typeof dest === "object") {
      if (!this.outputs.has(dest)) throw new Error(`InvalidAccessError: ${this.type}#${this.id} is not connected to ${dest.type}#${dest.id}`)
      this.outputs.delete(dest)
      dest.inputs.delete(this)
    }
  }
}

class SimSource extends SimNode {
  constructor(ctx, type) { super(ctx, type); this.startAt = null; this.stopAt = Infinity; this.ended = false }
  start(when = this.ctx.currentTime, offset = 0) {
    if (this.startAt !== null) throw new Error("InvalidStateError: start called twice")
    if (when < 0) throw new RangeError("negative start time")
    this.startAt = Math.max(when, this.ctx.currentTime)
    this.offset0 = offset
    this.ctx.sources.add(this)
  }
  stop(when = this.ctx.currentTime) {
    if (this.startAt === null) throw new Error("InvalidStateError: stop before start")
    if (when < 0) throw new RangeError("negative stop time")
    if (!this.ended) this.stopAt = Math.max(when, this.ctx.currentTime)
  }
  // When this source would end on its own (a buffer running out), in context seconds.
  naturalEnd() {
    if (this.type !== "bufferSource" || !this.buffer || this.loop) return Infinity
    return this.startAt + (this.buffer.duration - (this.offset0 || 0)) / (this.playbackRate.value || 1)
  }
}

export class SimContext extends EventTarget {
  constructor({sampleRate = 44100, currentTime = 100} = {}) {
    super()
    this.sampleRate = sampleRate
    this.currentTime = currentTime
    this.state = "running"
    this.nodes = new Set()
    this.sources = new Set()
    this.destination = Object.assign(new SimNode(this, "destination"), {maxChannelCount: 2})
    this.audioWorklet = {addModule: async () => {}}
    this.created = {}
  }
  #node(type, extra = {}) {
    this.created[type] = (this.created[type] || 0) + 1
    return Object.assign(new SimNode(this, type), extra)
  }
  createGain() { return this.#node("gain") }
  createBiquadFilter() {
    const node = this.#node("biquad")
    node.gain.intrinsic = 0
    node.type = "lowpass"
    return node
  }
  createDelay(max = 1) {
    if (!(max > 0 && max < 180)) throw new Error(`NotSupportedError: createDelay(${max})`)
    return this.#node("delay", {maxDelay: max})
  }
  createAnalyser() { return this.#node("analyser", {fftSize: 2048, getFloatTimeDomainData(a) { a.fill(0) }}) }
  createChannelMerger() { return this.#node("merger") }
  createChannelSplitter() { return this.#node("splitter") }
  createDynamicsCompressor() { return this.#node("compressor") }
  createWaveShaper() { return this.#node("shaper") }
  createConvolver() { return this.#node("convolver") }
  createStereoPanner() { return this.#node("panner") }
  createMediaElementSource() { return this.#node("mediaSource") }
  createMediaStreamDestination() { return this.#node("streamDest", {stream: {getTracks: () => []}}) }
  createBuffer(channels, length, sampleRate) {
    const data = Array.from({length: channels}, () => new Float32Array(length))
    return {numberOfChannels: channels, length, sampleRate, duration: length / sampleRate, getChannelData: ch => data[ch]}
  }
  #source(type) {
    this.created[type] = (this.created[type] || 0) + 1
    const source = new SimSource(this, type)
    return source
  }
  createBufferSource() { return this.#source("bufferSource") }
  createConstantSource() { return this.#source("constantSource") }
  createOscillator() { return this.#source("oscillator") }
  resume() { this.state = "running"; return Promise.resolve() }

  // Move the audio clock and end the scheduled sources that are due.
  advance(seconds) {
    this.currentTime += seconds
    for (const source of [...this.sources]) {
      const end = Math.min(source.stopAt, source.naturalEnd())
      if (end - this.currentTime < 1 / this.sampleRate) {
        this.sources.delete(source)
        source.ended = true
        source.onended?.()
      }
    }
  }
  // Nodes that still have a connection on either side, by type.
  connected() {
    const count = {}
    for (const node of this.nodes) if (node.outputs.size || node.inputs.size) count[node.type] = (count[node.type] || 0) + 1
    return count
  }
}

// The media element the engine tests use, with a clock the script moves.
export class SimMedia extends EventTarget {
  paused = true
  ended = false
  readyState = 3
  currentTime = 0
  duration = 60
  playbackRate = 1
  preservesPitch = true
  error = null
  seeking = false
  load() { this.ended = false; this.currentTime = 0 }
  removeAttribute(name) { delete this[name] }
  play() { this.paused = false; this.ended = false; return Promise.resolve() }
  pause() { this.paused = true }
}
