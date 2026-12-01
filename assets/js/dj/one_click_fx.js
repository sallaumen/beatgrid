// One-click effects for a deck: "Eco na voz", "Salão" and "Rádio".
//
// Studies behind it (docs/superpowers/specs/2026-12-01-one-click-fx*.md): forró
// DJs leave the body of a song untouched — the couples step to the zabumba. So
// these effects never replace the dry signal for long:
//   - eco / salao are THROWS: a parallel send opens on the last syllable of a
//     sung line; only the repeats (or the room) ring into the singer's rest.
//   - radio thins the deck to an AM band until the voice comes in (or the
//     phrase turns), level-matched, then snaps open on the beat.
//
// Timing: findSpot() picks WHERE. Lines refined on the server carry
// voice_end_ms (where the singer really stops) and gap_ms (how long the voice
// rests); a throw only goes where its repeats fit. Without them it falls back
// to Whisper's end and the beat grid. planFor() turns a spot into the numbers
// the engine schedules AND the screen draws (repeat times and levels, the duck,
// the tail), so the picture never decorates — it shows the sound.
// The effect is armed on a timer and lands on the audio clock only LEAD_MS
// ahead, after re-reading the deck, so a reload, stop, seek or loop while
// armed never fires on the wrong word.

import {filterCutoffHz} from "./deck_mix.js"
import {lineSpans} from "./lyrics_lane.js"
import {getDeckAudio, getScratchPcm} from "./waveform.js"

const LEAD_MS = 150 // how far ahead of the spot the automation is scheduled
const MIN_AHEAD_MS = 120 // the earliest spot findSpot offers (scheduling room)
const VOICE_WINDOW_BEATS = 16 // farther than this, an unrefined throw takes the next beat
const FIT_WINDOW_BEATS = 32 // with refined lyrics, wait this far for a line whose repeats fit
const RADIO_MIN_BEATS = 4
const PHRASE_BEATS = 8

const ECHO = Object.freeze({lowHz: 550, highHz: 2200, returnLevel: 0.8, tailFloorDb: -24, minFeedback: 0.2,
  maxFeedback: 0.6, unknownFeedback: 0.45, duck: 0.35, audibleDb: -30, maxRepeats: 8})
// A salão, not a noise burst: discrete early reflections, then a diffuse tail that falls
// 60 dB over rt60 while it darkens (air and walls eat the highs first).
const ROOM = Object.freeze({seconds: 2.6, rt60: 2.3, brightHz: 9_000, darkHz: 900, lowHz: 300, returnLevel: 0.7,
  duck: 0.5, minGapMs: 1500,
  reflections: {left: [7, 13, 19, 29, 37, 47, 61, 73], right: [9, 15, 23, 31, 41, 53, 59, 79]}})
const RADIO = Object.freeze({lowHz: 500, highHz: 2800, openTau: 0.008, maxMakeupDb: 9})
// How long the room rings, for the plan and the screen.
export const ROOM_TAIL_MS = ROOM.rt60 * 1000

export const ONE_CLICK_FX = Object.freeze(["eco", "salao", "radio"])
// How long an effect lasts, in beats: what the DJ can pick by holding its button.
export const FX_BLOCKS = Object.freeze([1, 2, 4, 8, 16])
// A knob turned by hand: the send catches the word fast, then lets go over up to two beats.
const KNOB = Object.freeze({attackBeats: 1 / 8, maxReleaseBeats: 2, releaseSteps: 8})

function nextBeat(ms, beatMs, phaseMs) {
  return phaseMs + Math.ceil((ms - phaseMs) / beatMs) * beatMs
}

function minGapMs(kind, beat) {
  return kind === "eco" ? beat : Math.max(ROOM.minGapMs, beat)
}

