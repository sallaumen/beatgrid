// One-click effects for a deck: "Eco na voz", "Salão" and "Rádio".
//
// Study behind it (docs/superpowers/specs/2026-12-01-one-click-fx.md): forró
// DJs leave the body of a song untouched — the couples step to the zabumba. So
// these effects never replace the dry signal for long:
//   - eco / salao are THROWS: a parallel send opens for one beat on the last
//     word of a lyric line and closes; only the repeats (or the room) ring into
//     the gap. The dry track and its pulse are never touched.
//   - radio thins the deck to an AM band until the voice comes in (or the
//     phrase turns), then snaps open on the beat.
//
// Timing: findSpot() picks WHERE (lyric line ends from Whisper, else the beat
// grid). Another front may replace it with smarter timing; its output shape
// {kind, startMs, endMs, anchor, label} is the contract. The effect is armed on
// a timer and lands on the audio clock only LEAD_MS ahead, after re-reading the
// deck, so a reload, stop, seek or loop while armed never fires on the wrong word.

import {filterCutoffHz} from "./deck_mix.js"

const LEAD_MS = 150 // how far ahead of the spot the automation is scheduled
const MIN_AHEAD_MS = 120 // the earliest spot findSpot offers (scheduling room)
const VOICE_WINDOW_BEATS = 16 // farther than this, the throw takes the next beat
const RADIO_MIN_BEATS = 4
const PHRASE_BEATS = 8

const ECHO = Object.freeze({feedback: 0.5, lowHz: 550, highHz: 2200, returnLevel: 0.8, tailBeats: 7})
const ROOM = Object.freeze({seconds: 2.6, decay: 3, lowHz: 300, returnLevel: 0.7})
const RADIO = Object.freeze({lowHz: 500, highHz: 2800, tau: 0.04, openTau: 0.008})

export const ONE_CLICK_FX = Object.freeze(["eco", "salao", "radio"])

function nextBeat(ms, beatMs, phaseMs) {
  return phaseMs + Math.ceil((ms - phaseMs) / beatMs) * beatMs
}

// Where an effect should act, in recording milliseconds, or null.
export function findSpot(kind, {positionMs, bpm, gridPhaseMs = 0, lyrics = [], durationMs = Infinity}) {
  if (!(bpm > 0)) return null
  const beat = 60_000 / bpm
  const earliest = positionMs + MIN_AHEAD_MS
  const start = nextBeat(earliest, beat, gridPhaseMs)
  const spot = (startMs, endMs, anchor, label = null) =>
    startMs < durationMs ? {kind, startMs, endMs: Math.min(endMs, durationMs), anchor, label} : null
  const lines = (lyrics || []).filter(line => Number.isFinite(line?.ms) && Number.isFinite(line?.end_ms))

  if (kind === "radio") {
    const voice = lines.find(line => line.ms >= start + RADIO_MIN_BEATS * beat)
    if (voice && voice.ms <= start + VOICE_WINDOW_BEATS * beat) return spot(start, voice.ms, "voz", voice.label)
    const phrase = PHRASE_BEATS * beat
    return spot(start, nextBeat(start + RADIO_MIN_BEATS * beat, phrase, gridPhaseMs), "frase")
  }

  const line = lines.find(l => Math.max(l.ms, l.end_ms - beat) >= earliest)
  if (line && line.end_ms - positionMs <= VOICE_WINDOW_BEATS * beat) {
    return spot(Math.max(line.ms, line.end_ms - beat), line.end_ms, "voz", line.label)
  }
  return spot(start, start + beat, "batida")
}

function impulse(ctx) {
  const length = Math.round(ROOM.seconds * ctx.sampleRate)
  const buffer = ctx.createBuffer(2, length, ctx.sampleRate)
  for (const channel of [0, 1]) {
    const data = buffer.getChannelData(channel)
    for (let i = 0; i < length; i++) data[i] = (Math.random() * 2 - 1) * (1 - i / length) ** ROOM.decay
  }
  return buffer
}

function filter(ctx, type, hz) {
  const node = ctx.createBiquadFilter()
  node.type = type
  node.frequency.value = hz
  return node
}

// Two parallel buses from the deck's EQ to its meter tap (both nodes live as long
// as the deck): a voice-band echo with a limited return, and a generated room.
function createRack(ctx, from, to) {
  const echo = {send: ctx.createGain(), low: filter(ctx, "highpass", ECHO.lowHz),
    high: filter(ctx, "lowpass", ECHO.highHz), delay: ctx.createDelay(2), feedback: ctx.createGain(),
    limiter: ctx.createDynamicsCompressor(), ret: ctx.createGain()}
  echo.send.gain.value = 0
  echo.feedback.gain.value = ECHO.feedback
  echo.limiter.threshold.value = -12
  echo.limiter.ratio.value = 12
  echo.ret.gain.value = ECHO.returnLevel
  from.connect(echo.send)
  echo.send.connect(echo.low)
  echo.low.connect(echo.high)
  echo.high.connect(echo.delay)
  echo.delay.connect(echo.feedback)
  echo.feedback.connect(echo.delay)
  echo.delay.connect(echo.limiter)
  echo.limiter.connect(echo.ret)
  echo.ret.connect(to)

  const room = {send: ctx.createGain(), low: filter(ctx, "highpass", ROOM.lowHz), convolver: ctx.createConvolver(),
    ret: ctx.createGain()}
  room.send.gain.value = 0
  room.convolver.buffer = impulse(ctx)
  room.ret.gain.value = ROOM.returnLevel
  from.connect(room.send)
  room.send.connect(room.low)
  room.low.connect(room.convolver)
  room.convolver.connect(room.ret)
  room.ret.connect(to)
  return {echo, room}
}

