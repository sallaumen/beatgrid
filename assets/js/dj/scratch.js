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

// Times are seconds on the audio clock and positions are fractional PCM samples.
// Build once per trigger. The record hand and fader hand have separate scores.
export function scratchPhrase(name, {start, period, center, depth, length, sampleRate, beats = 2,
                                   drop = false, phase = 0, rate = 1}) {
  const strokes = [], cuts = []
  const last = Math.max(0, length - 3)
  center = Math.max(0, Math.min(center, last))
  const size = name === "transform" && !drop ? 4 : 2
  // At the fastest subdivisions, skip a subdivision rather than ask for an
  // inaudibly small wrist motion. Keep the attacks on the selected grid.
  const playable = period * 2 ** Math.max(0, Math.ceil(Math.log2(.24 / period)))
  const duration = drop ? (beats - phase) * period : size * playable
  // A fire between counts leaves the record running up to the next count.
  // Only a last partial beat with no count left must fit the pickup itself.
  const whole = Math.floor(beats - phase + 1e-8)
  const handTime = drop && whole > 0 ? Math.min(size, whole) * period : duration
  const unit = handTime / size
  const lead = Math.max(0, duration - handTime)
  const accent = start + lead
  let groove = center
  if (lead > .00001) {
    // With a long transition the record plays on until the last two counts.
    const down = Math.min(1, .048 / lead)
    groove = Math.min(last, center + lead * (1 - down / 2) * rate * sampleRate)
    strokes.push({at: start, end: accent, from: center, to: groove, up: 0, down})
    cuts.push([start, accent])
  }
  const reach = Math.abs(depth ?? .20 * sampleRate) / sampleRate
  const direction = depth < 0 || (last - groove < reach * sampleRate && groove > last - groove) ? -1 : 1
  const room = (direction > 0 ? last - groove : groove) / sampleRate
  const open = [0, 1], shut = []

  function move(at, end, from, to, gates, up = .20, down = .28) {
    const offset = accent + at * unit, span = (end - at) * unit
    strokes.push({at: offset, end: offset + span, from, to, up, down})
    for (let i = 0; i < gates.length; i += 2) {
      cuts.push([offset + gates[i] * span, offset + gates[i + 1] * span])
    }
  }

  // The hand accelerates, carries the groove, then brakes before reversing.
  // Cap both peak speed (2.6x) and acceleration (65x per second). A short
  // stroke covers less vinyl; its silent return covers exactly the same groove.
  function travel(seconds, up = .20, down = .28) {
    const area = 1 - (up + down) / 2
    return area * Math.min(2.6 * seconds, 65 * Math.min(up, down) * seconds * seconds)
  }
  function pair(at, apex, back, end, distance, push, pull) {
    // A slow tempo stretches the space between accents. Don't stretch a hand
    // motion into a sub-audio crawl; a transform's taps still span the push.
    const scale = name === "transform" ? 1 : Math.min(1, .85 / unit)
    apex = at + (apex - at) * scale
    back = at + (back - at) * scale
    end = at + (end - at) * scale
    // The push reaches speed early; the pull gathers speed later and catches
    // faster. Each hand must cover the full excursion in its allotted time.
    const outward = travel((apex - at) * unit)
    const returning = travel((end - back) * unit, .32, .18)
    const tip = groove + direction * Math.min(room, reach * distance, outward, returning) * sampleRate
    move(at, apex, groove, tip, push)
    move(back, end, tip, groove, pull, .32, .18)
  }

  if (name === "spinback") {
    const up = .13, down = .82
    const span = size * unit
    move(0, size, groove, Math.max(0, groove - Math.min(1.55 * span, travel(span, up, down)) * sampleRate),
      open, up, down)
  } else if (name === "scribble") {
    // Three short finger strokes in a burst. Catch, then release a longer accent.
    pair(0, .20, .22, .47, .19, open, open)
    pair(.49, .65, .68, .84, .14, open, open)
    pair(.88, 1.11, 1.14, 1.39, .24, open, open)
    pair(1.52, 1.78, 1.80, 2, .45, open, shut)
  } else if (name === "transform") {
    // Three fader taps across ONE push. Pull back with the fader closed.
    pair(0, 1.4, 1.49, 1.97, 1.20, [0, .17, .35, .52, .71, .95], shut)
    if (!drop) pair(3, 3.74, 3.76, 4, .76, [0, .34, .66, .95], shut)
  } else if (name === "chirp") {
    // Open on attack, close before the turnaround, reopen on the returning tip.
    pair(0, .40, .45, .78, .76, [0, .55], [.50, 1])
    pair(1, 1.55, 1.57, 2, 1, [0, .71], [.46, 1])
  } else if (name === "chop" || name === "scratch_cut") {
    pair(0, .45, .49, .85, .76, open, shut)
    pair(1, 1.61, 1.67, 2, 1, open, name === "scratch_cut" ? [.48, 1] : shut)
  } else {
    // Baby: leave the fader open both ways. Regrip before the longer reply.
    pair(0, .43, .49, .84, .71, open, open)
    pair(1, 1.61, 1.66, 2, 1, open, open)
  }
  return {type: "pattern", name, start, period, center, strokes, cuts, end: start + duration}
}

function strokePosition(stroke, time) {
  const phase = Math.max(0, Math.min(1, (time - stroke.at) / (stroke.end - stroke.at)))
  const {up, down} = stroke
  let distance = phase - up / 2
  if (phase < up) distance = phase * phase / (2 * up)
  else if (phase > 1 - down) distance = 1 - (up + down) / 2 - (1 - phase) ** 2 / (2 * down)
  return stroke.from + (stroke.to - stroke.from) * distance / (1 - (up + down) / 2)
}

export function scratchPosition(phrase, time) {
  const stroke = phrase.strokes.findLast(stroke => stroke.at <= time)
  return stroke ? strokePosition(stroke, time) : phrase.center
}

export const SCRATCH_WORKLET = `
const scratchPhrase = ${scratchPhrase.toString()}
const strokePosition = ${strokePosition.toString()}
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
        this.nextPattern = d.strokes ? d : scratchPhrase(d.name, {...d, length: this.len, sampleRate})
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
        this.stroke = this.cut = 0
      }
      let gate = gTarget
      if (this.pattern) {
        const {strokes, cuts, end} = this.pattern
        while (this.stroke + 1 < strokes.length && at >= strokes[this.stroke + 1].at) this.stroke++
        while (this.cut < cuts.length && at >= cuts[this.cut][1]) this.cut++
        const head = strokePosition(strokes[this.stroke], at)
        this.v = head - this.x
        this.x = head
        gate = this.cut < cuts.length && at >= cuts[this.cut][0] ? 1 : 0
        if (at >= end) {
          if (this.pattern.token != null) this.port.postMessage({type: "finished", token: this.pattern.token})
          this.pattern = null
        }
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