// Where an effect should act, in recording milliseconds, or null.
export function findSpot(kind, {positionMs, bpm, gridPhaseMs = 0, lyrics = [], durationMs = Infinity}) {
  if (!(bpm > 0)) return null
  const beat = 60_000 / bpm
  const earliest = positionMs + MIN_AHEAD_MS
  const start = nextBeat(earliest, beat, gridPhaseMs)
  const spot = (startMs, endMs, anchor, label = null, gapMs = null) => startMs < durationMs
    ? {kind, startMs, endMs: Math.min(endMs, durationMs), anchor, label, gapMs,
      voiceAtMs: gapMs == null ? null : endMs + gapMs}
    : null
  // A throw hangs on a line's own stop (lyrics_lane.js lineSpans), never on a stand-in.
  const lines = lineSpans(lyrics, durationMs).filter(span => span.stopMs != null)

  if (kind === "radio") {
    const voice = lines.find(span => span.fromMs >= start + RADIO_MIN_BEATS * beat)
    if (voice && voice.fromMs <= start + VOICE_WINDOW_BEATS * beat) return spot(start, voice.fromMs, "voz", voice.line.label)
    const phrase = PHRASE_BEATS * beat
    return spot(start, nextBeat(start + RADIO_MIN_BEATS * beat, phrase, gridPhaseMs), "frase")
  }

  const refined = lines.some(span => span.gapMs != null)
  const window = (refined ? FIT_WINDOW_BEATS : VOICE_WINDOW_BEATS) * beat
  for (const {line, fromMs, stopMs: end, voiceEndMs, gapMs} of lines) {
    // Refined lyrics without a located stop mean the singer carries on: not a rest.
    if (refined && voiceEndMs == null) continue
    // A located end is the last syllable; Whisper's own end gets a whole beat of slack.
    const from = Math.max(fromMs, end - (voiceEndMs == null ? beat : beat / 2))
    if (from < earliest) continue
    if (end - positionMs > window) break
    if (gapMs != null && gapMs < minGapMs(kind, beat)) continue
    return spot(from, end, "voz", line.label, gapMs)
  }
  return refined ? null : spot(start, start + beat, "batida")
}

// The block that suits a spot: a short rest takes a short throw, and the radio
// runs to the voice it opens on.
export function recommendedBeats(spot, bpm) {
  const beat = 60_000 / bpm
  const rest = spot.gapMs == null ? null : spot.gapMs / beat
  if (spot.kind === "eco") return rest == null || rest >= 3 ? 2 : 1
  if (spot.kind === "salao") return rest == null || rest >= 6 ? 4 : 2
  const span = (spot.endMs - spot.startMs) / beat
  return FX_BLOCKS.reduce((best, b) => Math.abs(b - span) < Math.abs(best - span) ? b : best)
}

// How long a spot sounds. A throw opens on the last syllable and stays open for its
// block; the radio, left alone, still opens where the voice comes in.
export function sizeSpot(spot, {bpm, beats = null, durationMs = Infinity}) {
  const beat = 60_000 / bpm
  const recommended = recommendedBeats(spot, bpm)
  const chosen = FX_BLOCKS.includes(beats) ? beats : spot.kind === "radio" ? null : recommended
  if (chosen == null) return {...spot, beats: (spot.endMs - spot.startMs) / beat, recommendedBeats: recommended}
  return {...spot, endMs: Math.min(spot.startMs + chosen * beat, durationMs), beats: chosen, recommendedBeats: recommended}
}