function openSend(param, startS, endS) {
  param.cancelScheduledValues(startS)
  param.setValueAtTime(0, startS)
  param.linearRampToValueAtTime(1, startS + 0.01)
  param.setValueAtTime(1, endS)
  param.linearRampToValueAtTime(0, endS + 0.03)
}

function closeSend(param, now) {
  param.cancelScheduledValues(now)
  param.setTargetAtTime(0, now, 0.01)
}

function openFilterHz(deck) {
  const value = deck.controls?.filter ?? 0
  return {hpf: value > 0 ? filterCutoffHz(value) : 10, lpf: value < 0 ? filterCutoffHz(value) : 20_000}
}

// emit(name, payload) reports {deck, kind, state: armed|on|off, ...} for the UI.
export function createOneClickFx(ctx, deck, emit) {
  let rack = null
  const live = {} // kind -> {token, context, spot, timer, sounding}

  const report = (kind, state, extra = {}) => emit("oneClickFx", {deck: deck.id, kind, state, ...extra})
  const rate = () => deck.el?.playbackRate || 1

  function arm(kind, context) {
    const spot = findSpot(kind, {positionMs: deck.positionMs(), bpm: deck.bpm, durationMs: deck.durationMs ?? Infinity,
      gridPhaseMs: context.gridPhaseMs ?? 0, lyrics: context.lyrics})
    if (!spot) {
      report(kind, "off")
      return {ok: false, reason: deck.bpm > 0 ? "sem-ponto" : "sem-bpm"}
    }
    const waitMs = (spot.startMs - deck.positionMs()) / rate()
    live[kind] = {token: deck.loadToken, context, spot,
      timer: setTimeout(() => land(kind), Math.max(0, waitMs - LEAD_MS))}
    report(kind, "armed", {waitMs: Math.round(waitMs), startMs: spot.startMs, endMs: spot.endMs,
      anchor: spot.anchor, label: spot.label})
    return {ok: true, state: "armed", spot}
  }

  function land(kind) {
    const armed = live[kind]
    if (!armed) return
    if (deck.loadToken !== armed.token || !deck.audible()) return cancel(kind)
    const aheadMs = (armed.spot.startMs - deck.positionMs()) / rate()
    // A seek, loop or stall moved the record: look for the next spot instead.
    if (aheadMs < 0 || aheadMs > LEAD_MS * 3) {
      delete live[kind]
      return arm(kind, armed.context)
    }
    rack ??= createRack(ctx, deck.toneTreble, deck.analyser)
    const startS = ctx.currentTime + aheadMs / 1000
    const endS = startS + (armed.spot.endMs - armed.spot.startMs) / rate() / 1000
    const beatS = 60 / deck.bpm / rate()
    let tailS = 0
    if (kind === "eco") {
      rack.echo.delay.delayTime.setValueAtTime(beatS, ctx.currentTime)
      openSend(rack.echo.send.gain, startS, endS)
      tailS = beatS * ECHO.tailBeats
    } else if (kind === "salao") {
      openSend(rack.room.send.gain, startS, endS)
      tailS = ROOM.seconds
    } else {
      const open = openFilterHz(deck)
      for (const [param, hz, back] of [[deck.hpf.frequency, RADIO.lowHz, open.hpf], [deck.lpf.frequency, RADIO.highHz, open.lpf]]) {
        param.cancelScheduledValues(startS)
        param.setTargetAtTime(hz, startS, RADIO.tau)
        param.setTargetAtTime(back, endS, RADIO.openTau)
      }
    }
    armed.sounding = true
    report(kind, "on", {startMs: armed.spot.startMs, endMs: armed.spot.endMs,
      anchor: armed.spot.anchor, label: armed.spot.label,
      durationMs: Math.round((endS - ctx.currentTime + tailS) * 1000)})
    armed.timer = setTimeout(() => {
      delete live[kind]
      report(kind, "off")
    }, (endS - ctx.currentTime + tailS) * 1000)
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
      for (const [param, hz] of [[deck.hpf.frequency, open.hpf], [deck.lpf.frequency, open.lpf]]) {
        param.cancelScheduledValues(now)
        param.setTargetAtTime(hz, now, RADIO.tau)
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
