import {attacks, beatGrid, bandPulse} from "./pulse.js"

// Real turntable scratch via an AudioWorklet. The deck's mono PCM is read back
// and forth at the platter's velocity (negative = reverse) — so it SOUNDS like
// a record, not a seek. The node feeds the deck's own chain (filter → fader →
// crossfader), so scratches respect the mix.
//
// The hand arrives as sparse position commands (~60 Hz pointermoves, with
// jitter and coalesced bursts). Playing those raw is a staircase: velocity
// steps at the command rate square-wave-FM the audio — the robotic buzz — and
// burst-spiked velocity estimates fire like a machine gun. The fix, chosen by
// offline simulation of both artifacts: reconstruct the velocity the way DVS
// software filters timecode — take the MEAN velocity of each command interval
// (from sender timestamps, so delivery jitter can't spike it) and smooth it
// with a two-pole cascade. The head integrates that smooth velocity — position
// is never JUMPED mid-stroke (jumps click) — but a gentle ~1 Hz error bleed
// keeps steering it back to the commanded position, so hold-overshoot, clamped
// flicks and even a protocol hiccup (a lost "stop") stay transient instead of
// accumulating. Costs ~35 ms of hand-to-ear lag — less than a Bluetooth
// controller. Reads use Catmull-Rom cubic interpolation, plus a velocity-
// scaled one-pole that tames the aliasing hiss of fast passes. Shipped as a
// string + Blob URL, so no extra esbuild entry.

// Four strokes form a call and response: a long push, a shorter reply, a
// rest, then two tight pickups. A cut closes on the return of a chirp;
// transform opens twice over a single slow push. Shared by audio and platter.
export function strokeOffset(name, cycles) {
  const count = Math.floor(cycles), beat = count % 4
  let phase = cycles - count
  if (beat === 2) return 0
  if (beat === 3) phase = (phase * 2) % 1
  const turn = name === "transform" ? .8 : beat === 1 ? .25 : .42
  const end = name === "transform" ? .96 : beat === 1 ? .58 : .86
  const depth = beat === 1 ? .64 : beat === 3 ? .48 : 1
  const path = phase < turn ? phase / turn : Math.max(0, (end - phase) / (end - turn))
  return depth * (1 - Math.cos(Math.PI * path)) / 2
}

function strokeOpen(name, cycles) {
  const count = Math.floor(cycles)
  if (count % 4 === 2) return false
  let phase = cycles - count
  if (count % 4 === 3) phase = (phase * 2) % 1
  if (name === "transform") return phase < .27 || (phase >= .5 && phase < .75)
  if (name === "chop") return phase < (count % 4 === 1 ? .25 : .42)
  return phase < (count % 4 === 1 ? .58 : .86)
}