// The numbers one spot will sound like, in recording milliseconds.
export function planFor(spot, {bpm, rate = 1}) {
  const beat = 60_000 / bpm
  const length = spot.endMs - spot.startMs
  // The send lets go inside the block, never past it: half the block, at most two beats.
  const knob = {attackMs: Math.min(beat * KNOB.attackBeats, length / 4),
    fadeFromMs: spot.endMs - Math.min(length / 2, beat * KNOB.maxReleaseBeats)}
  const ducked = atMs => spot.voiceAtMs != null && atMs >= spot.voiceAtMs
  if (spot.kind === "eco") {
    const rests = spot.gapMs == null ? null : Math.floor(spot.gapMs / beat)
    const feedback = rests == null
      ? ECHO.unknownFeedback
      : Math.min(ECHO.maxFeedback, Math.max(ECHO.minFeedback, 10 ** (ECHO.tailFloorDb / (20 * Math.max(rests, 1)))))
    const repeats = []
    for (let k = 1, level = 1; k <= ECHO.maxRepeats && 20 * Math.log10(level) > ECHO.audibleDb; k++, level *= feedback) {
      const atMs = spot.startMs + k * beat
      repeats.push({atMs, endMs: spot.endMs + k * beat, level: ducked(atMs) ? level * ECHO.duck : level})
    }
    return {beatMs: beat, ...knob, returnLevel: ECHO.returnLevel, feedback, repeats, duckAtMs: spot.voiceAtMs, tailEndMs: repeats.at(-1)?.endMs ?? spot.endMs}
  }
  if (spot.kind === "salao") {
    const preDelayMs = beat / 4
    return {beatMs: beat, ...knob, returnLevel: ROOM.returnLevel, rt60Ms: ROOM_TAIL_MS, preDelayMs, duckAtMs: spot.voiceAtMs, tailEndMs: spot.endMs + preDelayMs + ROOM_TAIL_MS * rate}
  }
  // The band closes over a beat and opens again as a sweep that ends on the spot's last beat.
  const sweep = Math.min(beat, length / 4)
  return {beatMs: beat, closeEndMs: spot.startMs + sweep, openFromMs: spot.endMs - sweep, tailEndMs: spot.endMs}
}

// The AM band over a stretch of the decoded record: how much quieter it is in dB
// (0..max, the makeup that level-matches it) and its envelope at `bps` bins per
// second, for the screen's "with the effect" trace.
export function bandLevel(samples, sampleRate, {lowHz = RADIO.lowHz, highHz = RADIO.highHz, bps = 50} = {}) {
  if (!samples?.length || !(sampleRate > 0)) return {db: 0, peaks: []}
  const biquad = (type, hz) => {
    const w = 2 * Math.PI * hz / sampleRate, alpha = Math.sin(w) / (2 * Math.SQRT1_2), cos = Math.cos(w)
    const [b0, b1, b2] = type === "lowpass" ? [(1 - cos) / 2, 1 - cos, (1 - cos) / 2] : [(1 + cos) / 2, -(1 + cos), (1 + cos) / 2]
    const a0 = 1 + alpha, a1 = -2 * cos, a2 = 1 - alpha
    let x1 = 0, x2 = 0, y1 = 0, y2 = 0
    return x => {
      const y = (b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2) / a0
      x2 = x1; x1 = x; y2 = y1; y1 = y
      return y
    }
  }
  const high = biquad("highpass", lowHz), low = biquad("lowpass", highHz)
  const binSize = sampleRate / bps
  const peaks = new Array(Math.ceil(samples.length / binSize)).fill(0)
  let full = 0, band = 0
  for (let i = 0; i < samples.length; i++) {
    const x = samples[i], y = low(high(x))
    full += x * x
    band += y * y
    const bin = Math.floor(i / binSize)
    if (Math.abs(y) > peaks[bin]) peaks[bin] = Math.abs(y)
  }
  const db = band < 1e-12 ? 0 : Math.min(RADIO.maxMakeupDb, Math.max(0, 10 * Math.log10(full / band)))
  return {db, peaks: peaks.map(v => Math.round(v * 1000) / 1000)}
}

// How much quieter the AM band leaves this stretch, in dB (0..max), from the decoded samples.
export function bandGainDb(samples, sampleRate, lowHz = RADIO.lowHz, highHz = RADIO.highHz) {
  return bandLevel(samples, sampleRate, {lowHz, highHz}).db
}

function measureDeck(deck, startMs, endMs) {
  const audio = getDeckAudio(deck.trackId), pcm = getScratchPcm(deck.trackId)
  if (!audio || !pcm) return {db: 0, peaks: []}
  const at = ms => Math.max(0, Math.min(pcm.length, Math.round(ms / 1000 * audio.sampleRate)))
  return bandLevel(pcm.subarray(at(startMs), at(endMs)), audio.sampleRate)
}

// A small seeded generator: the same room on every load, a different one per ear.
function seeded(seed) {
  let state = seed >>> 0
  return () => {
    state = (state + 0x6d2b79f5) >>> 0
    let t = Math.imul(state ^ (state >>> 15), 1 | state)
    t ^= t + Math.imul(t ^ (t >>> 7), 61 | t)
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296 * 2 - 1
  }
}

// The salão's impulse response, one Float32Array per ear. The ConvolverNode
// normalizes it, so only its shape matters here.
export function roomImpulse(sampleRate) {
  const length = Math.round(ROOM.seconds * sampleRate)
  return [ROOM.reflections.left, ROOM.reflections.right].map((taps, ear) => {
    const data = new Float32Array(length), noise = seeded(ear + 1)
    let warm = 0, dark = 0, pole = 0
    for (let i = 0; i < length; i++) {
      const t = i / sampleRate
      // Two poles (12 dB per octave): one alone darkens too gently to sound like a room.
      // The cutoff glides slowly; recomputing it every 32 samples is inaudible and cheap.
      if (i % 32 === 0) {
        const cutoff = ROOM.brightHz * (ROOM.darkHz / ROOM.brightHz) ** Math.min(t / ROOM.rt60, 1)
        pole = 1 - Math.exp(-2 * Math.PI * cutoff / sampleRate)
      }
      warm += pole * (noise() - warm)
      dark += pole * (warm - dark)
      const onset = Math.min(1, Math.max(0, (t - 0.01) / 0.05)) // the tail grows in under the reflections
      data[i] = dark * onset * 10 ** (-3 * t / ROOM.rt60)
    }
    taps.forEach((ms, k) => {
      data[Math.round(ms / 1000 * sampleRate)] += (k % 2 ? -1 : 1) * 0.9 * 0.82 ** k
    })
    return data
  })
}

function impulse(ctx) {
  const ears = roomImpulse(ctx.sampleRate)
  const buffer = ctx.createBuffer(2, ears[0].length, ctx.sampleRate)
  ears.forEach((data, channel) => buffer.getChannelData(channel).set(data))
  return buffer
}

function filter(ctx, type, hz) {
  const node = ctx.createBiquadFilter()
  node.type = type
  node.frequency.value = hz
  return node
}

// Two parallel buses from the deck's EQ to its meter tap (both live as long as
// the deck). The echo's voice-band filters sit INSIDE the feedback loop, so every
// repeat comes back darker than the last; the room is high-passed and pre-delayed
// so the word and the zabumba stay dry.
function createRack(ctx, from, to) {
  const echo = {send: ctx.createGain(), delay: ctx.createDelay(2), low: filter(ctx, "highpass", ECHO.lowHz),
    high: filter(ctx, "lowpass", ECHO.highHz), feedback: ctx.createGain(),
    limiter: ctx.createDynamicsCompressor(), ret: ctx.createGain()}
  echo.send.gain.value = 0
  echo.feedback.gain.value = ECHO.unknownFeedback
  echo.limiter.threshold.value = -12
  echo.limiter.ratio.value = 12
  echo.ret.gain.value = ECHO.returnLevel
  from.connect(echo.send)
  echo.send.connect(echo.delay)
  echo.delay.connect(echo.low)
  echo.low.connect(echo.high)
  echo.high.connect(echo.feedback)
  echo.feedback.connect(echo.delay)
  echo.high.connect(echo.limiter)
  echo.limiter.connect(echo.ret)
  echo.ret.connect(to)

  const room = {send: ctx.createGain(), low: filter(ctx, "highpass", ROOM.lowHz), preDelay: ctx.createDelay(1),
    convolver: ctx.createConvolver(), ret: ctx.createGain()}
  room.send.gain.value = 0
  room.convolver.buffer = impulse(ctx)
  room.ret.gain.value = ROOM.returnLevel
  from.connect(room.send)
  room.send.connect(room.low)
  room.low.connect(room.preDelay)
  room.preDelay.connect(room.convolver)
  room.convolver.connect(room.ret)
  room.ret.connect(to)
  return {echo, room}
}