export const SCRATCH_WORKLET = `
const strokeOffset = ${strokeOffset.toString()}
const strokeOpen = ${strokeOpen.toString()}
class ScratchProcessor extends AudioWorkletProcessor {
  constructor() {
    super()
    this.pcm = null
    this.len = 0
    this.x = 0        // read head, fractional samples (glides; never jumps mid-stroke)
    this.v = 0        // heard velocity, samples/output-sample (negative = reverse)
    this.v1 = 0       // first pole of the velocity smoother
    this.targetV = 0  // mean hand velocity over the last command interval
    this.previousPos = 0
    this.previousInterval = 0
    this.lastPos = 0
    this.lastT = 0    // sender clock (ms) of the last scrub
    this.sinceCmd = 1e9
    this.active = false
    this.pattern = null
    this.nextPattern = null
    this.g = 0        // smoothed gain — kills the click on start/stop
    this.lp = 0       // anti-alias pole
    this.xp = 0       // DC-blocker state (a platter held still is silence)
    this.yp = 0
    this.ref = 0      // smoothed hand position the bleed measures against
    this.K = 1 - Math.exp((-2 * Math.PI * 22) / sampleRate) // smoother corner, per pole
    this.K2 = 1 - Math.exp((-2 * Math.PI * 11) / sampleRate) // bleed-reference smoother
    this.HOLD = Math.round(0.06 * sampleRate) // command silence -> the hand is holding still
    this.quietAfter = this.HOLD
    this.VMAX = 32 // a hard backspin flick; the anti-alias pole covers the sound up there
    // Keep the 48 kHz platter response and bass cutoff when the output device changes rate.
    const rateRatio = 48000 / sampleRate
    this.KP = 1.5e-4 * rateRatio
    this.gainStep = 1 - 0.992 ** rateRatio
    this.dcPole = 0.995 ** rateRatio
    this.port.onmessage = (e) => {
      const d = e.data
      if (d.type === "load") {
        this.pcm = d.pcm || null
        this.len = this.pcm ? this.pcm.length : 0
      } else if (d.type === "pattern") {
        this.nextPattern = d
      } else if (d.type === "scrub") {
        this.pattern = this.nextPattern = null
        if (this.active) {
          // Cap the interval at the HOLD window: after a long still-hand pause
          // the elapsed time says nothing about how fast the NEW stroke is.
          const dtMs = Math.min(d.t - this.lastT, 60)
          // Two consecutive short intervals give a measurable sweep; averaging
          // them also handles 2/3 ms rounding. Keep the burst guard for
          // duplicate timestamps and sub-millisecond dispatch jitter.
          const fastPair = dtMs >= 1 && dtMs < 4 && this.previousInterval >= 1 && this.previousInterval < 4
          const interval = fastPair ? dtMs + this.previousInterval : Math.max(dtMs, 4)
          const distance = d.position - (fastPair ? this.previousPos : this.lastPos)
          const v = distance / ((interval / 1000) * sampleRate)
          if (d.position !== this.lastPos) {
            // Allow 90 ms for a late packet, or two observed gaps on a sparse
            // wheel (up to 240 ms). Messages in one batch share a render block.
            if (this.sinceCmd > 0) {
              this.quietAfter = Math.max(1.5 * this.HOLD, Math.min(4 * this.HOLD, 2 * this.sinceCmd))
            }
            this.sinceCmd = 0
          }
          this.previousInterval = dtMs
          this.targetV = Math.max(-this.VMAX, Math.min(this.VMAX, v))
        } else {
          this.x = d.position
          this.ref = d.position
          this.v = 0
          this.v1 = 0
          this.targetV = 0
          this.previousInterval = 0
          this.sinceCmd = 1e9 // contact alone does not move the record
          this.active = true
        }
        this.previousPos = this.lastPos
        this.lastPos = d.position
        this.lastT = d.t
      } else if (d.type === "stop") {
        this.active = false
        this.pattern = this.nextPattern = null
      }
    }
  }
  process(inputs, outputs) {
    const out = outputs[0]
    const ch = out[0]
    const n = ch.length
    const pcm = this.pcm
    const len = this.len
    const on = this.active && pcm && len > 4
    const gTarget = on && this.sinceCmd <= this.quietAfter ? 1 : 0
    // The next stroke should start on the groove held by the hand. Settle the
    // read head only after the fade is inaudible, with no jump during a stroke.
    if (on && !gTarget && this.g < 1e-5 && this.x !== this.lastPos) {
      this.x = this.ref = this.lastPos
      this.v = this.v1 = this.targetV = 0
    }
    const blockTime = this.nextPattern || this.pattern ? currentTime : 0
    for (let i = 0; i < n; i++) {
      const at = blockTime + i / sampleRate
      if (this.nextPattern && at >= this.nextPattern.start) {
        this.pattern = this.nextPattern
        this.nextPattern = null
        this.x = this.pattern.center
      }
      let gate = gTarget
      if (this.pattern) {
        const {name, start, period, center, depth} = this.pattern
        const cycles = (at - start) / period
        const head = center + strokeOffset(name, cycles) * depth
        this.v = head - this.x
        this.x = head
        gate = strokeOpen(name, cycles) ? 1 : 0
      } else if (on) {
        if (this.sinceCmd > this.HOLD) this.targetV = 0
        // Error bleed: whatever the smoothing/clamps cost in position (hold
        // overshoot, a clamped flick's deficit), pay it back over ~150 ms so
        // the head always converges to the hand. The reference is lastPos run
        // through its own pole — raw lastPos steps at the command rate, and on
        // sustained fast passes that sawtooth survived the main smoother as an
        // audible ripple riding the velocity.
        this.ref += (this.lastPos - this.ref) * this.K2
        let errV = (this.ref - this.x) * this.KP
        if (errV > 3) errV = 3
        else if (errV < -3) errV = -3
        this.v1 += (this.targetV + errV - this.v1) * this.K
        this.v += (this.v1 - this.v) * this.K
        this.x += this.v
        this.sinceCmd++
      }
      this.g += (gate - this.g) * this.gainStep
      let raw = 0
      const p = this.x
      if (pcm && len > 4 && p >= 1 && p < len - 2) {
        const i0 = p | 0
        const f = p - i0
        const a = pcm[i0 - 1]
        const b = pcm[i0]
        const c = pcm[i0 + 1]
        const dd = pcm[i0 + 2]
        // Catmull-Rom cubic
        raw = b + 0.5 * f * (c - a + f * (2 * a - 5 * b + 4 * c - dd + f * (3 * (b - c) + dd - a)))
      }
      // Faster than 1x skips samples and aliases into a harsh hiss; narrow a
      // one-pole with speed, like the blur of a real needle whipping past.
      const speed = this.v < 0 ? -this.v : this.v
      this.lp += (raw - this.lp) * (speed > 1 ? 1 / speed : 1)
      const dc = this.lp - this.xp + this.dcPole * this.yp
      this.xp = this.lp
      this.yp = dc
      ch[i] = dc * this.g
    }
    for (let c = 1; c < out.length; c++) out[c].set(ch)
    return true
  }
}
registerProcessor("scratch-processor", ScratchProcessor)
`