// An equal-power fall from 1 to 0, the way a hand eases a send knob down. Linear
// segments, not setValueCurveAtTime: a curve still running when the DJ cancels
// cannot be overlapped by the close and throws.
function openSend(param, startS, attackS, fadeS, endS) {
  param.cancelScheduledValues(startS)
  param.setValueAtTime(0, startS)
  param.linearRampToValueAtTime(1, startS + attackS)
  param.setValueAtTime(1, fadeS)
  for (let i = 1; i <= KNOB.releaseSteps; i++) {
    const t = i / KNOB.releaseSteps
    param.linearRampToValueAtTime(i === KNOB.releaseSteps ? 0 : Math.cos(t * Math.PI / 2), fadeS + t * (endS - fadeS))
  }
}

function closeSend(param, now) {
  param.cancelScheduledValues(now)
  param.setTargetAtTime(0, now, 0.01)
}

function settle(param, value, now) {
  param.cancelScheduledValues(now)
  param.setValueAtTime(value, now)
}

function openFilterHz(deck) {
  const value = deck.controls?.filter ?? 0
  return {hpf: value > 0 ? filterCutoffHz(value) : 10, lpf: value < 0 ? filterCutoffHz(value) : 20_000}
}

// emit(name, payload) reports {deck, kind, state: armed|on|off, ...spot, plan} for the UI.
export function createOneClickFx(ctx, deck, emit, measure = measureDeck) {
  let rack = null
  const live = {} // kind -> {token, context, spot, plan, timer, sounding}

  const report = (kind, state, extra = {}) => emit("oneClickFx", {deck: deck.id, kind, state, ...extra})
  const rate = () => deck.playbackRate || 1
  const describe = ({spot, plan}) => ({startMs: spot.startMs, endMs: spot.endMs, anchor: spot.anchor,
    label: spot.label, gapMs: spot.gapMs, beats: spot.beats, recommendedBeats: spot.recommendedBeats, plan})

  function arm(kind, context) {
    const durationMs = deck.durationMs ?? Infinity
    const found = findSpot(kind, {positionMs: deck.positionMs(), bpm: deck.bpm, durationMs,
      gridPhaseMs: context.gridPhaseMs ?? 0, lyrics: context.lyrics})
    const spot = found && sizeSpot(found, {bpm: deck.bpm, beats: context.beats, durationMs})
    if (!spot) {
      report(kind, "off")
      return {ok: false, reason: !(deck.bpm > 0) ? "sem-bpm" : kind === "radio" ? "sem-ponto" : "sem-vao"}
    }
    // Build the buses now, a beat or more ahead: generating the room takes tens of
    // milliseconds, which on the landing path would push the first throw off the word.
    if (kind !== "radio") rack ??= createRack(ctx, deck.toneTreble, deck.analyser)
    const plan = planFor(spot, {bpm: deck.bpm, rate: rate()})
    if (kind === "radio") {
      const band = measure(deck, spot.startMs, spot.endMs)
      plan.makeupDb = Math.round(band.db * 10) / 10
      plan.bandPeaks = band.peaks
    }
    const waitMs = (spot.startMs - deck.positionMs()) / rate()
    live[kind] = {token: deck.loadToken, context, spot, plan,
      timer: setTimeout(() => land(kind), Math.max(0, waitMs - LEAD_MS))}
    report(kind, "armed", {waitMs: Math.round(waitMs), ...describe(live[kind])})
    return {ok: true, state: "armed", spot}
  }

  function land(kind) {
    const armed = live[kind]
    if (!armed) return
    if (deck.loadToken !== armed.token || !deck.audible()) return cancel(kind)
    const position = deck.positionMs()
    const aheadMs = (armed.spot.startMs - position) / rate()
    // A seek, loop or stall moved the record: look for the next spot instead.
    if (aheadMs < 0 || aheadMs > LEAD_MS * 3) {
      delete live[kind]
      return arm(kind, armed.context)
    }
    const now = ctx.currentTime
    const at = ms => now + (ms - position) / rate() / 1000
    const {spot, plan} = armed
    const startS = at(spot.startMs), endS = at(spot.endMs)
    const beatS = plan.beatMs / rate() / 1000
    const send = param => openSend(param, startS, plan.attackMs / rate() / 1000, at(plan.fadeFromMs), endS)
    if (kind === "eco") {
      settle(rack.echo.delay.delayTime, beatS, now)
      settle(rack.echo.feedback.gain, plan.feedback, now)
      settle(rack.echo.ret.gain, ECHO.returnLevel, now)
      send(rack.echo.send.gain)
      if (plan.duckAtMs != null && plan.duckAtMs < plan.tailEndMs) {
        rack.echo.ret.gain.setTargetAtTime(ECHO.returnLevel * ECHO.duck, at(plan.duckAtMs), 0.02)
      }
    } else if (kind === "salao") {
      settle(rack.room.preDelay.delayTime, plan.preDelayMs / rate() / 1000, now)
      settle(rack.room.ret.gain, ROOM.returnLevel, now)
      send(rack.room.send.gain)
      if (plan.duckAtMs != null && plan.duckAtMs < plan.tailEndMs) {
        rack.room.ret.gain.setTargetAtTime(ROOM.returnLevel * ROOM.duck, at(plan.duckAtMs), 0.03)
      }
    } else {
      const open = openFilterHz(deck), close = (plan.closeEndMs - spot.startMs) / rate() / 1000 / 5 // ~99% closed
      const openS = at(plan.openFromMs)
      const makeup = 10 ** ((plan.makeupDb ?? 0) / 20)
      for (const [param, hz, back, ramp] of [[deck.hpf.frequency, RADIO.lowHz, open.hpf, "exponentialRampToValueAtTime"],
        [deck.lpf.frequency, RADIO.highHz, open.lpf, "exponentialRampToValueAtTime"],
        [deck.input.gain, makeup, 1, "linearRampToValueAtTime"]]) {
        param.cancelScheduledValues(startS)
        param.setTargetAtTime(hz, startS, close)
        // The door swings open over the last beat (a frequency sweep, not a snap) and lands on the voice.
        param.setValueAtTime(hz, openS)
        param[ramp](back, endS)
      }
    }
    armed.sounding = true
    const tailS = at(plan.tailEndMs) - now
    report(kind, "on", {durationMs: Math.round(tailS * 1000), ...describe(armed)})
    armed.timer = setTimeout(() => {
      delete live[kind]
      report(kind, "off")
    }, tailS * 1000)
  }

  function cancel(kind) {
    const armed = live[kind]
    if (!armed) return
    clearTimeout(armed.timer)
    delete live[kind]
    const now = ctx.currentTime
    if (armed.sounding && rack && kind !== "radio") closeSend((kind === "eco" ? rack.echo : rack.room).send.gain, now)
    if (armed.sounding && kind === "radio") {
      const open = openFilterHz(deck)
      for (const [param, hz] of [[deck.hpf.frequency, open.hpf], [deck.lpf.frequency, open.lpf], [deck.input.gain, 1]]) {
        param.cancelScheduledValues(now)
        param.setTargetAtTime(hz, now, RADIO.openTau * 4)
      }
    }
    report(kind, "off")
  }

  return {
    // One press arms the effect; a second press while armed or sounding cancels it.
    fire(kind, context = {}) {
      if (!ONE_CLICK_FX.includes(kind)) return {ok: false, reason: "desconhecido"}
      if (live[kind]) {
        cancel(kind)
        return {ok: true, state: "off"}
      }
      if (!deck.audible()) return {ok: false, reason: "parado"}
      return arm(kind, context)
    },
    state(kind) {
      return live[kind] ? (live[kind].sounding ? "on" : "armed") : "off"
    },
    // A load, an eject or a transition takes the deck: every effect stops (tails still ring).
    reset() {
      for (const kind of Object.keys(live)) cancel(kind)
    },
    // A seek, cue or loop wrap moved the record: a sounding effect was planned on the
    // old audio clock, so it stops; an armed one re-reads the position when it lands.
    moved() {
      for (const [kind, armed] of Object.entries(live)) if (armed.sounding) cancel(kind)
    },
    // The DJ took the filter knob: the band is theirs again, makeup gain included.
    filterMoved() {
      if (live.radio) cancel("radio")
    },
    rack() {
      return rack
    },
    destroy() {
      for (const armed of Object.values(live)) clearTimeout(armed.timer)
      for (const bus of rack ? [rack.echo, rack.room] : []) {
        for (const node of Object.values(bus)) node.disconnect()
      }
    },
  }
}