let modulePromise = null

// Register scratch once on the booth’s shared audio context.
export function ensureScratchModule(ctx) {
  if (!ctx.audioWorklet) return Promise.resolve(false)
  if (!modulePromise) {
    modulePromise = (async () => {
      const url = URL.createObjectURL(new Blob([SCRATCH_WORKLET], {type: "application/javascript"}))
      try {
        await ctx.audioWorklet.addModule(url)
        return true
      } finally {
        URL.revokeObjectURL(url)
      }
    })().catch(() => {
      modulePromise = null // let a later mount retry
      return false
    })
  }
  return modulePromise
}

// Four seconds around this part of the recording, so a pickup, a needle drop
// or a tempo change elsewhere in the song cannot set the phase of this stroke.
export function scratchPulse(pcm, sampleRate, position, bpm) {
  if (!pcm || !(sampleRate > 0) || position < 0 || position >= pcm.length / sampleRate) return null
  const hop = Math.max(1, Math.round(sampleRate / 100)), dt = hop / sampleRate
  const length = Math.min(400, Math.floor(pcm.length / hop))
  const start = Math.min(Math.max(0, Math.floor(position / dt) - 200), Math.floor(pcm.length / hop) - length)
  const stride = Math.max(1, Math.floor(sampleRate / 8000))
  const frames = Array.from({length}, (_, i) => {
    const begin = (start + i) * hop
    let power = 0
    for (let j = 0; j < hop; j += stride) power += pcm[begin + j] ** 2
    return {rms: Math.sqrt(power / Math.ceil(hop / stride))}
  })
  const peaks = attacks(frames, start, dt)
  const grid = beatGrid(peaks, bpm)
  const direct = grid && peaks.some(p => Math.abs(p.time - position) < grid.period) ? grid : null
  if (direct && (!(bpm > 0) || Math.abs(60 / (direct.period * bpm) - 1) < .25)) return direct
  const bands = bandPulse(pcm, sampleRate, position, bpm)
  if (bands) return bands
  return direct && direct.rank >= .94 ? direct : null
}

// A pad parked in digital silence may have a short pickup before the first
// playable groove. Keep the DJ's cue for release and look at most a second ahead.
export function scratchGroove(pcm, center, sampleRate) {
  if (!pcm) return center
  const window = Math.max(1, Math.round(sampleRate * .005)), first = Math.floor(center)
  const limit = Math.min(first + sampleRate, pcm.length - window)
  for (let i = first; i < limit; i += window) {
    let power = 0
    for (let j = i; j < i + window; j++) power += pcm[j] ** 2
    if (power > window * (2 / 32768) ** 2) return i
  }
  return center
}

// Slider ticks in cycles per quarter note. With no local attacks, the pad is
// played from the press at the deck's tagged tempo (120 BPM on an empty booth).
export const scratchDivisions = [0.5, 1, 2, 4]
