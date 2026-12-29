// Dual-deck WebAudio engine for the Discotecagem console.
//
// Post-mortem rules this module exists to enforce (see
// docs/superpowers/specs/2026-07-02-discotecagem-design.md):
//   - ALL gain moves through GainNode automation timelines — never
//     HTMLMediaElement.volume, never requestAnimationFrame ramps. Interrupted
//     automations are cancelable without stranding gain near zero.
//   - Each deck owns ONE fixed <audio> element; the incoming track always loads
//     on the idle deck. `src` is never swapped while a deck is audible.
//   - Nothing audible starts before `canplay` on the target deck.
//   - Every async continuation is token-guarded.
//   - The engine never advances the set on its own: it fires the transition it
//     was armed with (or the one the DJ requests) and reports; order authority
//     lives on the server.
//   - Audio-critical continuations are event/timeout-driven, never rAF-driven:
//     rAF freezes in background tabs.
//
// Graph per deck (mixer-standard: the fader sits AFTER the metered/PFL point,
// so headphone cue and meters are pre-fader — o fone não depende do volume):
//   <audio> → Source → HPF → bass shelf ─┬─ dry ────────────┐
//                                        └─ echoSend → Delay┤→ channel → deckGain → xfadeGain → master
//                                               ↺ feedback  │      │ (analyser + cue tap)
//                                                           │      └→ cueGain → cueBus → phones
//
// The HPF (transparent at 10 Hz) drives the "filtro" sweep; the low shelf
// (flat at 0 dB) drives the "troca de grave" bass swap. The cue bus reaches
// the headphones either as channels 3/4 of a 4-channel interface (DJ2GO2
// Touch main = 1/2, phones = 3/4) or via a routable MediaStream element.

import {softTakeover} from "./soft_takeover.js"
import {createShow} from "./show_score.js"
import {isSectionCue} from "./section_cue.js"
import {stageEffectSwitch} from "./effect_switch.js"
import {createPunch} from "./punch.js"
import {applyFilter, applyTone, createEq, neutralMix, setMixParam, syncedRate} from "./deck_mix.js"
import {recallSplice} from "./record_source.js"
import {startDecodedEntry} from "./decoded_entry.js"
import {createPassage} from "./passage.js"
import {BREATHER_TAIL_S, autoTransition, endingRestHeardMs, fitScale, introWindowS, openingRestMs, passageExit, remainingRestMs, silentLeadMs} from "./passage_timing.js"
import {createRestClock} from "./rest_clock.js"
import {createProgramMeter, observeRoomPassage} from "./passage_meter.js"
import {scheduleBlend} from "./blend_curve.js"
import {createRehearsal, CUT_OVERLAP_S, rehearsalOverlap, scheduleRehearsalBass} from "./rehearsal.js"
import {audioDecodeFailed, getDeckAudio, getRecordedEnding, getScratchPcm, getTrackPeak, loadPeaks, pendingAudioDecode, retainScratch} from "./waveform.js"
import {ensureScratchModule, scratchDivisions, scratchGroove, scratchPhrase, scratchPosition, scratchPulse} from "./scratch.js"
import {connectEchoDelay, ECHO_FEEDBACK, pendingEchoAttack, releaseEchoTail, setManualEcho} from "./manual_echo.js"
import {createOneClickFx} from "./one_click_fx.js"
import {ONE_CLICK_FX} from "./fx_traits.js"

const RAMP = Object.freeze({
  manualFaderTau: 0.01, // s — smoothing for hand moves (kills zipper noise)
  nativeCutS: 0.24, // a cold media decoder can reach the graph after play() resolves
  fadeOutS: 2.2,
  fadeInS: 2.2,
  crossfadeS: 8.0,
  // Echo-out envelope: the tail must RING while the next track settles in —
  // the first cut of this felt like a fast fade (real-hardware feedback).
  echoWetUpS: 1.8,
  echoDryDownS: 2.4,
  echoInS: 2.0,
  echoTailBeats: 8,
  echoWetLevel: 0.85,
  echoFallbackDelayMs: 375,
  echoFallbackTailS: 5.0,
  filterS: 4.0, // full high-pass sweep on the outgoing deck
  filterTopHz: 1600,
  bassOverlapS: 4.0, // both tracks run together before the bass swap
  bassSwapMoveS: 0.35, // the swap itself is fast — that's the trick
  bassCutDb: -24,
  brakeS: 1.1, // vinyl brake: platter stops in about a second
  lowpassS: 4.0, // "afunda": low-pass sweep drowns the outgoing track
  lowpassFloorHz: 160,
  autoFireSlackMs: 15_000, // AUTO won't fire a window it is already far past
  // Jog edge nudge: strong enough to FEEL on real hardware (o BPM ao vivo na
  // tela mostra o quanto está dobrando) and slow to settle back.
  bendStep: 0.006,
  bendMax: 0.16,
  bendDecay: 0.9, // per 60ms tick — full nudge settles in ~2s
  jogTickS: 1.8 / 236, // DJ2GO2 Touch: 236 ticks per turn at 33⅓ rpm
  jogSeekStepS: 0.036, // faster search with the paused platter's outer edge
  scratchDepthS: 0.16,
  scratchGain: 1.5, // up to +3.5 dB for a manual scratch when the recording has headroom
  breatherEchoMix: 0.30,
  breatherEchoFeedback: 0.42,
  echoReleaseMs: 8,
  dropEchoSend: 0.3, // chop kinds ring into the deck's delay — subtler than a full echo-out
  dropTailFadeS: 0.35, // echoTail kinds: the last chop's tail bleeds under the incoming
})

const PITCH_RATE_CLAMP = 0.2 // ±20% for the manual pitch fader (well wide/slow on purpose)

// The AudioContext and MediaElementSource nodes must survive LiveView remounts:
// createMediaElementSource() works exactly once per element, forever.
let sharedCtx = null

function context() {
  if (!sharedCtx) sharedCtx = new (window.AudioContext || window.webkitAudioContext)()
  return sharedCtx
}

function sourceFor(el) {
  if (!el._djSource) el._djSource = context().createMediaElementSource(el)
  return el._djSource
}

function equalPower(pos) {
  // pos 0 = full A, 1 = full B.
  return {a: Math.cos((pos * Math.PI) / 2), b: Math.cos(((1 - pos) * Math.PI) / 2)}
}

// Sharp "cut" crossfader curve for scratching: each deck stays SILENT across the
// far part of the throw (a comfortable dead zone, not just the exact end-stop),
// then snaps to full near its own edge — so a chop needs only a short flick and
// the off-deck never bleeds. equalPower (the smooth blend) stays the default; the
// DJ flips to this with the crossfader-curve toggle. Tunables: bigger CUT_DEAD =
// wider silent zone, smaller CUT_WIDTH = harder snap.
const CUT_DEAD = 0.3 // fraction of the throw from each edge the far deck stays silent
const CUT_WIDTH = 0.12 // ramp from silent to full after the dead zone
function cutCurve(pos) {
  const clamp = (x) => Math.min(Math.max(x, 0), 1)
  return {a: clamp((1 - pos - CUT_DEAD) / CUT_WIDTH), b: clamp((pos - CUT_DEAD) / CUT_WIDTH)}
}

function sideOf(deckId) {
  return deckId === "a" ? 0 : 1
}

function otherId(deckId) {
  return deckId === "a" ? "b" : "a"
}

// Every choice is already on the source clock. An explicit zero is intentional.
function hintPosition(hint) {
  return hint.transition?.to_ms ?? hint.track.opening?.start_ms ?? 0
}

// A freely loaded record opens its CUE memory on the first saved mark or credible entrance.
function transportCue(track) {
  if (track.opening) return track.opening.start_ms
  const points = (track.markers || []).filter(m => m && Number.isInteger(m.ms) && m.ms >= 0 &&
    (!track.duration_ms || m.ms < track.duration_ms) && m.type !== "outro" && m.type !== "vocal" &&
    (m.source !== "auto" || m.type === "intro" || isSectionCue(m, track.duration_ms)))
  return points.length ? Math.min(...points.map(m => m.ms)) : 0
}

// A side tap expands mono to both speakers before measuring each channel.
// Opposite polarities carry the same energy as an in-phase stereo pair.
function createStereoMeter(ctx, source) {
  const stereo = ctx.createGain()
  stereo.channelCount = 2
  stereo.channelCountMode = "explicit"
  source.connect(stereo)
  const split = ctx.createChannelSplitter(2)
  stereo.connect(split)
  const samples = new Float32Array(256)
  const meters = [0, 1].map(channel => {
    const analyser = ctx.createAnalyser()
    analyser.fftSize = samples.length
    split.connect(analyser, channel)
    return analyser
  })

  return () => {
    let energy = 0
    for (const analyser of meters) {
      analyser.getFloatTimeDomainData(samples)
      for (const sample of samples) energy += sample * sample
    }
    const rms = Math.sqrt(energy / (2 * samples.length))
    // A stopped filter can leave roundoff far below the precision of a full-scale sample.
    return rms > Number.EPSILON ? rms : 0
  }
}

class Deck {
  constructor(id, el, ctx) {
    this.id = id
    this.el = el
    this.ctx = ctx
    this.trackId = null
    this.bpm = null
    this.durationMs = null
    this.loadToken = 0
    this.seekVersion = 0
    this.playToken = 0
    this.playPending = false
    this.takenOut = false // the hand closed the crossfader on it since its last PLAY

    this.gain = ctx.createGain() // deck level fader
    Object.assign(this, createEq(ctx))
    this.controls = {...neutralMix}
    this.baseRate = 1 // tempo alvo (pitch fader / SYNC); o bend do jog decai para cá
    this.vinylMode = false // TOM: pitch muda a afinação; sobrevive a SYNC/brake
    this.loop = {on: false, startMs: null, endMs: null, beats: null}
    this.dry = ctx.createGain()
    this.echoSend = ctx.createGain()
    this.feedback = ctx.createGain()
    this.channel = ctx.createGain() // dry + delay, before PFL and the deck fader
    this.remixOutput = ctx.createGain() // dry + effects, before the PFL and deck fader
    this.analyser = ctx.createAnalyser()
    this.analyser.fftSize = 256
    this.level = createStereoMeter(ctx, this.analyser)

    this.echoSend.gain.value = 0
    this.echoTailUntil = 0
    this.echoAttack = null
    this.feedback.gain.value = ECHO_FEEDBACK

    sourceFor(el).disconnect()
    this.dropCue = null
    this.mediaGain = ctx.createGain()
    sourceFor(el).connect(this.mediaGain)
    this.input = ctx.createGain()
    this.mediaGain.connect(this.input)
    this.input.connect(this.hpf)
    this.toneTreble.connect(this.dry)
    this.toneTreble.connect(this.echoSend)
    this.connectDelay(0)
    this.dry.connect(this.channel)
    this.echoOutput = ctx.createGain()
    this.channel.connect(this.echoOutput)
    this.echoOutput.connect(this.remixOutput)
    this.remixOutput.connect(this.analyser)
    this.analyser.connect(this.gain) // fader AFTER the cue/meter tap (pre-fader listen)
  }

  prepareEchoRecall(mix, {warmEq = false, tail, fromCue = false} = {}) {
    const ctx = this.ctx
    const {echoSend, feedback, delay, channel, echoOutput} = this
    const live = {echoSend, feedback, delay, channel, echoOutput, tailVoice: this.tailVoice}
    const next = {echoSend: ctx.createGain(), feedback: ctx.createGain(), channel: ctx.createGain(),
      echoOutput: ctx.createGain(), echoAttack: null, echoTailUntil: 0, tailVoice: null}
    next.feedback.gain.value = ECHO_FEEDBACK
    next.echoSend.gain.value = 0
    next.delay = connectEchoDelay(ctx, next, mix.echoDelay ?? delay.delayTime.value)
    setManualEcho(next, mix.echo ?? 0, ctx.currentTime, true)
    // Repeats heard after the cue include music from before it, with the rehearsed EQ.
    const history = warmEq ? createEq(ctx) : null
    const send = next.echoSend.gain.value
    if (history) {
      applyFilter(history, mix.filter, ctx.currentTime, false)
      applyTone(history, mix.tone, ctx.currentTime, false)
      history.send = ctx.createGain()
      history.send.gain.value = send
      next.echoSend.gain.value = 0
      this.input.connect(history.hpf)
      history.toneTreble.connect(history.send)
      history.send.connect(next.delay)
    }
    const dispose = rack => {
      if (rack.tailVoice) { rack.tailVoice.stop(); rack.tailVoice.disconnect() }
      if (history) {
        if (!this.graphDestroyed) this.input.disconnect(history.hpf)
        for (const node of Object.values(history)) node.disconnect()
      }
      if (!this.graphDestroyed) {
        this.toneTreble.disconnect(rack.echoSend)
        this.dry.disconnect(rack.channel)
      }
      for (const node of [rack.echoSend, rack.feedback, rack.delay, rack.channel, rack.echoOutput]) node.disconnect()
    }
    const swap = stageEffectSwitch(ctx, echoOutput, next.echoOutput, () => Object.assign(this, next),
      () => dispose(live), () => dispose(next))
    this.toneTreble.connect(next.echoSend)
    this.dry.connect(next.channel)
    next.channel.connect(next.echoOutput)
    next.echoOutput.connect(this.remixOutput)
    if (tail || fromCue) {
      next.echoSend.gain.value = 0
      return {...swap, schedule: (when, elapsed = 0) => {
        swap.schedule(when)
        next.echoSend.gain.setValueAtTime(send, when)
        if (!tail) return
        const voice = ctx.createBufferSource()
        voice.buffer = tail
        voice.start(when, elapsed)
        voice.connect(next.channel)
        next.tailVoice = voice
        voice.onended = () => {
          voice.disconnect()
          next.tailVoice = null
          if (this.tailVoice === voice) this.tailVoice = null
        }
      }}
    }
    if (!history) return swap
    return {...swap, schedule(when) {
      const end = swap.schedule(when)
      history.send.gain.setValueAtTime(send, when)
      history.send.gain.linearRampToValueAtTime(0, end)
      next.echoSend.gain.setValueAtTime(0, when)
      next.echoSend.gain.linearRampToValueAtTime(send, end)
    }, cancel() {
      const when = swap.cancel()
      if (when === null) return
      history.send.gain.cancelScheduledValues(when)
      history.send.gain.setValueAtTime(send, ctx.currentTime)
      next.echoSend.gain.cancelScheduledValues(when)
      next.echoSend.gain.setValueAtTime(0, ctx.currentTime)
    }}
  }

  clearEcho(seconds = 0) {
    releaseEchoTail(this, this.ctx.currentTime)
    this.controls.echo = 0
    this.settleGain(this.channel)
    if (this.channel.gain.value < 0.999 || pendingEchoAttack(this, this.ctx.currentTime)) return this.releaseEcho()
    const now = this.ctx.currentTime
    this.channel.gain.setValueAtTime(1, now)
    this.settleGain(this.echoSend)
    this.echoSend.gain.linearRampToValueAtTime(0, now + seconds)
  }

  connectDelay(seconds) {
    this.delay = connectEchoDelay(this.ctx, this, seconds)
  }

  releaseEcho() {
    this.controls.echo = 0
    this.echoAttack = null
    const old = this.delay, now = this.ctx.currentTime
    this.settleGain(this.echoSend)
    this.echoSend.gain.setValueAtTime(0, now)
    this.echoSend.disconnect(old)
    this.feedback.disconnect(old)
    old.disconnect()
    // Only the old delay's buffered sound fades out. A new load or a quick
    // rescue has its own empty delay, even if it happens during these 8 ms.
    const release = this.ctx.createGain()
    old.connect(release)
    if (this.tailVoice) {
      this.tailVoice.disconnect()
      this.tailVoice.connect(release)
      this.tailVoice.stop(now + RAMP.echoReleaseMs / 1000)
      this.tailVoice = null
    }
    release.connect(this.channel)
    release.gain.setValueAtTime(1, now)
    release.gain.linearRampToValueAtTime(0, now + RAMP.echoReleaseMs / 1000)
    // Restore unity only after the compensated repeats have faded away.
    const end = now + RAMP.echoReleaseMs / 1000
    this.settleGain(this.channel)
    this.channel.gain.setValueAtTime(this.channel.gain.value, end)
    this.channel.gain.linearRampToValueAtTime(1, end + RAMP.echoReleaseMs / 1000)
    this.connectDelay(old.delayTime.value)
    this.settleGain(this.feedback)
    this.feedback.gain.setValueAtTime(ECHO_FEEDBACK, now)
    this.echoTailUntil = now + RAMP.echoReleaseMs / 1000
    setTimeout(() => {
      old.disconnect()
      release.disconnect()
    }, RAMP.echoReleaseMs)
  }

  // Loading is REFUSED while audible — the incoming track belongs on the idle deck.
  // `keep` a file that is open here and resting at that point: opening it again is silence in the
  // room. One that has to move is opened again: WebKit may lose a seek made over another.
  load(track, atMs = 0, cueMs = atMs || transportCue(track), {keep = false} = {}) {
    if (this.audible()) return false
    const open = keep && this.trackId === track.id && this.src === track.src && this.ready() && !this.el.error &&
      !this.el.seeking && [this.el.currentTime * 1000, this.positionMs()].every(ms => Math.abs(ms - atMs) < 50)
    this.useMedia(false)
    this.playPending = false
    this.wantsPlayback = false
    this.cueState = null
    this.stoppedRecordingState = null
    this.resumeFromRecording = false
    this.cueMs = cueMs
    const token = ++this.loadToken
    this.waitForTrackEnd = false
    this.trackId = track.id
    this.src = track.src
    this.showTrack = {id: track.id, bpm: track.bpm, markers: track.markers}
    this.title = track.title
    this.bpm = Number.isFinite(track.bpm) && track.bpm > 0 ? track.bpm : null
    this.durationMs = track.duration_ms || null
    this.loop = {on: false, startMs: null, endMs: null, beats: null}
    // Beat-synced default so the manual echo send sounds musical right away.
    this.delay.delayTime.value = Math.min(
      this.bpm ? (60 / this.bpm) * 0.75 : RAMP.echoFallbackDelayMs / 1000,
      2.0
    )
    // The media load algorithm resets el.playbackRate to 1 — mirror it, or the
    // first nudge/TOM toggle after a manual preload would pitch-jump.
    this.baseRate = 1
    this._cued = false
    this._seekGuard = false
    this._seekQueued = false
    const failedBackup = this.el.error
    if (open) this.el.playbackRate = 1
    else {
      this.el.src = track.src
      this.el.load()
    }
    // WebKit can carry a seek made without metadata into the next resource.
    if (failedBackup) this.el.currentTime = Math.max(0, atMs / 1000)
    this._pendingSeekMs = atMs
    this._readyToken = token
    retainScratch(this, track.id)
    return true
  }

  ready() {
    return this.el.readyState >= 3 // HAVE_FUTURE_DATA — the canplay gate
  }

  // Manual PLAY can resume the decoded platter while its native backup
  // buffers. Keep ready() strict for transitions that depend on canplay.
  get canResumeRecording() {
    if (!this.resumeFromRecording || this.wantsPlayback || !this.el.paused) return false
    const audio = getDeckAudio(this.trackId)
    return !!audio && this.platterTime() < audio.duration
  }

  whenReady(fn) {
    if (this.ready()) return fn()
    const token = this.loadToken
    const once = () => {
      this.el.removeEventListener("canplay", once)
      if (token === this.loadToken) fn()
    }
    this.el.addEventListener("canplay", once)
  }

  play(atMs = null, started, failed) {
    this.stoppedRecordingState = null
    this.resumeFromRecording = false
    this.wantsPlayback = true
    if (atMs != null) this._pendingSeekMs = atMs
    const token = ++this.playToken
    this.playPending = !this.ready()
    this.whenReady(() => {
      if (token !== this.playToken) return
      this.useMedia()
      this.playPending = false
      const seek = this._pendingSeekMs
      this._pendingSeekMs = null
      if (seek != null) {
        const target = this.clampPosition(seek / 1000)
        if (target !== this.el.currentTime) {
          this._seekGuard = true
          this.el.currentTime = target
        }
      }
      this.el.play().then(started, failed || (() => {
        // An explicit pause, a replacement load or the decoded voice can outlive this request.
        if (token !== this.playToken || !this.wantsPlayback || this.entry || this.el.error || !this.el.paused) return
        this.playRefused()
      }))
    })
  }

  // The recording already owns audible playback. A buffering or stalled native
  // backup can join silently at its current head while this load still owns it.
  followRecording() {
    const owner = this.entry, token = ++this.playToken
    this.wantsPlayback = true
    this.playPending = false
    this._pendingSeekMs = null
    if (this.el.error) {
      this._seekQueued = false
      return
    }
    this.whenReady(() => {
      if (this.playToken !== token || this.entry !== owner || this.el.error) return
      const head = owner.position()
      if (this.el.currentTime !== head) this.el.currentTime = head
      if (this.el.paused) this.el.play().catch(() => {})
    })
  }

  // The native transport opens behind both buses. Keep the platter parked at
  // the chosen cue while the outgoing record performs its gesture.
  primeDrop(cue) {
    this.dropCue = cue
    this.mediaGain.gain.setValueAtTime(0, this.ctx.currentTime)
  }

  playDecoded(buffer, offset, mix, softenStart) {
    if (this.dropCue !== null) {
      this.dropCue = null
      this._cued = false
      if (this.el.currentTime !== offset) this.el.currentTime = offset
      if (this.el.paused) this.el.play().catch(() => {}) // the recording owns the audible start
    }
    this.useMedia(false)
    this.decodedTransport(buffer, offset, mix, undefined, softenStart)
  }

  preparePassageAudio(buffer, offset, mix, outgoing = false, splice) {
    if (outgoing && this.entry) return this.entry.prepareRecall(buffer, offset, mix, splice)
    return this.decodedTransport(buffer, offset, mix, {outgoing, splice})
  }

  decodedTransport(buffer, offset, mix, stage, softenStart) {
    let progressTimer
    const entry = startDecodedEntry(this.ctx, this.el, buffer, offset, this.input, this.mediaGain, ended => {
      clearInterval(progressTimer)
      if (this.entry !== entry) return // a deliberate handoff or stop already took ownership
      this.entry = null
      // The final PCM sample can arrive after the silent backup has already failed.
      this.stoppedRecordingState = ended ? "ended" : null
      if (ended) this.recordEnded()
      else if (this.el.error && this.wantsPlayback) this.recordError()
    }, mix, () => this.wantsPlayback && this.loop.on && this.recordEnded(), stage, softenStart)
    // Muted media can stall without a timeupdate while the record reaches its AUTO point.
    const own = () => {
      // The recording now owns playback, even if the native play promise is still pending.
      this.startingPlatter = null
      this.stoppedRecordingState = null
      this.entry = entry
      this.durationMs = buffer.duration * 1000
      progressTimer = setInterval(this.recordProgress, 100)
    }
    if (stage) return {launch(when, head) { entry.launch(when, head); own() },
      schedule: entry.launch, commit: own, discard: entry.discard}
    own()
  }

  get pitchPending() {
    return this.pendingRate?.token === this.playToken && this.baseRate !== this.playbackRate
  }

  get pitchOnResume() {
    return this.pendingRate?.ready === null
  }

  get playbackRate() {
    return this.entry?.rate() ?? this.el.playbackRate
  }

  useMedia(sync = true) {
    const previous = this.entry
    this.entry = null
    previous?.release(sync)
  }

  // A native tempo change can stall even a ready media element.
  // Bridge to the cached stereo record before changing its backup. A seek has
  // a fixed target; a running platter advances while the new voice is prepared.
  takeCachedRecord(mix, target) {
    if (this.entry || !this.wantsPlayback || !this.audible() || this.stopBrake) return
    const buffer = getDeckAudio(this.trackId)
    const head = target ?? this.el.currentTime
    if (!buffer || head >= buffer.duration) return
    let prepared
    try {
      prepared = this.preparePassageAudio(buffer, head, mix, true)
      prepared.launch(this.ctx.currentTime, target ?? this.el.currentTime)
    } catch { prepared?.discard() }
  }

  seek(seconds, positionAfter, {loopWrap = false} = {}) {
    const recording = this.entry
    // Its decoded copy ended and its media element still runs: a jump keeps the record playing.
    // WebKit says "ended" before it stops, and may stop all the same: a loop counts from its next lap.
    if (!recording && !this.wantsPlayback && !this.el.paused && !this.el.error &&
        !(this.loop.on && this.el.ended)) this.recordReturned()
    if (recording || seconds !== this.el.currentTime) this.seekVersion++
    if (recording) {
      recording.seek(seconds, positionAfter)
    } else if (seconds !== this.el.currentTime) {
      this.takeCachedRecord({rate: this.playbackRate, vinyl: this.vinylMode}, seconds)
    }
    this.el.currentTime = seconds
    if (recording && this.wantsPlayback && this.el.paused && !this.el.error) this.el.play().catch(() => {})
    this.fx?.moved({loopWrap})
  }

  pause({parkReceiver = false} = {}) {
    // The media stopped before its decoded copy, or never started: it has no pause to report.
    if ((this.entry || this.playPending) && this.el.paused) setTimeout(() => this.recordStopped?.())
    if (this.entry) {
      // WebKit can leave a paused backup at HAVE_CURRENT_DATA after even
      // a tiny sync seek. Park the heard position for PLAY or a new hint.
      if (parkReceiver) this._pendingSeekMs = this.entry.position() * 1000
      this.resumeFromRecording = true
      if (this.el.error) this.stoppedRecordingState = getDeckAudio(this.trackId) ? "ready" : null
    }
    this.wantsPlayback = false
    this.playToken++
    this.playPending = false
    this.el.pause()
    // An effect scheduled on the audio clock would carry on over a stopped record.
    this.fx?.reset()
    if (this.pendingRate) {
      // Carry the fader setting into the next PLAY while the backup is silent.
      this.pendingRate = null
      if (this.el.playbackRate !== this.baseRate) this.el.playbackRate = this.baseRate
      if (this.el.preservesPitch !== !this.vinylMode) this.el.preservesPitch = !this.vinylMode
    }
    if (this.dropCue !== null) {
      this.el.currentTime = this.dropCue
      this.dropCue = null
      this.mediaGain.gain.setValueAtTime(1, this.ctx.currentTime)
    }
    this.useMedia(!parkReceiver)
  }

  audible() {
    if (this.dropCue !== null || this.trackId == null) return false
    return !!this.entry || (!this.el.error && !this.el.paused && !this.el.ended)
  }

  seeking() {
    return this._seekQueued || (!this.entry && this.el.seeking)
  }

  // A failed backup never reports the end that its decoded copy reached.
  ended() {
    return !this.entry && (this.el.ended || (!!this.el.error && this.stoppedRecordingState === "ended"))
  }

  positionMs() {
    // WebKit can hold back the seek that parks a stopped record until its next PLAY,
    // with the media clock still where it stopped. The record is where that seek lands.
    if (this._pendingSeekMs != null && !this.audible()) return Math.round(this._pendingSeekMs)
    return Math.round((this.dropCue ?? this.entry?.position() ?? this.el.currentTime) * 1000)
  }

  platterTime(time) {
    return this._pendingSeekMs == null ? (this.dropCue ?? this.entry?.position(time) ?? this.el.currentTime) : this._pendingSeekMs / 1000
  }

  cueClock(exit, mix) {
    if (!this.entry || this._pendingSeekMs != null || this.dropCue != null ||
        (mix && (mix.rate !== this.playbackRate || mix.vinyl !== this.vinylMode))) return null
    return this.entry.clockAt(exit)
  }

  get duration() {
    return this.el.error && this.durationMs ? this.durationMs / 1000 : this.el.duration
  }

  clampPosition(seconds) {
    const duration = this.duration
    return Math.max(duration ? Math.min(seconds, duration - 0.001) : seconds, 0)
  }

  retuneRecording(rate) {
    const changingMode = rate !== 1 && this.el.preservesPitch !== !this.vinylMode
    if (!this.entry && (this.playbackRate !== rate || changingMode)) this.takeCachedRecord({rate, vinyl: this.vinylMode})
    return this.entry?.nudge(rate)
  }

  resetRate() {
    this.baseRate = 1
    this.el.preservesPitch = !this.vinylMode
    this.el.playbackRate = 1
  }

  // Cancel scheduled automation and settle at the CURRENT value — the fix for
  // the stranded-near-zero ramps: interruption never abandons a param mid-air.
  settleParam(param) {
    const now = this.ctx.currentTime
    const current = param.value
    param.cancelScheduledValues(now)
    param.setValueAtTime(current, now)
  }

  settleGain(node) {
    this.settleParam(node.gain)
  }

  destroyGraph() {
    this.graphDestroyed = true
    this.tailVoice?.stop()
    const nodes = [
      this.gain,
      this.mediaGain,
      this.input,
      this.hpf,
      this.lpf,
      this.voice,
      this.bass,
      this.toneTrim,
      this.toneBass,
      this.toneTreble,
      this.dry,
      this.echoSend,
      this.delay,
      this.feedback,
      this.channel,
      this.echoOutput,
      this.remixOutput,
      this.analyser,
    ]
    for (const node of nodes) {
      try {
        node.disconnect()
      } catch (_e) {
        // already disconnected
      }
    }
    try {
      sourceFor(this.el).disconnect()
    } catch (_e) {
      // idem
    }
  }
}

export function createEngine({deckElA, deckElB, callbacks = {}}) {
  const ctx = context()
  const master = ctx.createGain()
  let masterLevel = master.gain.value
  const masterAnalyser = ctx.createAnalyser()
  masterAnalyser.fftSize = 256
  const masterRms = createStereoMeter(ctx, masterAnalyser)

  const decks = {
    a: new Deck("a", deckElA, ctx),
    b: new Deck("b", deckElB, ctx),
  }
  for (const deck of Object.values(decks)) {
    deck.fx = createOneClickFx(ctx, deck, (name, payload) => emit(name, payload), undefined, transitioning,
      () => programDeck() === deck.id)
  }
  const xfade = {a: ctx.createGain(), b: ctx.createGain(), pos: 0.5, goal: 0.5, rampEnd: 0, curve: "smooth"}
  // The crossfader gain map: smooth equal-power for mixing, sharp cut for
  // scratching (the DJ toggles it). Transitions IGNORE this and always ramp
  // equal-power — a fired blend stays smooth regardless of the toggle.
  const xfadeGains = (pos) => (xfade.curve === "sharp" ? cutCurve(pos) : equalPower(pos))
  const shut = deck => xfadeGains(returnPosition())[deck.id] < 0.1
  // The DJ took it out with its own level. The fader cannot bring it back.
  const muted = deck => deck.controls.level < 0.1

  // Audio owns the destination. A gesture sets both fields immediately, while
  // a scheduled landing can be several frames ahead of the display. Every
  // temporary owner (drop, pad, breather) must give back the same mix.
  const returnPosition = () => xfade.goal

  const scratchMix = ctx.createGain()

  function connectPunch(level, audible) {
    const rack = createPunch(ctx, level)
    rack.gate = ctx.createGain()
    rack.gate.gain.value = audible ? 1 : 0
    scratchMix.connect(rack.input)
    rack.output.connect(rack.gate)
    rack.gate.connect(master)
    return rack
  }

  let punch = connectPunch(0, true), punchLevel = 0

  function preparePunchRecall(level) {
    const live = punch, next = connectPunch(level, false)
    const dispose = rack => {
      if (!mediaEvents.signal.aborted) scratchMix.disconnect(rack.input)
      for (const node of [rack.input, rack.compressor, rack.output, rack.gate]) node.disconnect()
    }
    return stageEffectSwitch(ctx, live.gate, next.gate, () => { punch = next },
      () => dispose(live), () => dispose(next))
  }

  decks.a.gain.connect(xfade.a)
  decks.b.gain.connect(xfade.b)
  xfade.a.connect(scratchMix)
  xfade.b.connect(scratchMix)

  const g = xfadeGains(xfade.pos)
  xfade.a.gain.value = g.a
  xfade.b.gain.value = g.b

  // ── headphone cue (PFL): pre-fader taps → per-deck switch → cue bus ─────────
  const cue = {
    a: ctx.createGain(),
    b: ctx.createGain(),
    bus: ctx.createGain(),
    on: {a: false, b: false},
    mode: "stereo", // "quad" when the output device exposes 4+ channels
  }
  cue.a.gain.value = 0
  cue.b.gain.value = 0
  decks.a.analyser.connect(cue.a)
  decks.b.analyser.connect(cue.b)
  const pfl = ctx.createGain()
  cue.a.connect(pfl)
  cue.b.connect(pfl)
  pfl.connect(cue.bus)
  const rehearsal = createRehearsal(ctx, cue.bus, pfl)
  // Force the two buses stereo at the tap points: mono tracks would otherwise
  // reach the quad splitters as 1 channel and zero-pad the right side dead.
  master.channelCount = 2
  master.channelCountMode = "explicit"
  cue.bus.channelCount = 2
  cue.bus.channelCountMode = "explicit"
  // Stereo-mode fallback: a routable stream the hook can point at any output
  // device (<audio srcObject + setSinkId>). NOT fed in quad mode — the cue
  // must never reach a device's main channels by accident.
  const cueStreamDest = ctx.createMediaStreamDestination()

  let deviceFeed
  let outputNodes = []
  let routedChannels = 0

  // Wire master (and, on 4-channel interfaces, the cue bus) to the device.
  // DJ2GO2 Touch is a 4-out card: main = channels 1/2, phones = 3/4 — with it
  // as the output device, the browser can feed the room AND the headphones.
  function wireOutputs() {
    const maxCh = ctx.destination.maxChannelCount || 2
    if (maxCh === routedChannels) return
    cancelRoomReading()
    programMeter?.stop()
    rehearsal.stop()
    try {
      master.disconnect()
    } catch (_e) {
      // not connected yet
    }
    try {
      cue.bus.disconnect()
    } catch (_e) {
      // idem
    }
    for (const node of outputNodes) {
      try {
        node.disconnect()
      } catch (_e) {
        // idem
      }
    }
    outputNodes = []
    master.connect(masterAnalyser)

    if (maxCh >= 4) {
      ctx.destination.channelCount = 4
      ctx.destination.channelCountMode = "explicit"
      ctx.destination.channelInterpretation = "discrete"
      const merger = ctx.createChannelMerger(4)
      const masterSplit = ctx.createChannelSplitter(2)
      const cueSplit = ctx.createChannelSplitter(2)
      master.connect(masterSplit)
      cue.bus.connect(cueSplit)
      masterSplit.connect(merger, 0, 0)
      masterSplit.connect(merger, 1, 1)
      cueSplit.connect(merger, 0, 2)
      cueSplit.connect(merger, 1, 3)
      deviceFeed = merger
      outputNodes = [merger, masterSplit, cueSplit]
      cue.mode = "quad"
    } else {
      // Undo any leftover quad destination config from a device switch. A machine
      // with no output device reports 0 channels and refuses any count: keep its default.
      if (ctx.destination.maxChannelCount > 0) {
        ctx.destination.channelCountMode = "explicit"
        ctx.destination.channelCount = Math.min(2, maxCh)
        ctx.destination.channelInterpretation = "speakers"
      }
      deviceFeed = master
      // The routable fallback only exists in stereo mode — in quad the cue
      // rides channels 3/4 and must not double anywhere else.
      cue.bus.connect(cueStreamDest)
      cue.mode = "stereo"
    }
    if (roomAvailable) deviceFeed.connect(ctx.destination)
    routedChannels = maxCh
    if (roomAvailable && (decks.a.audible() || decks.b.audible())) programMeter?.start()
    emit("cueMode", {mode: cue.mode, maxChannels: maxCh})
  }

  const state = {
    activeDeck: null, // "a" | "b" | null — who owns the set boundary
    hint: null, // {deck, track, transition} armed on the idle deck
    hintWaiting: null, // the one that asked for that deck while it was busy
    transitionToken: 0,
    firedForTrack: null, // dedupes transition vs ended for one boundary
    rescue: null, // outgoing load that can still be brought back
    pendingEntry: null, // receiving deck reserved until its entry starts
    landDrop: null, // lands that entry now, when it is a drop into a record that already plays
    cancelEntry: null, // revokes an entry waiting for media playback
    waitingForNext: false, // the outgoing ended before the authorized preload was ready
    lastFireAt: null, // performance.now() of the last fired transition
    autoOn: false,
    // "Ainda não!": offset added to the AUTO fire point for the CURRENT
    // boundary only — cleared whenever the boundary advances or changes hands.
    postponeMs: 0,
    // Breather in progress. Until its rest begins, the outgoing phrase is still playing.
    breatherGap: null,
    stopScratchDrop: null,
    // User "comprimento" knob: scales every transition's timings around the
    // reference length (REF_LEN_S = the default crossfade). 1.0 = as designed.
    transitionScale: 1,
    // Per-fire squeeze: when the outgoing track has less runway than the knob
    // asks for, THIS run shrinks to fit instead of truncating mid-blend.
    fireScale: 1,
  }

  const REF_LEN_S = RAMP.crossfadeS // 8s — the seconds shown on the length control

  // Scale a base duration by the user's length knob (never below a tiny floor,
  // so a "cut" stays a cut and no ramp collapses to an instant click).
  const dur = (v) => Math.max(v * state.transitionScale * state.fireScale, 0.05)

  const emit = (name, payload) => callbacks[name] && callbacks[name](payload)

  // "No ar" = the deck the crossfader favors, among the ones actually playing.
  // With both decks running (mid-mix) the knob decides — not the play buttons.
  function audibleDeckId() {
    return leadingDeck(decks.a.audible(), decks.b.audible())
  }

  function leadingDeck(aOn, bOn) {
    if (aOn && bOn) {
      // Dead center (e.g. bass_swap parks at 0.5 for the whole overlap): the
      // knob says nothing, so the boundary owner is "no ar" — not always A.
      if (Math.abs(xfade.pos - 0.5) < 0.02 && state.activeDeck) return state.activeDeck
      return xfade.pos <= 0.5 ? "a" : "b"
    }
    if (aOn) return "a"
    if (bOn) return "b"
    return null
  }

  let roomAvailable = true
  // PFL taps the deck before its fader. Only the post-fader route contributes to the floor.
  function programDeck() {
    if (!roomAvailable || ctx.state === "suspended" || ctx.state === "interrupted") return null
    const inMix = deck => deck.audible() && deck.gain.gain.value * xfade[deck.id].gain.value * master.gain.value > .001
    return leadingDeck(inMix(decks.a), inMix(decks.b))
  }

  let roomEnd = null // a single unheard boundary, cleared when the DJ takes over
  const programMeter = (callbacks.programScore || callbacks.programPeak) &&
    createProgramMeter(ctx, masterAnalyser, callbacks.programPeak)
  let roomReading = null
  function cancelRoomReading() {
    roomReading?.cancel()
    roomReading = null
  }

  const show = createShow(ctx, checkAudio => {
    const deck = decks[state.activeDeck]
    if (!deck?.trackId) return {deck: null}
    const until = state.autoOn && state.hint?.transition && !deck.waitForTrackEnd
      ? firePoint(autoHint(deck).transition, deck) - 4000 : Infinity
    if (!checkAudio) return {deck, until}
    const ready = roomAvailable && masterLevel > .001 && ctx.state !== "suspended" && ctx.state !== "interrupted" &&
      deck.audible() && (deck.entry || deck.ready()) && !deck.seeking() && !deckHeld(deck.id) &&
      !deck.loop.on && !jog[deck.id].bend && !scratch.a.active && !scratch.b.active &&
      !decks[otherId(deck.id)].audible() && !passage.current() && !state.cancelEntry &&
      !state.breatherGap && !deck.stopBrake && !deck.stopEcho &&
      xfade[deck.id].gain.value >= .999 && deck.gain.gain.value > .001 && master.gain.value > .001
    const neutral = !deck.controls.echo && !deck.controls.filter && !deck.controls.tone && dryForBlend(deck)
    return {deck, ready, neutral, until}
  }, getDeckAudio, event => emit("showSettled", event))

  function applyDeckEcho(deck, amount, now) {
    deck.controls.echo = amount
    setManualEcho(deck, amount, now)
  }

  // A one-click effect chopping the dry (Repete, Tremolo) or sweeping the filters is not the DJ's
  // mix: a transition or a passage resets it as it starts (fx.reset), so it reads as neutral.
  const dryOpen = deck => Math.abs(deck.dry.gain.value - 1) < 0.001 || deck.fx.holds("dry")

  function dryForBlend(deck) {
    return !deck.stopEcho && deck.echoSend.gain.value < 0.0001 && !(ctx.currentTime < deck.echoTailUntil) &&
      Math.abs(deck.channel.gain.value - 1) < 0.001 && dryOpen(deck) && Math.abs(deck.bass.gain.value) < 0.01
  }

  function canMeasureBlend(from, to, mix) {
    // Room recall smooths the already-playing deck. Only promise measured headroom
    // when its live path is already neutral and at or below the saved level.
    return !mix?.out.echo && !mix?.into.echo && !mix?.punch && !punchLevel && punch.input.gain.value <= 1.001 && punch.compressor.threshold.value >= -0.01 && master.gain.value <= 1.001 &&
      dryForBlend(from) && dryForBlend(to) && xfade[from.id].gain.value >= 0.999 &&
      from.playbackRate === 1 && from.controls.tone === 0 && from.controls.filter === 0 &&
      (from.fx.holds("filters") || (Math.abs(from.hpf.frequency.value - 10) < 0.1 && Math.abs(from.lpf.frequency.value - 20_000) < 1)) &&
      Math.abs(from.toneBass.gain.value) < 0.01 && Math.abs(from.toneTreble.gain.value) < 0.01 &&
      Math.abs(from.toneTrim.gain.value - 1) < 0.001 && from.gain.gain.value <= (mix?.out.level ?? 1) + 0.001
  }

  function bassReady(from, to, mix) {
    function ready(deck, saved) {
      if (dryForBlend(deck)) return true
      if (!saved || deck.stopEcho || Math.abs(deck.feedback.gain.value - ECHO_FEEDBACK) >= .001 ||
          !dryOpen(deck) || Math.abs(deck.bass.gain.value) >= .01) return false
      const steadyEcho = saved.echo > 0 && deck.controls.echo > 0 && deck.echoTailUntil === Infinity
      return steadyEcho || Boolean(from.entry && needsEchoRecall(deck, saved))
    }
    return xfade[from.id].gain.value >= .999 && ready(from, mix?.out) && ready(to, mix?.into)
  }

  function canRecallPassage(from, to, plan, kind) {
    if (kind === "bass_swap") return bassReady(from, to, plan?.mix)
    return kind !== "blend" || !plan?.blendCurve || canMeasureBlend(from, to, plan.mix)
  }

  function needsEchoRecall(deck, saved) {
    return (deck.controls.echo ?? 0) !== (saved.echo ?? 0) ||
      (saved.echo ? deck.delay.delayTime.value !== saved.echoDelay : ctx.currentTime < deck.echoTailUntil)
  }

  let preparedPassage = null, earlyReceiver = null, armedEcho = null, draftEcho = null

  function prepareRehearsalEcho(deckId, mix) {
    const deck = decks[deckId]
    if (draftEcho && deck?.entry === draftEcho.entry &&
        ["echo", "echoDelay", "tone", "filter", "rate", "vinyl"].every(key => draftEcho.mix[key] === mix?.[key])) return
    draftEcho?.effect.discard()
    draftEcho = null
    if (!deck?.entry || !mix?.echo) return
    try {
      draftEcho = {deck, entry: deck.entry, mix, edited: false,
        tempoEdited: deck.baseRate !== mix.rate || deck.vinylMode !== mix.vinyl, firstRepeat: ctx.currentTime + mix.echoDelay,
        effect: deck.prepareEchoRecall(mix, {warmEq: true})}
    } catch { /* Arming or confirming can retry if the private delay is unavailable. */ }
  }

  function releaseArmedEcho(choice) {
    if (!armedEcho || armedEcho.choice !== choice) return
    armedEcho.effect.discard()
    armedEcho = null
  }

  function releasePrepared(choice) {
    if (preparedPassage?.choice !== choice) return
    preparedPassage.discard()
    preparedPassage = null
  }

  function preparePair(choice, from, to, head, mix, warmEffects = false) {
    const {plan} = choice
    const entry = from.entry, rate = from.baseRate, vinyl = from.vinylMode
    const incoming = to.preparePassageAudio(plan.incoming, plan.inStart, mix.into)
    const effects = []
    let outgoing
    try {
      const splice = recallSplice(choice.splices, plan.outgoing, head, mix.out.rate)
      const restarted = entry && entry !== choice.outRecord
      if (splice || restarted || jog[from.id].bend || rate !== mix.out.rate || from.playbackRate !== mix.out.rate || vinyl !== mix.out.vinyl) {
        outgoing = from.preparePassageAudio(plan.outgoing, head, mix.out, true, splice)
      }
      if (warmEffects && entry) {
        const warmEq = mix.out.echo > 0 && (mix.out.filter !== from.controls.filter || mix.out.tone !== from.controls.tone)
        const recall = warmEq || needsEchoRecall(from, mix.out)
        const heardEdits = armedEcho?.edited && (from.cueClock(head) ?? ctx.currentTime) >= armedEcho.firstRepeat
        const moved = from.seekVersion !== choice.outSeekVersion
        const changedTempo = armedEcho?.choice === choice && armedEcho.tempoEdited
        const tail = (moved || restarted || changedTempo) && rehearsal.echoTail(plan)
        if (tail) effects.push(from.prepareEchoRecall(mix.out, {tail}))
        else if (armedEcho?.choice === choice && armedEcho.entry === entry && (heardEdits || recall)) {
          const {effect} = armedEcho
          // Withdrawing confirmation cancels the switch while the armed delay keeps ringing privately.
          effects.push({...effect, discard: effect.cancel})
        } else if (recall) effects.push(from.prepareEchoRecall(mix.out, {warmEq}))
        if (mix.punch != null && mix.punch !== punchLevel) effects.push(preparePunchRecall(mix.punch))
      }
      // The audition starts the incoming delay at its first sample, even after a parked scratch.
      if (mix.into.echo || needsEchoRecall(to, mix.into)) {
        effects.push(to.prepareEchoRecall(mix.into, {fromCue: true}))
      }
    } catch (error) {
      incoming.discard()
      outgoing?.discard()
      for (const effect of effects) effect.discard()
      throw error
    }
    return {choice, incoming, outgoing, effects,
      matches: () => from.entry === entry && from.baseRate === rate && from.vinylMode === vinyl,
      discard() {
        incoming.discard()
        outgoing?.discard()
        for (const effect of effects) effect.discard()
      }}
  }

  const passage = createPassage(decks, (from, to, plan, kind) =>
    from.audible() && !deckHeld(from.id) && !from.loop.on && !state.breatherGap &&
    to.trackId != null && !deckBusy(to.id) && !to.el.error && to.ready() &&
    canRecallPassage(from, to, plan, kind), startPassage, {
      armed(choice) {
        show.cancel()
        const from = decks[choice.pair.from]
        choice.outRecord = from.entry
        choice.outSeekVersion = from.seekVersion
        prepareRehearsalEcho(choice.pair.from, choice.plan.mix?.out)
        if (draftEcho) {
          armedEcho = {...draftEcho, choice}
          draftEcho = null
        }
      },
      cueWaitMs(choice) {
        if (preparedPassage?.choice !== choice || !preparedPassage.matches()) return null
        const {pair, plan} = choice
        const from = decks[pair.from], to = decks[pair.to]
        if (to.entry || !to.el.paused || !bassReady(from, to, plan.mix) || xfade[to.id].gain.value >= .001) return null
        const at = from.cueClock(plan.exit ?? choice.exitMs / 1000)
        return at == null ? null : (at - ctx.currentTime) * 1000
      },
      confirmed(choice) {
        const {plan, pair} = choice
        const from = decks[pair.from]
        if (plan.mix && from.positionMs() < choice.exitMs) {
          try {
            preparedPassage = preparePair(choice, from, decks[pair.to], plan.exit ?? choice.exitMs / 1000, plan.mix, true)
          } catch { /* A failed speculative allocation gets one ordinary attempt at the cue. */ }
        }
        if (!callbacks.roomScore) return
        cancelRoomReading()
        roomReading = observeRoomPassage(ctx, masterAnalyser, choice, decks[choice.pair.from], (data, comparable = true) => {
          roomReading = null
          const reference = comparable ? choice.reference : {...choice.reference, differentWindow: true}
          emit("roomScore", {data, reference})
        })
      },
      abandoned(choice, keepArmed) {
        releasePrepared(choice)
        if (!keepArmed) releaseArmedEcho(choice)
        if (roomReading?.choice === choice) cancelRoomReading()
      }
    })

  function deckMix(id) {
    const deck = decks[id]
    const echoDelay = deck.controls.echo ? {echoDelay: deck.delay.delayTime.value} : {}
    return {...deck.controls, ...echoDelay, rate: deck.baseRate, vinyl: deck.vinylMode}
  }

  function recallControls(deck, mix) {
    cancelBend(deck.id)
    deck.baseRate = mix.rate
    deck.vinylMode = mix.vinyl
    if (deck.el.preservesPitch !== !mix.vinyl) deck.el.preservesPitch = !mix.vinyl
    if (deck.el.playbackRate !== mix.rate) deck.el.playbackRate = mix.rate
    const {rate, vinyl, level, filter, tone, echo = 0} = mix
    deck.controls = {rate, vinyl, level, filter, tone, echo}
  }

  function scheduleDeckEqAndLevel(deck, mix, smooth, now, write = setMixParam, previous) {
    if (previous?.filter !== mix.filter) applyFilter(deck, mix.filter, now, smooth, write)
    if (previous?.tone !== mix.tone) applyTone(deck, mix.tone, now, smooth, write)
    if (previous?.level !== mix.level) write(deck.gain.gain, mix.level, now, smooth)
  }

  function scheduleDeckMix(deck, mix, smooth, now) {
    if (mix.echo && deck.delay.delayTime.value !== mix.echoDelay) deck.delay.delayTime.setValueAtTime(mix.echoDelay, now)
    if ((mix.echo ?? 0) !== deck.controls.echo) applyDeckEcho(deck, mix.echo ?? 0, now)
    scheduleDeckEqAndLevel(deck, mix, smooth, now)
  }

  function startPassage(from, to, choice, complete, early) {
    const {plan, kind} = choice
    // The passage owns both decks now, like a transition: Auto's beds and chops let go.
    from.fx.reset()
    to.fx.reset()
    const fade = rehearsalOverlap(plan, kind)
    const mix = plan.mix ?? {out: deckMix(from.id), into: deckMix(to.id)}
    const version = faderVersion
    const mute = xfade[to.id].gain
    const previous = mute.value
    const outGain = xfade[from.id].gain
    const queuedMix = []
    function queueParam(param, value, time, smooth, tau = .01) {
      // A target starts at the value on the audio clock, including any ongoing knob adjustment.
      if (smooth) param.setTargetAtTime(value, time, tau)
      else param.setValueAtTime(value, time)
      queuedMix.push(param)
    }
    let now, change, token, atMs, prepared, scheduled = false
    if (early) {
      earlyReceiver = to
      to.primeDrop(to.platterTime())
    }
    mute.cancelScheduledValues(ctx.currentTime)
    mute.setValueAtTime(0, ctx.currentTime)
    const restore = () => {
      if (early) earlyReceiver = null
      if (scheduled) {
        prepared?.outgoing?.discard()
        for (const effect of prepared.effects) effect.discard()
        for (const param of queuedMix) param.cancelScheduledValues(now)
        outGain.cancelScheduledValues(now)
        mute.cancelScheduledValues(now)
        if (kind === "bass_swap") {
          from.bass.gain.cancelScheduledValues(now)
          to.bass.gain.cancelScheduledValues(now)
        }
      }
      if (to.playToken === playToken && to.loadToken === choice.pair.toLoad) {
        if (early) to.useMedia(false)
        to.pause()
      }
      if (version === faderVersion) mute.setValueAtTime(previous, ctx.currentTime)
    }
    function scheduleFaders() {
      if (early) {
        scheduleDeckEqAndLevel(from, mix.out, true, now, queueParam, from.controls)
        scheduleDeckEqAndLevel(to, mix.into, false, now, queueParam, to.controls)
      } else {
        to.dry.gain.setValueAtTime(1, now)
        to.bass.gain.setValueAtTime(0, now)
        scheduleDeckMix(from, mix.out, true, now)
        scheduleDeckMix(to, mix.into, false, now)
      }
      const outLevel = outGain.value
      outGain.cancelScheduledValues(now)
      const curve = kind === "blend" && plan.blendCurve
      if (kind === "bass_swap") {
        scheduleRehearsalBass(from.bass.gain, "out", change, fade, now)
        scheduleRehearsalBass(to.bass.gain, "into", change, fade, now)
      }
      scheduleBlend(outGain, curve, 0, change, fade, now, outLevel)
      scheduleBlend(mute, curve, 1, change, fade, now)
    }
    function publish() {
      if (early) prepared.outgoing?.commit()
      for (const effect of prepared.effects) effect.commit()
      if (early) {
        earlyReceiver = null
        token = interruptTransition({startingPassage: true})
        to.dropCue = null
      }
      releaseArmedEcho(choice)
      state.lastFireAt = performance.now()
      state.rescue = {deck: from.id, load: from.loadToken}
      state.faderVersion = faderVersion
      to._cued = false
      if (roomReading?.choice === choice) roomReading.arrive(change)
      const remaining = Math.max(0, change + fade - ctx.currentTime)
      xfade.rampEnd = change + fade
      animateXfadePos(sideOf(to.id), Math.max(remaining, .001))
      after(remaining, () => finishOutgoing(from, token))
      // Decoder rate setters and UI callbacks may run synchronously. The CUE,
      // EQ and both faders must already be on the audio clock before these.
      if (mix.punch != null && mix.punch !== punchLevel) {
        punchLevel = early ? mix.punch : punch.set(mix.punch)
        emit("punchApplied", {level: punchLevel})
      }
      recallControls(from, mix.out)
      recallControls(to, mix.into)
      rehearsal.stop()
      clearLoop(to)
      handoff(from, to, {fromTrackId: from.trackId, fromTitle: from.title, deck: to.id, type: kind,
        mode: "manual", origin: "rehearsal", atMs})
      emit("mixApplied", {deck: from.id, mix: mix.out})
      emit("mixApplied", {deck: to.id, mix: mix.into})
    }
    to.play(plan.inStart * 1000, () => {
      const owned = to.playToken === playToken && !deckHeld(from.id) && !deckHeld(to.id) &&
        canRecallPassage(from, to, plan, kind)
      if (!owned || passage.current() !== choice || choice.phase !== "starting") return complete(false)
      let landed = false
      try {
        if (preparedPassage?.choice === choice && preparedPassage.matches()) {
          prepared = preparedPassage
          preparedPassage = null
        } else {
          releasePrepared(choice)
          prepared = preparePair(choice, from, to, from.platterTime(), mix)
        }
        const clock = ctx.currentTime
        const head = from.platterTime(clock), exit = plan.exit ?? choice.exitMs / 1000
        const liveHead = Math.max(head, exit)
        // A late PLAY acknowledgement must join the beat the outgoing record has reached.
        const elapsed = from.entry ? (liveHead - exit) / mix.out.rate : 0
        const incomingHead = plan.inStart + elapsed * mix.into.rate
        if (incomingHead >= plan.incoming.duration) return complete(false)
        landed = complete(true, () => {
          if (!early) {
            token = interruptTransition({startingPassage: true})
            settleTransitionParams(to)
          }
          now = Math.max(clock, from.cueClock(liveHead) ?? clock + (liveHead - head) / from.playbackRate)
          change = now - elapsed
          atMs = Math.round(liveHead * 1000)
          prepared.incoming.launch(now, incomingHead)
          if (early) prepared.outgoing?.schedule(now, liveHead)
          else prepared.outgoing?.launch(now, liveHead)
          scheduled = early
          for (const effect of prepared.effects) effect.schedule(now, elapsed)
          scheduleFaders()
        }, early && {remaining: () => (now - ctx.currentTime) * 1000, publish})
      } catch { complete(false) } finally {
        if (!landed) prepared?.discard()
      }
      if (!landed) return
      if (!early) publish()
    }, () => complete(false))
    const playToken = to.playToken
    return restore
  }

  // ── boundary handling: ONE advance per track, whatever triggers it ──────────

  function boundaryOnce(trackId, fn) {
    if (state.firedForTrack === trackId) return
    state.firedForTrack = trackId
    fn()
  }

  // Callers differ on purpose about the armed hint and the postponement, so each one says it.
  function takeFloor(id) {
    state.activeDeck = id
    state.firedForTrack = null
  }

  // The record on air is gone before its time, and this one still runs.
  function returnFloor(deck) {
    startOnFloor(deck)
    if (shut(deck)) setCrossfader(sideOf(deck.id))
  }

  // The record the room heard is over, and the one on air runs behind a fader the DJ left shut.
  function openOnAir(over) {
    const deck = decks[state.activeDeck]
    if (!over.wantsPlayback || muted(over) || state.cancelEntry || !deck || deck === over || !shut(deck)) return
    if (deck.audible()) setCrossfader(sideOf(deck.id))
    // One still loading may never come, and the DJ goes back to the other. In the DJ's hand it
    // sounds when the hand lets go.
    else if (deck.playPending || autoScratch[deck.id]?.wasPlaying || platterWillResume(deck)) openingFor = faderVersion
  }

  // The room is empty and the crossfader opens to the first record that plays, unless the hand
  // moves it before. Holds the fader's version, so that any move withdraws it.
  let openingFor = null
  const faderWillOpen = () => openingFor === faderVersion

  function openToFirstSound(deck) {
    if (!faderWillOpen() || !deck.audible() || deck.cueState) return
    openingFor = null
    if (shut(deck)) setCrossfader(sideOf(deck.id))
  }

  function startOnFloor(deck) {
    deck.takenOut = false
    takeFloor(deck.id)
    if (state.hint?.deck === deck.id) state.hint = null
    state.postponeMs = 0
    emit("deckStarted", {deck: deck.id, trackId: deck.trackId})
    openToFirstSound(deck)
  }

  let autoCueTimer
  const mediaEvents = new AbortController()

  function watchOutgoing(deck) {
    const listen = (event, fn) => deck.el.addEventListener(event, fn, {signal: mediaEvents.signal})
    deck.recordProgress = () => {
      maybeFire(deck)
      if (deck.id === state.activeDeck) show.tick()
    }
    listen("playing", () => { if (roomAvailable) programMeter?.start() })
    listen("timeupdate", () => { if (!deck.entry) deck.recordProgress() })
    listen("ratechange", () => { if (!deck.entry) maybeFire(deck) })
    // A deck going silent is the moment a queued hint can claim it. Event-driven
    // on purpose: rAF loops don't run in background tabs, and re-arming the next
    // track must not depend on the page being visible.
    deck.recordStopped = () => {
      if (!deck.entry && deck.el.paused) show.cancel(deck)
      if (!sessionDeck()) programMeter?.stop()
      // At its end a file pauses first, and the next record takes this deck before "ended".
      if (state.autoOn && deck.ended() && !deck.loop.on) openOnAir(deck)
      if (!deckBusy(deck.id)) emit("deckFreed", {deck: deck.id})
      // The next record waited for this deck and no longer wants it: the queue is asked instead.
      if (state.waitingForNext && !state.hint) {
        state.waitingForNext = false
        stopAtEnd(decks[state.activeDeck], decks[state.activeDeck].trackId)
      }
    }
    listen("pause", deck.recordStopped)
    // It had been given up as over (stopAtEnd). It will end again, and what follows it must happen.
    // One that already handed the floor over has nothing left to decide.
    deck.recordReturned = () => {
      if (deck.id !== state.activeDeck) return
      deck.wantsPlayback = true
      state.firedForTrack = null
    }
    // A rejected play() may leave paused=true throughout. No pause event will free the queues.
    deck.playRefused = () => {
      deck.pause()
      const other = decks[otherId(deck.id)]
      if (state.activeDeck === deck.id && other.audible() && !other.cueState) {
        // In an overlap the fade that got here still means to stop the other record.
        const fading = ownsOutgoing(other, state.transitionToken) && !state.rescue.done
        if (!fading || !undoTransition(state.faderVersion !== faderVersion && !shut(other), {keepVoice: true}).ok) returnFloor(other)
      }
      emit("playRefused", {deck: deck.id})
      deck.recordStopped()
    }
    deck.recordEnded = () => {
      if (deck === earlyReceiver) passage.arrive()
      // Another record already has the floor: this late report only frees the deck.
      if (!deck.wantsPlayback && deck.id !== state.activeDeck) return releaseDeck(deck)
      if (!deck.wantsPlayback) return
      if (deck.loop.on) {
        const wrapped = wrapLoop(deck)
        if (wrapped && !deck.entry && deck.el.paused) deck.play()
        return wrapped
      }
      if (deck.cueState) return
      // The muted backup may have paused first, while the recording still sounded.
      if (deck.id !== state.activeDeck) {
        // A drop back to it cannot land any more: the record on air goes on.
        if (state.pendingEntry === deck.id) state.cancelEntry?.()
        if (state.autoOn) openOnAir(deck)
        return releaseDeck(deck)
      }
      if (state.breatherGap) return state.breatherGap.beginGap()
      handleEnded(deck)
    }
    listen("ended", () => {
      if (deck.ended()) deck.recordEnded()
      if (!sessionDeck()) programMeter?.stop()
    })
    listen("seeking", () => {
      if (!deck.entry) {
        show.cancel(deck)
        passage.seek(deck, deck.positionMs())
      }
    })
    listen("waiting", () => {
      if (deck.entry) return
      show.cancel(deck)
      // The server went away before the rest of the file arrived. The decoded copy has all of it.
      if (!deck.el.seeking && state.pendingEntry !== deck.id) deck.takeCachedRecord({rate: deck.playbackRate, vinyl: deck.vinylMode})
    })
    listen("canplay", () => retryReadyHint(deck))
    listen("durationchange", () => {
      emit("durationChanged", {deck: deck.id})
      const beats = deck.loop.beats ?? deck.loop.resizedBeats
      if (deck.loop.on && beats && !loopFits(deck, deck.loop.endMs)) {
        clearLoop(deck)
        emit("loopTooLong", {deck: deck.id, beats})
      }
    })
    deck.recordError = () => {
      // A failed backup cannot skip a recording that is still on either bus.
      if (deck.trackId == null || deck.entry) return
      // A record that never got to sound has no head to go on from: its entry is refused.
      const copy = deck.wantsPlayback && !deck.playPending && !deck.stopBrake &&
        state.pendingEntry !== deck.id && getDeckAudio(deck.trackId)
      if (copy && deck.el.currentTime < copy.duration - 0.05) {
        try {
          deck.playDecoded(copy, deck.el.currentTime, {rate: deck.baseRate, vinyl: deck.vinylMode})
          return
        } catch { /* the device refused the voice: this is a real failure */ }
      }
      // A landed receiver failed during the overlap. Revoke the old fade and
      // release before reporting the rewind: the callback can reload this deck.
      const outgoing = decks[otherId(deck.id)]
      if (roomAvailable && state.activeDeck === deck.id && (deck.wantsPlayback || deckHeld(deck.id)) && !deck.playPending &&
          !state.cancelEntry && !state.breatherGap && !deckHeld(outgoing.id) &&
          ownsOutgoing(outgoing, state.transitionToken) && !state.rescue.done && outgoing.audible() && !yields(outgoing)) {
        passage.fail()
        // The hand's fader stays only where the record coming back can be heard.
        undoTransition(state.faderVersion !== faderVersion && !shut(outgoing), {failedTrackId: deck.trackId, keepVoice: true})
        return
      }
      // Capture transport intent before pause() clears it. A media failure on
      // a manually paused source must not command playback of the other deck.
      const trackId = deck.trackId
      state.cancelEntry?.()
      passage.fail()
      // A manual PLAY claimed the floor before the first frame. Return it before deckError can
      // make the server load a replacement over the record that is still playing.
      const other = decks[otherId(deck.id)]
      const opening = deck.playPending || deck.startingPlatter === deck.playToken
      // In a hand mix the old record may still run behind the fader. It is what the room has left,
      // and a replacement cannot load over it.
      const behind = roomAvailable && (deck.wantsPlayback || deckHeld(deck.id)) && shut(other)
      if ((opening || behind) && state.activeDeck === deck.id && other.audible() && !other.cueState && !yields(other)) returnFloor(other)
      openOnAir(deck)
      const wasPlaying = state.activeDeck === deck.id && Boolean(deck.wantsPlayback || sessionDeck() === deck.id)
      if (wasPlaying && yields(other)) other.pause()
      deck.pause()
      emit("deckError", {deck: deck.id, trackId, wasPlaying})
    }
    listen("error", deck.recordError)
  }

  function retryReadyHint(deck) {
    if (state.hint?.deck !== deck.id || !hintFireable(state.hint)) return
    const rest = state.breatherGap?.rest
    if (rest?.overdue) rest.end()
    else if (state.waitingForNext) handleEnded(decks[state.activeDeck])
  }

  // A record left running where nobody hears it holds the deck the next one needs. It gives the
  // deck up only when that one is waiting: with nothing to follow, the DJ may still open it.
  function nextWaitsFor(deck) {
    const {trackId} = decks[otherId(deck.id)]
    return state.hintWaiting?.source_track_id === trackId && deck.audible() && !deckHeld(deck.id)
  }
  const yields = deck => muted(deck) && nextWaitsFor(deck)

  // Nothing follows the record. It gives up the floor: Auto or a loop turned on in the silence
  // must not find it still wanting to play.
  function stopAtEnd(deck, trackId) {
    deck.wantsPlayback = false
    boundaryOnce(trackId, () => emit("trackEnded", {trackId}))
  }

  function handleEnded(deck, trackId = deck.trackId, heldPassage = null) {
    if (state.cancelEntry) return // the receiving play owns this boundary until it settles
    const saved = passage.current()
    if (!roomAvailable) {
      if (saved?.pair.from === deck.id) passage.sourceEnded()
      roomEnd = {deck, trackId, saved}
      return
    }
    // An entry close to EOF can end before the outgoing cut envelope.
    state.rescue?.finishCut?.()
    state.postponeMs = 0
    if (saved?.pair.from === deck.id) {
      // The held take already expired in the missing room and stays available for review.
      if (saved !== heldPassage) passage.sourceEnded()
      // The DJ had confirmed this change of record: if the take fell through, Auto makes it.
      if (saved === heldPassage || !saved.wanted || !state.autoOn || !state.hint) {
        stopAtEnd(deck, trackId)
        return
      }
    }
    const hint = state.hint
    const other = decks[otherId(deck.id)]
    // The song is over: Auto goes on to the next one, not back to one nobody hears. One that a
    // passage was still taking out does come back.
    const leaving = ownsOutgoing(other, state.transitionToken) && !state.rescue.done
    if (state.autoOn && (muted(other) || (shut(other) && !leaving)) && nextWaitsFor(other)) {
      state.waitingForNext = true // its deck is asked for again as soon as it is free
      other.pause()
      return
    }
    if (state.autoOn && hint) {
      const breather = hint.transition?.breather
      const naturalGap = hint.transition?.finish_at_end && hint.transition.ending_gap_ms > 0
      if (!breather && !naturalGap && !hintFireable(hint)) {
        state.waitingForNext = true
        return
      }
      state.waitingForNext = false
      boundaryOnce(deck.trackId, () => {
        const planned = hint.transition?.type
        if (!breather && planned && planned !== "cut") emit("planDowngraded", {planned})
        const transition = breather || naturalGap ? hint.transition : {type: "cut", to_ms: hintPosition(hint)}
        fireTransition(deck, decks[hint.deck], transition, "auto", "ended")
      })
    } else if (((other.audible() && other.wantsPlayback) || other.playPending || platterWillResume(other)) && !other.cueState) {
      // The record that was coming in ran out first: the one going out keeps the floor,
      // so its scheduled fade and pause must not run.
      if (leaving) {
        const keepFader = state.faderVersion !== faderVersion && !shut(other)
        restoreOutgoing(other, deck, keepFader ? returnPosition() : sideOf(other.id), false)
      }
      takeFloor(other.id)
      emit("deckStarted", {deck: other.id, trackId: other.trackId})
      // A record the DJ took out stays out, even with nothing else to play.
      if (state.autoOn && !other.takenOut && !muted(other)) openOnAir(deck)
      deck.wantsPlayback = false // the media element may still report the end its decoded copy reached
    } else {
      stopAtEnd(deck, trackId)
    }
  }

  function sessionDeck() {
    const id = state.activeDeck
    if (!id) return null
    const deck = decks[id]
    if (deck.audible() || deck.playPending || restartingLoop(deck) || platterWillResume(deck) || state.pendingEntry === id || state.cancelEntry || state.breatherGap || roomEnd || state.waitingForNext ||
        (deck.el.ended && deck.wantsPlayback && (!roomAvailable || (state.autoOn && state.hint)))) return id
    return audibleDeckId()
  }

  // A hint deck can only RECEIVE a transition when its media is actually
  // playable — firing into a still-buffering or errored deck is dead air.
  function hintFireable(hint) {
    if (!hint) return false
    const target = decks[hint.deck]
    return !deckHeld(target.id) && target.trackId != null && target.ready() && !target.el.error
  }

  function maybeFire(deck) {
    if (deck.id === state.activeDeck) clearTimeout(autoCueTimer)
    if (passage.current()?.pair.from === deck.id) return passage.check()
    const hint = autoHint(deck)
    if (!roomAvailable || !state.autoOn || !hint || deck.id !== state.activeDeck) return
    if (deck.seeking()) return
    // pause() and scrubbing both fire 'timeupdate' — a jog-held (or otherwise
    // silent) deck must never be the source of an automatic transition. Nor may
    // AUTO fire while a scratch is in the DJ's hands (it steers the crossfader).
    if (!deck.audible() || deck.cueState || jog[deck.id].held || autoScratch.a || autoScratch.b) return
    if (!hint.transition || deck.waitForTrackEnd) return
    if (!hintFireable(hint)) return // waits; the ended fallback still covers it

    const {ms: fromMs, padded} = exitOf(hint.transition, deck)
    // A natural cut needs a verified long suffix; ordinary endings still belong to EOF.
    if (hint.transition.finish_at_end && fromMs >= deck.duration * 1000) return
    const pos = deck.positionMs()
    if (deck._seekGuard) {
      if (pos >= fromMs) return // landed at/past the point: re-enter or let `ended` cut
      deck._seekGuard = false
    }
    // Inside the window only: toggling AUTO on far past the mark must not slam
    // an instant transition — the ended fallback covers the overshoot.
    if (deck.loop.on || (!padded && !hint.transition.finish_at_end && pos > fromMs + RAMP.autoFireSlackMs)) return
    if (pos < fromMs) {
      // Media progress events are coarse. Wake at the marked beat, then check
      // the playing head again because buffering can stop the record mid-phrase.
      const cueClock = deck.cueClock(fromMs / 1000)
      const wait = cueClock == null ? (fromMs - pos) / deck.playbackRate : (cueClock - ctx.currentTime) * 1000
      if (wait <= 1000) {
        autoCueTimer = setTimeout(() => {
          if (deck.positionMs() > pos) maybeFire(deck)
        }, Math.max(1, Math.ceil(wait)))
      }
      return
    }

    boundaryOnce(deck.trackId, () => fireTransition(
      deck, decks[hint.deck], hint.transition, "auto", "window", hint.set_id, padded
    ))
  }

  // What the timing rules may know of a deck right now.
  function timingOf(deck) {
    return {
      durationS: deck.duration,
      positionMs: deck.positionMs(),
      rate: deck.playbackRate,
      looping: deck.loop.on,
      ending: getRecordedEnding(deck.trackId),
      program: programDeck() === deck.id,
      ringing: deck.echoSend.gain.value >= 0.0001 || deck.echoTailUntil > ctx.currentTime,
      effects: ONE_CLICK_FX.some(kind => deck.fx.state(kind) === "on"),
      dry: dryForBlend(deck),
      waiting: state.hint?.deck === deck.id && hintFireable(state.hint) && !deck._cued && !deck.audible(),
    }
  }

  const receiving = () => state.hint && timingOf(decks[state.hint.deck])

  // The armed hint as AUTO would play it from this deck now.
  function autoHint(deck) {
    const hint = state.hint
    if (!hint?.transition?.blend_tail || deck.id !== state.activeDeck) return hint
    const transition = autoTransition(hint.transition, timingOf(deck), receiving(), state.postponeMs)
    return transition === hint.transition ? hint : {...hint, transition}
  }

  const exitOf = (transition, deck) => passageExit(transition, timingOf(deck), receiving(), state.postponeMs)
  const firePoint = (transition, deck) => exitOf(transition, deck).ms

  // ── transitions ──────────────────────────────────────────────────────────────

  const TRANSITIONS = () => ({
    cut,
    fade,
    crossfade,
    echo,
    filter,
    bass_swap: bassSwap,
    brake,
    lowpass,
    scratch_cut: scratchDrop,
    spinback: scratchDrop,
    chirp: scratchDrop,
    transform: scratchDrop,
    scribble: scratchDrop,
  })

  function fireTransition(from, to, transition, mode, origin, setId, paddedEnd = false) {
    const gesture = show.cancel()
    const token = interruptTransition()
    const type = transition["type"] || "cut"
    const breather = transition["breather"] === true
    const run = TRANSITIONS()[type] || cut
    const delayed = !breather && (run === brake || run === scratchDrop)
    if (from.loop.on && !delayed) clearLoop(from)
    state.faderVersion = faderVersion
    state.rescue = {deck: from.id, load: from.loadToken}
    state.lastFireAt = performance.now()
    // A transition owns both decks and the crossfader now — abandon any scratch
    // in progress WITHOUT restoring the fader (the transition steers it).
    resetScratch(from.id, false)
    resetScratch(to.id, false)
    // null → the incoming deck starts wherever it is cued (manual fire); armed
    // hints resolved their to_ms into the pending seek at load time.
    // A record left at its end starts over, as it does with PLAY.
    const over = to.ended()
    if (over) to._cued = false
    const toMs = transition["to_ms"] ?? (over ? 0 : null)

    const event = {
      fromTrackId: from.trackId,
      fromTitle: from.title,
      toTrackId: to.trackId,
      setId,
      type,
      deck: to.id,
      mode,
      // Who pulled the trigger (window|ended|hint|palette) and where the
      // outgoing deck REALLY was — the server learns fire points from these.
      origin,
      postponed: state.postponeMs > 0,
      atMs: Math.round(from.positionMs()),
    }

    // A transition interrupted by this one must not keep steering either deck:
    // kill every scheduled ramp NOW (invariant 2 — a pending ramp-to-zero on
    // the deck going back on air is the dead-air bug from the party).
    settleTransitionParams(from)
    settleTransitionParams(to)
    // After the settle: an effect's release back to rest is a scheduled ramp too, and
    // the settle would pin the outgoing dry or filter where the effect held it. The Show's
    // was scheduled before it, so it goes again.
    gesture?.release(ctx.currentTime)
    const releasedDry = from.fx.holds("dry") || gesture?.event.kind === "beat_tuck"
    from.fx.reset({ring: breather})
    to.fx.reset()
    neutralizeIncoming(to, type)
    // The incoming chain was just washed neutral — tell the UI so the FX
    // sliders don't lie over transparent audio.
    emit("fxReset", {deck: to.id})

    const naturalGap = origin === "ended" && transition.finish_at_end && transition.ending_gap_ms > 0
    if (breather || naturalGap) {
      breatherOut(from, to, transition, event, token, naturalGap, paddedEnd, releasedDry)
      return
    }
    const wasPlaying = to.audible()
    const entryMs = to._cued || wasPlaying || toMs == null ? to.platterTime() * 1000 : toMs
    state.pendingEntry = to.id
    if (run === cut) return receiveEntry(from, to, toMs, cue => cut(from, to, cue, event))

    const suggested = mode === "auto" && !to._cued && toMs != null &&
      transition.enabled === true && typeof transition.reason === "string"
    const audio = delayed && !wasPlaying ? getDeckAudio(to.trackId) : null
    const fallback = (cue, reason = "dropUnavailable") => {
      if (from.loop.on) clearLoop(from)
      // The drop would have opened this level on its landing. A cut never does, and an
      // interrupted transition may have left the record halfway in, or still shut.
      to.controls.level = 1
      to.settleParam(to.gain.gain)
      to.gain.gain.linearRampToValueAtTime(1, ctx.currentTime + 0.2)
      cut(from, to, cue, {...event, type: "cut"})
      emit(reason)
    }
    if (delayed && ((!wasPlaying && (!audio || entryMs >= audio.duration * 1000)) ||
                    (run === scratchDrop && !scratchReady(from.id)))) {
      return receiveEntry(from, to, toMs, fallback)
    }
    if (delayed && !wasPlaying) to.primeDrop(to.clampPosition(entryMs / 1000))
    receiveEntry(from, to, toMs, cue => {
      if (delayed && from.ended()) return fallback(cue)
      let pulse = null
      if (run === scratchDrop) {
        pulse = scratchPulse(getScratchPcm(from.trackId), sr, from.platterTime(), from.bpm)
        if (!pulse && mode === "auto") return fallback(cue, "scratchPulseUnavailable")
        // In-phase repeats add send / (1 - feedback) to the dry stroke.
        const echo = SCRATCH_DROPS[type].echoTail ? RAMP.dropEchoSend / (1 - from.feedback.gain.value) : 0
        if (!scratchArm(from.id, {level: 1 / (1 + echo)})) return fallback(cue)
        from.useMedia()
      }
      if (delayed && from.loop.on) clearLoop(from)
      if (run === bassSwap || run === crossfade) syncTempo(to, from)
      if (!delayed) playCachedCue(to, cue)
      const effectStart = ctx.currentTime
      const land = (overlap, change) => handoff(from, to, {...event, atMs: from.positionMs()}, overlap, change)
      // A revoked drop can also give back TWO already-playing decks. In
      // that case keep their blend instead of finishing it on the spot.
      const position = wasPlaying ? xfade.pos : returnPosition()
      const {level} = to.controls
      let receiver, landing
      if (delayed) {
        state.pendingEntry = to.id
        state.cancelEntry = (resume = true) => {
          state.cancelEntry = null
          receiver?.discard()
          if (landing != null) {
            if (receiver) to.mediaGain.gain.cancelScheduledValues(landing)
            xfade.a.gain.cancelScheduledValues(landing)
            xfade.b.gain.cancelScheduledValues(landing)
            to.gain.gain.cancelScheduledValues(landing)
          }
          if (resume) {
            const onAir = state.activeDeck
            restoreOutgoing(from, to, position, wasPlaying)
            // A blend before this drop had already given the floor to the other record.
            if (onAir !== from.id) {
              if (from.el.error) takeFloor(onAir)
              else emit("transitionCancelled", {trackId: from.trackId, deck: from.id})
            }
          } else if (!wasPlaying) to.pause()
        }
      }
      // Start the first sample and open its faders on the same clock as the
      // final scratch. The main thread only publishes the handoff afterwards.
      const queueDrop = (when, tail) => {
        try {
          receiver = audio && to.preparePassageAudio(audio, cue)
          receiver?.schedule(when, cue)
        } catch {
          receiver?.discard()
          // The native receiver already accepted PLAY behind its muted bus.
          // Give it the cue and the bus back if allocating its PCM voice failed.
          if (audio) {
            to.el.currentTime = cue
            to.dropCue = null
            to.mediaGain.gain.setValueAtTime(1, ctx.currentTime)
          }
          state.cancelEntry = null
          state.pendingEntry = null
          fallback(cue)
          return false
        }
        landing = when
        for (const deck of [from, to]) {
          xfade[deck.id].gain.setValueAtTime(deck === from ? 1 : 0, when)
          xfade[deck.id].gain.linearRampToValueAtTime(deck === to ? 1 : 0, when + tail)
        }
        to.gain.gain.setValueAtTime(wasPlaying ? to.controls.level : 0, when)
        to.gain.gain.linearRampToValueAtTime(1, when + .03)
        return true
      }
      const drop = tail => {
        if (!state.cancelEntry) return // it landed when the DJ stopped the old record
        state.cancelEntry = state.landDrop = null
        state.pendingEntry = null
        if (landing != null) {
          if (to.controls.level === level) to.controls.level = 1 // a level the DJ moved meanwhile stays
          if (receiver) {
            receiver.commit()
            to.dropCue = null
            to.followRecording()
          }
          xfade.rampEnd = landing + tail
          animateXfadePos(sideOf(to.id), Math.max(.001, xfade.rampEnd - ctx.currentTime))
        } else {
          if (audio) to.playDecoded(audio, cue)
          setXfadeTo(sideOf(to.id), tail)
        }
        const span = audio && ownsOutgoing(from, token) ? (landing ?? ctx.currentTime) - effectStart + tail : null
        land(span, effectStart)
      }
      if (delayed && wasPlaying) state.landDrop = drop
      const autoHint = mode === "auto" ? state.hint : null
      state.fireScale = fittingScale(from, autoHint, entryMs, autoHint && run === crossfade ? to : null)
      if (state.fireScale < 0.95) emit("transitionSqueezed", {type, factor: state.fireScale})
      const overlap = run(from, to, {token, type, wasPlaying, drop, queueDrop, pulse, suggested, releasedDry})
      state.fireScale = 1
      if (!delayed) land(overlap)
    })
  }

  function ownsOutgoing(deck, token) {
    const outgoing = state.rescue
    return token === state.transitionToken && outgoing?.deck === deck.id && outgoing.load === deck.loadToken
  }

  // A transition steers both decks from its fire until the outgoing one stops: its
  // ramps own the filters, and the booth's Auto waits (snapshot().transitioning).
  function transitioning() {
    const rescue = state.rescue, out = rescue && decks[rescue.deck]
    return Boolean(state.pendingEntry || state.breatherGap ||
      (out && !rescue.done && out.loadToken === rescue.load && out.audible()))
  }

  function finishOutgoing(deck, token) {
    if (!ownsOutgoing(deck, token) || state.rescue.done) return
    if (handKeepsOutgoing() && undoTransition(true).ok) return
    state.rescue.done = true
    if (deck.cueState === "preview") {
      // The old effect can end, but CUE now owns playback and pitch.
      deck.stopBrake?.()
      settleTransitionParams(deck)
      neutralizeIncoming(deck, "cut")
    } else {
      deck.pause()
      resetChain(deck)
    }
  }

  function handoff(from, to, event, overlap, change = ctx.currentTime) {
    from.waitForTrackEnd = false
    // A live seek belongs to the outgoing play, not a new lap on the same platter.
    // A later hand edit on the idle deck still takes precedence over revised hints.
    from._cued = false
    takeFloor(to.id)
    state.hint = null
    state.postponeMs = 0
    from._seekGuard = false
    to._seekGuard = false
    if (overlap != null && programMeter && roomAvailable) {
      const kind = event.type === "crossfade" ? "blend" : event.type
      const names = {from: from.title, fromDeck: from.id, into: to.title, toDeck: to.id}
      programMeter.read(kind, overlap, from.bpm * from.playbackRate,
        data => emit("programScore", {data, kind, mode: event.mode, names}), change)
    }
    emit("transitionStarted", {...event, toTrackId: to.trackId, toTitle: to.title})
  }

  function fittingScale(from, hint, toMs, blendReceiver) {
    return fitScale({
      runwayS: from.duration && from.trackId != null ? from.duration - from.positionMs() / 1000 : null,
      introS: introWindowS(hint?.track, toMs),
      lengthS: REF_LEN_S * state.transitionScale,
      ...(blendReceiver ? {outRate: from.playbackRate, inRate: blendReceiver.playbackRate} : {}),
    })
  }

  function settleTransitionParams(deck) {
    deck.settleParam(deck.gain.gain)
    deck.settleParam(deck.dry.gain)
    deck.settleParam(deck.echoSend.gain)
    deck.settleParam(deck.hpf.frequency)
    deck.settleParam(deck.lpf.frequency)
    deck.settleParam(deck.bass.gain)
    // The echo blooms the feedback — freeze it too, or an interrupted echo
    // keeps ramping toward 0.82 and the next echo would start hot.
    deck.settleParam(deck.feedback.gain)
  }

  // The deck going on air must not inherit FX from an interrupted transition
  // (dry at zero, echo send open, filter swept). Short ramps, never jumps —
  // it may already be audible. Params the incoming transition owns are left
  // for it to set.
  function neutralizeIncoming(to, type) {
    to.controls.filter = to.controls.tone = 0
    if (["cut", "crossfade", "brake"].includes(type)) to.controls.level = 1
    const now = ctx.currentTime
    to.dry.gain.linearRampToValueAtTime(1, now + 0.3)
    to.clearEcho(0.3)
    to.feedback.gain.linearRampToValueAtTime(ECHO_FEEDBACK, now + 0.3)
    to.hpf.frequency.linearRampToValueAtTime(10, now + 0.2)
    to.lpf.frequency.linearRampToValueAtTime(20_000, now + 0.2)
    if (type !== "bass_swap") to.bass.gain.linearRampToValueAtTime(0, now + 0.3)
    to.toneTrim.gain.exponentialRampToValueAtTime(1, now + 0.3)
    to.toneBass.gain.linearRampToValueAtTime(0, now + 0.3)
    to.toneTreble.gain.linearRampToValueAtTime(0, now + 0.3)
    if (type === "cut" || type === "crossfade" || type === "brake") {
      to.gain.gain.linearRampToValueAtTime(1, now + 0.2)
    }
  }

  function riseIncoming(to, riseEndS, wasPlaying = to.audible()) {
    to.controls.level = 1
    const now = ctx.currentTime
    if (!wasPlaying) to.gain.gain.setValueAtTime(0, now)
    to.gain.gain.linearRampToValueAtTime(1, now + riseEndS)
  }

  function playCachedCue(to, cue, softenStart) {
    const audio = cue == null ? null : getDeckAudio(to.trackId)
    if (!audio || cue >= audio.duration) return false
    try {
      to.playDecoded(audio, cue, undefined, softenStart)
      return true
    } catch {
      // The receiver already accepted play(); keep its media path if PCM allocation fails.
      return false
    }
  }

  // A failed file never reaches canplay: only its decoded copy can play. At the end it starts
  // over, as a native record would (whole booth 7243).
  function playCopy(deck) {
    if (!playCachedCue(deck, deck.ended() ? 0 : deck.platterTime())) return false
    deck.followRecording()
    return true
  }

  // X brings the record back as PLAY does: from its decoded copy when it stopped on it, or when
  // the file broke or is not buffered, as WebKit leaves a paused one.
  function replay(deck) {
    const file = deck.ready() && !deck.el.error && !deck.resumeFromRecording
    if (deck.entry || file || !playCopy(deck)) deck.play()
  }

  function resumePlatter(deck, fromRecording, {atMs = null, softenStart = false} = {}) {
    const head = atMs == null ? deck.platterTime() : deck.clampPosition(atMs / 1000)
    if (fromRecording && playCachedCue(deck, head, softenStart)) deck.followRecording()
    else {
      // Even a ready element can fail before play() resolves. A new token revokes this start.
      deck.play(atMs, () => {
        if (deck.startingPlatter === token) deck.startingPlatter = null
        openToFirstSound(deck)
      })
      const token = deck.playToken
      deck.startingPlatter = token
    }
    openToFirstSound(deck)
  }

  // A native MP3 seek can report the requested position while playing a different frame.
  // Keep a positioned start silent until the waveform decoder supplies the same stereo record.
  function startPlatter(deck, atMs = null, {autoplay = false} = {}) {
    const cue = atMs ?? deck._pendingSeekMs ?? (deck._cued ? deck.platterTime() * 1000 : 0)
    if (!(cue > 0)) {
      // On manual PLAY or CUE from zero, WebKit can advance the media clock before its
      // first samples arrive. Use the loaded waveform without waiting for a decode.
      const fromTop = !autoplay && (atMs === 0 || deck.platterTime() === 0)
      return resumePlatter(deck, deck.resumeFromRecording || fromTop, {atMs})
    }
    if (getDeckAudio(deck.trackId) || typeof ctx.decodeAudioData !== "function") {
      return resumePlatter(deck, true, {atMs})
    }

    deck._pendingSeekMs = cue
    deck.wantsPlayback = true
    deck.playPending = true
    const load = deck.loadToken, play = ++deck.playToken
    const start = decoded => {
      if (deck.loadToken !== load || deck.playToken !== play) return
      // A hand move during preparation owns the latest cue. A pause or new load revokes PLAY.
      resumePlatter(deck, decoded, {atMs: deck.platterTime() * 1000})
    }
    loadPeaks(deck.trackId, deck.el.src, ctx).then(() => start(true), () => start(false))
  }

  function cut(from, to, cue, event) {
    const decoded = playCachedCue(to, cue)
    const overlap = decoded || cue == null ? CUT_OVERLAP_S : RAMP.nativeCutS
    const token = state.transitionToken, outgoingPlay = from.playToken
    const finish = () => {
      if (!ownsOutgoing(from, token)) return
      state.rescue.done = true
      if (from.playToken === outgoingPlay && !from.cueState) from.pause()
    }
    setXfadeTo(sideOf(to.id), overlap, CUT_OVERLAP_S)
    state.rescue.finishCut = finish
    after(overlap, finish)
    handoff(from, to, {...event, atMs: from.positionMs()}, event.type === "cut" ? overlap : null)
  }

  // The fire paints the next record's level at the top, where it goes only once it starts.
  // When it does not start, its face goes back to the level PLAY will sound at.
  function repaintUnheard(id) {
    emit("mixApplied", {deck: id, mix: deckMix(id)})
  }

  function receiveEntry(from, to, toMs, started) {
    const inGap = Boolean(activeBreatherGap())
    const ready = cue => {
      state.cancelEntry = null
      state.pendingEntry = null
      state.lastFireAt = performance.now()
      started(cue)
    }
    if (to.audible()) return ready(null)

    // canplay and paused=false can both precede the first audible frame.
    // Keep the current record and its set pointer while the receiver starts.
    const cancel = () => {
      state.cancelEntry = null
      state.pendingEntry = null
      if (!inGap) {
        state.rescue = null
        state.firedForTrack = null
        state.waitingForNext = from.ended() && state.autoOn && state.hint != null
        from._seekGuard = true
        repaintUnheard(to.id)
      }
      if (to.playToken === playToken) to.pause()
    }
    state.cancelEntry = cancel
    const requested = to._cued ? null : toMs
    const cue = to.clampPosition(requested == null ? to.platterTime() : requested / 1000)
    to.play(requested, () => {
      if (state.cancelEntry !== cancel) return
      if (to.playToken !== playToken || to.el.paused || to.el.ended || to.el.error || deckHeld(from.id)) return cancel()
      to._cued = false
      ready(cue)
    }, () => {
      if (state.cancelEntry !== cancel) return
      cancel()
      emit("entryRefused", {deck: to.id})
      if (!inGap && from.ended()) {
        state.waitingForNext = false
        state.hint = null
        boundaryOnce(from.trackId, () => emit("trackEnded", {trackId: from.trackId}))
      }
    })
    const playToken = to.playToken
  }

  function fade(from, to, {token, wasPlaying, suggested}) {
    const now = ctx.currentTime
    const outS = dur(RAMP.fadeOutS)
    // For a fresh automatic blend the crossfader alone releases A. B
    // opens progressively through both gains and is full when A leaves.
    const shared = suggested && !wasPlaying
    if (!shared) from.gain.gain.linearRampToValueAtTime(0, now + outS)

    const until = shared ? outS : outS + dur(RAMP.fadeInS)
    riseIncoming(to, until, wasPlaying)
    setXfadeTo(sideOf(to.id), outS)

    after(outS + 0.1, () => finishOutgoing(from, token))
    return until
  }

  function crossfade(from, to, {token}) {
    const xfS = dur(RAMP.crossfadeS)
    setXfadeTo(sideOf(to.id), xfS)

    after(xfS + 0.2, () => {
      if (!ownsOutgoing(from, token) || from.cueState === "preview") return
      if (handKeepsOutgoing() && undoTransition(true).ok) return
      from.pause()
    })
    return xfS
  }

  // Echo-out, reworked to BREATHE. Timeline (all scaled by the length knob):
  //   1. the delay opens on a QUARTER note — spacious/dub, not a fast ping;
  //   2. the feedback BLOOMS (0.55→0.82) so the repeats sustain into a wash;
  //   3. the outgoing dry holds a beat, then DISSOLVES into that wash;
  //   4. the incoming stays silent, then EMERGES from under the tail (delayed
  //      rise) — the space between old-gone and new-arriving is what makes it
  //      feel fluid instead of a quick crossfade;
  //   5. the tail rings out as the feedback eases back down.
  function echo(from, to, {token, wasPlaying, releasedDry}) {
    const now = ctx.currentTime
    const bpm = from.bpm ? from.bpm * from.playbackRate : null
    const beatS = bpm ? 60 / bpm : 0.5
    const delayS = Math.min(beatS, 1.2) // quarter note
    const tailS = dur(bpm ? beatS * RAMP.echoTailBeats : RAMP.echoFallbackTailS)

    const wetUp = dur(RAMP.echoWetUpS)
    const dryStart = dur(0.6)
    const dryDown = dur(RAMP.echoDryDownS)
    const inStart = dur(RAMP.echoInS + 0.4) // the new track waits under the wash
    const inRise = dur(3.0)
    const total = Math.max(dryStart + dryDown, inStart + inRise, wetUp + tailS)

    // Glide, don't step: an instant delayTime change while the feedback loop
    // holds energy clicks/warbles on air.
    from.delay.delayTime.setTargetAtTime(delayS, now, 0.03)

    // Wet swells; feedback blooms then eases back so the tail rings out.
    from.echoSend.gain.linearRampToValueAtTime(RAMP.echoWetLevel, now + wetUp)
    from.settleParam(from.feedback.gain)
    from.feedback.gain.linearRampToValueAtTime(0.82, now + wetUp + dur(0.8))
    from.feedback.gain.linearRampToValueAtTime(0.35, now + total)

    // Dry holds a beat (last phrase gets thrown), then dissolves.
    // A dry an effect gave back at the fire is still easing to unity: hold that, not its start.
    from.dry.gain.setValueAtTime(releasedDry ? 1 : from.dry.gain.value, now + dryStart)
    from.dry.gain.linearRampToValueAtTime(0, now + dryStart + dryDown)

    // Incoming: silent until inStart, then rises out of the tail.
    to.controls.level = 1
    if (!wasPlaying) {
      to.gain.gain.setValueAtTime(0, now)
      to.gain.gain.setValueAtTime(0, now + inStart)
    }
    to.gain.gain.linearRampToValueAtTime(1, now + inStart + inRise)

    // The crossfader follows the emergence — the wash stays on the outgoing
    // side until the new track has surfaced.
    setXfadeTo(sideOf(to.id), inStart + inRise * 0.8)

    const wetDown = dur(0.6), release = dur(0.7)
    after(total, () => {
      if (!ownsOutgoing(from, token)) return
      const end = ctx.currentTime
      from.settleGain(from.echoSend)
      from.echoSend.gain.linearRampToValueAtTime(0, end + wetDown)
      after(release, () => finishOutgoing(from, token))
    })

    const turnOff = () => {
      clearTimeout(lightTimer)
      from.stopEcho = null
      emit("echoState", {deck: from.id, on: false})
    }
    const lightTimer = after(total + release, turnOff)
    from.stopEcho = turnOff
    emit("echoState", {deck: from.id, on: true, delayMs: Math.round(delayS * 1000)})
    return total + release
  }

  // High-pass sweep: the outgoing track loses its body, thins into air while the
  // next one comes up underneath — the "filtro" every controller has.
  function filter(from, to, {token, wasPlaying}) {
    const now = ctx.currentTime
    const s = dur(RAMP.filterS)
    from.hpf.frequency.setValueAtTime(Math.max(from.hpf.frequency.value, 20), now)
    from.hpf.frequency.exponentialRampToValueAtTime(RAMP.filterTopHz, now + s)
    from.gain.gain.setValueAtTime(from.gain.gain.value, now + s - dur(0.6))
    from.gain.gain.linearRampToValueAtTime(0, now + s)

    riseIncoming(to, s * 0.5, wasPlaying)
    setXfadeTo(sideOf(to.id), s * 0.8)

    after(s + 0.2, () => finishOutgoing(from, token))
    return s + 0.2
  }

  // "Afunda": the mirror of the filter sweep — the outgoing track loses its
  // highs and sinks underwater while the next one surfaces on top.
  function lowpass(from, to, {token, wasPlaying}) {
    const now = ctx.currentTime
    const s = dur(RAMP.lowpassS)
    from.lpf.frequency.setValueAtTime(Math.min(from.lpf.frequency.value, 20_000), now)
    from.lpf.frequency.exponentialRampToValueAtTime(RAMP.lowpassFloorHz, now + s)
    from.gain.gain.setValueAtTime(from.gain.gain.value, now + s - dur(0.6))
    from.gain.gain.linearRampToValueAtTime(0, now + s)

    riseIncoming(to, s * 0.5, wasPlaying)
    setXfadeTo(sideOf(to.id), s * 0.8)

    after(s + 0.2, () => finishOutgoing(from, token))
    return s + 0.2
  }

  // Bass swap: the incoming track rides bodiless over the outgoing groove, then
  // the low end changes hands in one fast move — the forró/house handover.
  function bassSwap(from, to, {token, wasPlaying}) {
    const now = ctx.currentTime

    // Bodiless entry: instant when the deck is idle, a fast dip when the DJ
    // already has it playing (never a hard jump on something audible).
    const overlapS = dur(RAMP.bassOverlapS)
    const moveS = dur(RAMP.bassSwapMoveS)
    if (wasPlaying) to.bass.gain.linearRampToValueAtTime(RAMP.bassCutDb, now + 0.25)
    else to.bass.gain.setValueAtTime(RAMP.bassCutDb, now)
    riseIncoming(to, dur(1.0), wasPlaying)
    setXfadeTo(0.5, dur(1.0))

    const swapAt = now + overlapS
    from.bass.gain.setValueAtTime(0, swapAt)
    from.bass.gain.linearRampToValueAtTime(RAMP.bassCutDb, swapAt + moveS)
    to.bass.gain.setValueAtTime(RAMP.bassCutDb, swapAt)
    to.bass.gain.linearRampToValueAtTime(0, swapAt + moveS)

    const glide = dur(2), until = overlapS + dur(2.4)
    after(overlapS, () => {
      if (token !== state.transitionToken) return
      setXfadeTo(sideOf(to.id), glide)
    })
    after(until, () => {
      if (token !== state.transitionToken) return
      finishOutgoing(from, token)
      // The incoming deck keeps playing — only make sure its shelf sits flat.
      // (No resetChain: that would snap the SYNCed tempo back audibly.)
      to.settleParam(to.bass.gain)
      to.bass.gain.setValueAtTime(0, ctx.currentTime)
    })
    return until
  }

  // Vinyl brake: the platter winds down (pitch drops with it), then the next
  // track slams in. playbackRate is not an AudioParam, so the wind-down is a
  // JS interval — the final pause is timeout-guarded and lands regardless.
  function brake(from, to, {token, drop}) {
    const el = from.el
    const brakeS = dur(RAMP.brakeS)
    cancelBend(from.id) // the wind-down owns playbackRate — no bend ping-pong
    el.preservesPitch = false
    const startRate = from.playbackRate
    from.entry?.setMode(true, startRate)
    const t0 = performance.now()
    const iv = setInterval(() => {
      const p = Math.min((performance.now() - t0) / (brakeS * 1000), 1)
      const rate = Math.max(startRate * (1 - p) * (1 - p), 0.07)
      if (!from.entry?.nudge(rate)) el.playbackRate = rate
      if (p >= 1) clearInterval(iv)
    }, 40)
    from.stopBrake = () => {
      clearInterval(iv)
      from.stopBrake = null
      el.preservesPitch = !from.vinylMode
      if (!from.entry?.setMode(from.vinylMode, from.baseRate)) applyRate(from)
    }

    after(brakeS * 0.65, () => {
      if (token !== state.transitionToken) return
      drop(0.3)
    })
    after(brakeS + 0.05, () => finishOutgoing(from, token))
  }

  const SCRATCH_DROPS = {
    scratch_cut: {beats: 2},
    spinback: {beats: 2},
    chirp: {beats: 2, echoTail: true},
    transform: {beats: 4, echoTail: true},
    scribble: {beats: 2},
  }

  // Falls back to a plain cut when the outgoing has no decoded PCM/worklet.
  function scratchDrop(from, to, {token, type: kind, drop, queueDrop, pulse: grid}) {
    const spec = SCRATCH_DROPS[kind]
    const s = scratch[from.id]
    const head = from.platterTime()
    const center = head * sr
    // A late fire joins the current count. Only measured attacks supply phase;
    // without them, count full beats from the fire at the tagged or fallback tempo.
    const beats = Math.min(
      Math.max(Math.round(spec.beats * state.transitionScale * state.fireScale), 1),
      16
    )
    const beatS = (grid?.period ?? beatMs(from) / 1000) / from.playbackRate
    const count = grid ? (head - grid.origin) / grid.period : 0
    const phase = count - Math.floor(count)
    const phrase = scratchPhrase(kind, {start: ctx.currentTime, period: beatS, center,
      length: s.length, sampleRate: sr, rate: from.playbackRate, beats, phase, drop: true})
    const tail = spec.echoTail ? RAMP.dropTailFadeS : .06
    setXfadeTo(sideOf(from.id), .04)
    if (!queueDrop(phrase.end, tail)) return
    from.el.pause()
    s.active = true
    s.token = from.loadToken
    s.pos = center
    s.dropPhrase = phrase
    s.node.port.postMessage({...phrase, token})

    // Gate the needle before the delay so the repeats ring over the hand's resets.
    if (spec.echoTail) {
      const now = ctx.currentTime
      from.delay.delayTime.setTargetAtTime(Math.min(beatS, 1.2), now, 0.03)
      from.settleGain(from.echoSend)
      from.echoSend.gain.setValueAtTime(RAMP.dropEchoSend, now)
    }

    const stop = () => {
      clearTimeout(timer)
      s.dropPhrase = null
      s.node.port.onmessage = null
      state.stopScratchDrop = null
      if (s.active) {
        s.active = false
        if (s.node) s.node.port.postMessage({type: "stop"})
      }
    }

    const finish = () => {
      if (token !== state.transitionToken || state.stopScratchDrop !== stop) return
      const owns = s.token === from.loadToken
      stop()
      if (owns) {
        from.pause()
        after(0.2, () => ownsOutgoing(from, token) && resetChain(from))
      }
      drop(tail)
      emit("deckFreed", {deck: from.id})
    }

    // A reloaded outgoing record may no longer own the worklet. Its reserved
    // receiver still lands. A suspended audio clock cannot announce it early.
    const checkClock = () => {
      const remaining = phrase.end - ctx.currentTime
      if (remaining <= 0) finish()
      else timer = setTimeout(checkClock, Math.max(20, remaining * 1000))
    }
    let timer = setTimeout(checkClock, Math.max(0, phrase.end - ctx.currentTime) * 1000)
    s.node.port.onmessage = ({data}) => {
      if (data.type === "finished" && data.token === token) finish()
    }
    state.stopScratchDrop = stop
  }

  // A trio's rest starts inside the padding the room already heard, on an AUTO cut only.
  function trioRestCredit(from, event, armedAt) {
    if (event.mode !== "auto" || event.origin !== "window" || event.type !== "cut" ||
        !from.ended() || from.trackId !== event.fromTrackId) return 0
    return endingRestHeardMs(timingOf(from), performance.now() - armedAt)
  }

  // Respiro do salão: a música que sai toca até o FIM DE VERDADE — o eco
  // estica a última frase, a pista fica em silêncio para agradecer e trocar
  // de par, e só então a próxima entra. A regra do forró, não do rádio.
  function breatherOut(from, to, transition, event, token, naturalGap, paddedEnd, releasedDry) {
    const armedAt = performance.now()
    const style = paddedEnd ? "cut" : transition["type"] || "echo"
    const now = ctx.currentTime

    const echoPhrase = style === "echo" && !from.ended()
    if (echoPhrase) {
      // Even perfectly in-phase repeats sum to wet / (1 - feedback).
      // Reserve that share of the dry signal before the pre-fader and room buses.
      const mix = RAMP.breatherEchoMix, feedback = RAMP.breatherEchoFeedback
      from.delay.delayTime.setTargetAtTime(Math.min(60 / (from.bpm || 120) / from.playbackRate, 1.2), now, 0.03)
      from.settleGain(from.feedback)
      from.feedback.gain.setValueAtTime(feedback, now)
      from.settleGain(from.dry)
      // The settle dropped the release of an effect that held the dry shut: open it first.
      if (releasedDry) from.dry.gain.linearRampToValueAtTime(1, now + 0.01)
      from.dry.gain.linearRampToValueAtTime(1 - mix, now + 0.5)
      from.settleGain(from.echoSend)
      from.echoSend.gain.linearRampToValueAtTime(mix * (1 - feedback), now + 0.5)
    } else if (style === "fade") {
      const restS = Math.max((from.duration || 0) - from.positionMs() / 1000, 0.5)
      from.gain.gain.linearRampToValueAtTime(0, now + restS)
    }
    // qualquer outro estilo: a música simplesmente acaba, seca — também é lindo

    const restMs = naturalGap
      ? remainingRestMs(getDeckAudio(from.trackId), timingOf(from), transition.ending_gap_ms)
      : Math.max(transition.gap_ms ?? 3000, 0)
    // Keep the outgoing track as the set pointer through its tail and the gap.
    // A set edit may replace the receiving track while the room is silent.
    const gap = {
      into: to.id,
      naturalEnding: Boolean(naturalGap),
      fromTrackId: event.fromTrackId,
      fromMs: event.atMs,
      mutedSide: null,
      attemptedLoad: null,
      rest: createRestClock(restMs, {
        isOpen: () => roomAvailable && token === state.transitionToken && state.breatherGap === gap && !state.cancelEntry,
        openingMs: () => openingRestMs(state.hint?.transition, receiving()) ?? 0,
        enter({byHand, credited}) {
          if (!hintFireable(state.hint) || (!byHand && gap.attemptedLoad === to.loadToken)) return
          // canplay can repeat after a refusal. Only another load or an explicit
          // retry may release the same silence, even if the old record ended.
          gap.attemptedLoad = to.loadToken
          const planned = hintPosition(state.hint)
          const direct = naturalGap && credited && !byHand && event.toTrackId === to.trackId
          const entryMs = direct ? silentLeadMs(state.hint.transition, receiving(), getDeckAudio(to.trackId)) || planned : planned
          state.pendingEntry = to.id
          receiveEntry(from, to, entryMs, cue => {
            state.breatherGap = null
            // The rest left the hand no mix to keep: the record comes in whole wherever it is.
            if (!from.audible()) state.faderVersion = faderVersion
            if (naturalGap) return cut(from, to, cue, event)
            if (ownsOutgoing(from, token)) resetChain(from)
            playCachedCue(to, cue)
            riseIncoming(to, 0.4, cue === null)
            setXfadeTo(sideOf(to.id), 0.3)
            handoff(from, to, event)
            emit("deckFreed", {deck: from.id})
          })
        },
      }),
      beginGap() {
        if (token !== state.transitionToken || gap.rest.begun) return
        const ringing = echoPhrase || from.echoSend.gain.value >= 0.0001 || from.echoTailUntil > ctx.currentTime
        const release = ringing && ownsOutgoing(from, token)
        if (release) {
          from.releaseEcho()
          if (state.faderVersion === faderVersion) {
            gap.mutedSide = from.id
            const out = xfade[from.id].gain
            from.settleParam(out)
            out.linearRampToValueAtTime(0, ctx.currentTime + RAMP.echoReleaseMs / 1000)
          }
        }
        gap.rest.begin({
          heardMs: !naturalGap && !paddedEnd && !ringing ? trioRestCredit(from, event, armedAt) : 0,
          releaseMs: release ? RAMP.echoReleaseMs : 0,
          creditMs: naturalGap && !ringing ? openingRestMs(transition, receiving()) ?? 0 : 0,
        })
      },
    }
    state.breatherGap = gap

    if (paddedEnd) from.pause()
    if (paddedEnd || from.ended()) {
      gap.beginGap()
    } else if (event.mode === "manual" && from.duration - from.positionMs() / 1000 > BREATHER_TAIL_S + 1) {
      // An explicit early fire shortens the current phrase. AUTO always waits
      // for the playing source to end, even if its tempo changes.
      gap.rest.later(BREATHER_TAIL_S * 1000, () => {
        from.dry.gain.setTargetAtTime(0, ctx.currentTime, 0.08)
        gap.rest.later(350, () => {
          from.pause()
          gap.beginGap()
        })
      })
    }
  }

  function activeBreatherGap() {
    const gap = state.breatherGap
    return gap?.rest.begun ? gap : null
  }

  function interruptTransition({keepPassage = false, resumeOutgoing = true, startingPassage = false} = {}) {
    show.cancel()
    programMeter?.cancel()
    roomEnd = null
    state.cancelEntry?.(resumeOutgoing)
    if (roomReading?.arrived) cancelRoomReading()
    if (keepPassage) passage.mixChanged()
    else if (!startingPassage) passage.disarm()
    state.stopScratchDrop?.()
    for (const deck of Object.values(decks)) {
      deck.stopBrake?.()
      deck.stopEcho?.()
    }
    const gap = state.breatherGap
    if (gap) {
      repaintUnheard(gap.into)
      gap.rest.stop()
      if (gap.mutedSide && state.faderVersion === faderVersion) {
        takeOver(xfade[gap.mutedSide].gain, xfadeGains(returnPosition())[gap.mutedSide], RAMP.manualFaderTau)
      }
    }
    state.breatherGap = null
    state.waitingForNext = false
    state.rescue = null
    state.pendingEntry = null
    state.landDrop = null
    return ++state.transitionToken
  }

  // Transition cleanup resets effects only: the DJ may have armed a new loop since fire.
  function resetDeck(deck) {
    passage.disarm()
    rehearsal.stop()
    clearLoop(deck)
    resetChain(deck)
  }

  // Return a silenced deck to a neutral chain: unity gain, open filter, flat
  // shelf, no echo, natural tempo. Only ever called on non-audible decks.
  function resetChain(deck) {
    deck.controls = {...neutralMix}
    const now = ctx.currentTime
    deck.settleGain(deck.gain)
    deck.gain.gain.setValueAtTime(1, now)
    deck.settleGain(deck.dry)
    deck.dry.gain.setValueAtTime(1, now)
    deck.clearEcho()
    deck.settleParam(deck.hpf.frequency)
    deck.hpf.frequency.setValueAtTime(10, now)
    deck.settleParam(deck.lpf.frequency)
    deck.lpf.frequency.setValueAtTime(20_000, now)
    deck.settleParam(deck.bass.gain)
    deck.bass.gain.setValueAtTime(0, now)
    applyTone(deck, 0, now, false)
    // The echo blooms the feedback — bring it back to its resting value.
    deck.settleParam(deck.feedback.gain)
    deck.feedback.gain.setValueAtTime(ECHO_FEEDBACK, now)
    deck.vinylMode = false
    deck.stopEcho?.()
    deck.stopBrake?.()
    cancelBend(deck.id)
    deck.resetRate()
    deck.fx.reset()
    emit("fxReset", {deck: deck.id})
  }

  // ── crossfader (automated glides + manual takeover) ─────────────────────────

  let faderVersion = 0
  function setXfadeTo(target, seconds, minimum = 0.05) {
    if (state.faderVersion !== faderVersion) return
    const now = ctx.currentTime
    xfade.rampEnd = now + Math.max(seconds, minimum)
    for (const side of ["a", "b"]) {
      const node = xfade[side]
      const current = node.gain.value
      node.gain.cancelScheduledValues(now)
      node.gain.setValueAtTime(current, now)
      node.gain.linearRampToValueAtTime(equalPower(target)[side], xfade.rampEnd)
    }
    animateXfadePos(target, seconds)
  }

  let xfadeAnim = null
  let xfadeGlide = 0

  function animateXfadePos(target, seconds) {
    // UI-only mirror of the audio ramp: audio never depends on this rAF loop.
    cancelAnimationFrame(xfadeAnim)
    xfade.goal = target
    const start = performance.now()
    const from = xfade.pos
    const tick = (t) => {
      const p = Math.min((t - start) / (seconds * 1000), 1)
      xfade.pos = from + (target - from) * p
      emit("xfadePos", {pos: xfade.pos, automated: true})
      if (p < 1) xfadeAnim = requestAnimationFrame(tick)
    }
    xfadeAnim = requestAnimationFrame(tick)

    // Background tabs freeze rAF — settle the mirrored position at the end of
    // the glide regardless, unless a manual move took over meanwhile.
    const glide = ++xfadeGlide
    setTimeout(() => {
      if (glide !== xfadeGlide) return
      xfade.pos = target
      emit("xfadePos", {pos: target, automated: true})
    }, seconds * 1000 + 60)
  }

  // Manual takeover of an automating param: cancelScheduledValues alone ROLLS
  // BACK to the pre-ramp value (an audible snap mid-transition) — pin the
  // currently-heard value first, then glide to the hand's target.
  function takeOver(param, target, tau) {
    const now = ctx.currentTime
    const current = param.value
    param.cancelScheduledValues(now)
    param.setValueAtTime(current, now)
    param.setTargetAtTime(target, now, tau)
  }

  const hands = {crossfader: softTakeover(), a: softTakeover(), b: softTakeover()}
  function handTakes(control, next, step, at, goal) {
    const answer = hands[control](next, step, at, goal)
    if (answer === "away") emit("handAway", {control})
    return answer === "takes"
  }

  // Either adjacent MIDI code can be reported by a resting fader. Keep the
  // last applied position so a slow move accumulates past one hardware step.
  function reservedMidiJitter(previous, next, step, reserved = false) {
    return step > 0 && (reserved || passage.current()) && Math.abs(next - previous) <= step + Number.EPSILON
  }

  // Only the hand takes a record out: the engine's own moves give the fader back as it was. A
  // glide or a pad can hold a record open where the fader's position is already shut.
  const inTheRoom = () => [decks.a, decks.b].filter(deck => !shut(deck) || xfade[deck.id].gain.value >= 0.1)
  function markTakenOut(open) {
    for (const deck of open) if (shut(deck)) deck.takenOut = true
  }

  // Manual gesture (UI or MIDI): cancel any automated glide and take over.
  function setCrossfader(pos, midiStep = 0) {
    const next = Math.min(Math.max(pos, 0), 1)
    if (reservedMidiJitter(xfade.pos, next, midiStep, faderWillOpen())) return
    if (next !== xfade.pos) passage.mixChanged()
    else if (passage.current()?.phase === "starting") return // keep the pending input muted
    if (state.cancelEntry) {
      if (Math.abs(next - xfade.pos) <= midiStep + Number.EPSILON) return
      cancelTransition()
    }
    faderVersion++
    xfadeGlide++
    cancelAnimationFrame(xfadeAnim)
    xfade.rampEnd = 0
    xfade.pos = xfade.goal = next
    const g2 = xfadeGains(xfade.pos)
    const saved = passage.current()
    if (saved?.kind === "blend" && saved.plan.blendCurve && g2[saved.pair.from] < 0.999) passage.mixChanged()
    for (const side of ["a", "b"]) {
      takeOver(xfade[side].gain, g2[side], RAMP.manualFaderTau)
    }
    balanceJogMix(g2)
    emit("xfadePos", {pos: xfade.pos, automated: false})
    if (!handKeepsOutgoing()) {
      handKeeps = null
      clearTimeout(handTimer)
    } else if (handKeeps !== state.transitionToken) {
      const token = handKeeps = state.transitionToken
      clearTimeout(handTimer)
      handTimer = after(HAND_KEEPS_S, () => { if (handKeeps === token && handKeepsOutgoing()) undoTransition(true) })
    }
  }

  // The DJ closed the incoming record by hand: the outgoing one stays on the floor, as
  // with X. The wait lets a quick cut back and forth pass as part of the blend.
  const HAND_KEEPS_S = 0.6
  let handKeeps = null // the transition whose incoming side the hand is holding closed
  let handTimer // of the current close: opening the fader ends it
  function handKeepsOutgoing() {
    const rescue = state.rescue
    if (!rescue || rescue.done || state.faderVersion === faderVersion) return false
    // A record that already ended or left has no floor to keep.
    if (!decks[rescue.deck].audible() && !state.stopScratchDrop) return false
    return ownsOutgoing(decks[rescue.deck], state.transitionToken) &&
      xfadeGains(xfade.pos)[otherId(rescue.deck)] < 0.1
  }

  // Flip the crossfader gain map (smooth blend ↔ sharp scratch cut) and re-map
  // the CURRENT position through it so the change is heard immediately. Only the
  // gains change — xfade.pos (and thus on-air detection) is untouched.
  function setCrossfaderCurve(mode) {
    const next = mode === "sharp" ? "sharp" : "smooth"
    if (xfade.curve !== next) passage.mixChanged()
    const open = inTheRoom()
    xfade.curve = next
    markTakenOut(open)
    // The hand has not moved the fader: a transition keeps steering it, and one that has not
    // glided yet still may. Both curves meet at the ends, where every glide lands.
    if (xfade.pos !== xfade.goal || state.cancelEntry || passage.current()?.phase === "starting") return
    const gains = xfadeGains(xfade.pos)
    for (const side of ["a", "b"]) takeOver(xfade[side].gain, gains[side], RAMP.manualFaderTau)
    balanceJogMix(gains)
  }

  function setLiveDeckControl(deckId, key, value, apply) {
    const deck = decks[deckId]
    const recalled = passage.arrive()
    if (deck.controls[key] !== value) {
      if (deckId === state.activeDeck) show.setArmed(false)
      passage.mixChanged()
      if (key !== "level") {
        if (armedEcho?.deck === deck) armedEcho.edited = true
        if (draftEcho?.deck === deck) draftEcho.edited = true
      }
    } else if (earlyReceiver) return // Rewriting a resting control would cancel its queued audio change.
    deck.controls[key] = value
    apply(deck, value, ctx.currentTime)
    if (recalled) emit("mixApplied", {deck: deckId, mix: deckMix(deckId)})
  }

  function setDeckLevel(deckId, value) {
    setLiveDeckControl(deckId, "level", Math.min(Math.max(value, 0), 1), (deck, level) => {
      balanceJogMix()
      takeOver(deck.gain.gain, level, RAMP.manualFaderTau)
    })
  }

  function setMasterLevel(value) {
    if (value > 1 && passage.current()?.plan.blendCurve) passage.mixChanged()
    masterLevel = Math.min(Math.max(value, 0), 1.2)
    if (masterLevel <= .001) show.cancel()
    takeOver(master.gain, masterLevel, RAMP.manualFaderTau)
  }

  // ── jog wheel: top touch = vinyl hold/scratch; edge turn = pitch bend ───────

  const jog = {
    a: {held: false, resumeToken: null, bend: 0, decay: null},
    b: {held: false, resumeToken: null, bend: 0, decay: null},
  }

  // ── real scratch: an AudioWorklet per deck reads the mono PCM back and forth
  // at the platter's velocity (reverse included) into the deck's own chain ─────
  const sr = ctx.sampleRate
  const scratch = {
    a: {node: null, loaded: null, active: false, pos: 0, token: 0, rate: 2},
    b: {node: null, loaded: null, active: false, pos: 0, token: 0, rate: 2},
  }
  const autoScratch = {a: null, b: null}
  let scratchMixTarget = 1

  // Reserve room only for voices sharing the manual fader. PFL stays pre-fader.
  function balanceJogMix(gains) {
    let sum = 0
    if (scratch.a.hand || scratch.b.hand) {
      for (const id of ["a", "b"]) {
        const peak = scratch[id].hand ? scratch[id].manualPeak : Number(scratch[id].active || decks[id].audible())
        sum += (gains?.[id] ?? xfade[id].gain.value) * decks[id].controls.level * peak
      }
    }
    const target = 1 / Math.max(1, sum)
    if (target === scratchMixTarget) return
    const tau = target < scratchMixTarget ? 0.004 : RAMP.manualFaderTau
    scratchMixTarget = target
    scratchMix.gain.setTargetAtTime(target, ctx.currentTime, tau)
  }

  ensureScratchModule(ctx)
    .then(ready => {
      if (!ready || mediaEvents.signal.aborted) return
      for (const id of ["a", "b"]) {
        const node = new AudioWorkletNode(ctx, "scratch-processor", {
          numberOfInputs: 0,
          numberOfOutputs: 1,
          outputChannelCount: [2],
        })
        const g = ctx.createGain()
        scratch[id].level = g.gain
        node.connect(g)
        g.connect(decks[id].input) // parallel with the media source; silent when idle
        scratch[id].node = node
      }
    })
    .catch(() => {}) // no worklet → the jog falls back to the silent scrub below

  // Ship the current track's PCM to the deck's scratch node (once per track).
  function scratchArm(deckId, {fromRecording = !!decks[deckId].entry, level} = {}) {
    const s = scratch[deckId]
    const deck = decks[deckId]
    s.fromRecording = fromRecording
    if (!s.node || deck.trackId == null) return false
    // Every arm begins with a stop: if any race ever ate a session's "stop",
    // the worklet would still hold its stale read head — this guarantees the
    // arming scrub lands on an inactive worklet and resets the head. (Callers
    // must only arm decks they own; a live session's audio dies here.)
    s.node.port.postMessage({type: "stop"})
    if (s.loaded !== deck.trackId) {
      const pcm = getScratchPcm(deck.trackId)
      if (!pcm) return false // the waveform load fills the cache
      const copy = pcm.slice()
      s.node.port.postMessage({type: "load", pcm: copy}, [copy.buffer])
      // Reserve 3 dB for scratch reversals and overlap with the live deck.
      const peak = getTrackPeak(deck.trackId)
      s.manualLevel = Math.min(RAMP.scratchGain, Math.SQRT1_2 / peak)
      s.manualPeak = s.manualLevel * peak
      s.length = pcm.length
      s.loaded = deck.trackId
    }
    s.level.setTargetAtTime(level ?? s.manualLevel, ctx.currentTime, 0.004)
    return true
  }

  // Command the hand's position; the worklet reconstructs the velocity from the
  // timestamps (and stops on its own when the commands go quiet — a held hand).
  function scratchScrub(deckId, posSamples, inputTime) {
    const s = scratch[deckId]
    // Clamp inside the track: scratching past the end must never let the release
    // seek fire `ended` and advance the set.
    const maxPos = (decks[deckId].duration || 0) * sr
    s.pos = Math.min(Math.max(posSamples, 0), maxPos > 0 ? maxPos : posSamples)
    if (s.hand) balanceJogMix()
    if (s.node) s.node.port.postMessage({type: "scrub", position: s.pos,
      t: Number.isFinite(inputTime) ? inputTime : performance.now()})
  }

  // Return the platter to the head last held by this load.
  function scratchEnd(deckId, resume) {
    const s = scratch[deckId]
    const deck = decks[deckId]
    if (!s.active) return
    s.active = false
    s.hand = false
    balanceJogMix()
    if (s.node) s.node.port.postMessage({type: "stop"})
    if (s.token === deck.loadToken && deck.trackId != null) {
      placePlatter(deck, s.pos / sr)
      if (resume) resumePlatter(deck, s.fromRecording, {softenStart: true})
    }
  }

  function deferRateWhileDecoding(deck) {
    if (deck.entry || !deck.wantsPlayback || !deck.audible()) return false
    const ready = pendingAudioDecode(deck.trackId)
    if (!ready && !audioDecodeFailed(deck.trackId)) return false
    const token = deck.playToken, load = deck.loadToken
    if (deck.pendingRate?.token !== token || deck.pendingRate.ready !== ready) {
      const request = deck.pendingRate = {token, ready}
      // An unavailable waveform leaves the fader ready for the next explicit PLAY.
      if (!ready) return true
      const finish = () => {
        if (deck.pendingRate !== request) return
        deck.pendingRate = null
        if (deck.playToken !== token || deck.loadToken !== load || deck.entry || deck.stopBrake ||
            !deck.wantsPlayback || !deck.audible() || deckHeld(deck.id)) return
        applyRate(deck, jog[deck.id].bend ? "bend" : "pitch")
      }
      ready.then(finish, finish)
    }
    return true
  }

  function applyRate(deck, gesture) {
    const nudge = gesture === "bend"
    const hand = jog[deck.id]
    const rate = Math.max(deck.baseRate * (1 + hand.bend), 0.0625)
    for (const echo of [draftEcho, armedEcho]) {
      if (echo?.deck === deck && (rate !== echo.mix.rate || deck.vinylMode !== echo.mix.vinyl)) echo.tempoEdited = true
    }
    if (!nudge || !hand.bend) hand.rateSample = null
    const changesNative = deck.el.playbackRate !== rate || deck.el.preservesPitch !== !deck.vinylMode
    if (gesture && changesNative && deferRateWhileDecoding(deck)) return
    const recording = gesture && deck.retuneRecording(rate)
    if (gesture && !nudge && deck.el.preservesPitch !== !deck.vinylMode) deck.el.preservesPitch = !deck.vinylMode
    if (recording) {
      // A persistent pitch setting also belongs to the native backup.
      if (!nudge && deck.el.playbackRate !== deck.baseRate) deck.el.playbackRate = deck.baseRate
      return
    }
    if (deck.playbackRate === rate) return

    // Some native decoders restart on each new rate. The first nudge is
    // immediate. Coalesce subsequent turns only while that decoder falls
    // behind; a healthy media clock can follow every movement of the hand.
    const last = hand.rateSample
    if (last?.token === deck.playToken && deck.el.currentTime >= last.position) {
      const elapsed = ctx.currentTime - last.clock
      const played = deck.el.currentTime - last.position
      if (elapsed <= 0 || played < elapsed * last.rate * 0.9) return
    }
    deck.useMedia()
    deck.el.playbackRate = rate
    if (nudge && hand.bend) {
      hand.rateSample = {clock: ctx.currentTime, position: deck.el.currentTime, rate, token: deck.playToken}
    }
  }

  function cancelBend(deckId) {
    const j = jog[deckId]
    j.rateSample = null
    j.bend = 0
    if (j.decay) {
      clearInterval(j.decay)
      j.decay = null
    }
  }

  function keepQueuedTempo(deck, next) {
    if (deck.baseRate === next) return earlyReceiver === deck
    passage.mixChanged()
    return false
  }

  function syncTempo(deck, reference, manual = false) {
    if (!(deck.bpm > 0 && reference.bpm > 0)) return false
    const targetBpm = reference.bpm * reference.baseRate
    const next = syncedRate(deck.baseRate, deck.bpm, targetBpm)
    if (!manual || !keepQueuedTempo(deck, next)) {
      deck.stopBrake?.()
      cancelBend(deck.id)
      const retimed = deck.baseRate !== next
      deck.baseRate = next
      applyRate(deck, "pitch")
      // SYNC moved the record against the audio clock, like the pitch fader.
      if (retimed) deck.fx.moved()
    }
    return Math.abs(next - targetBpm / deck.bpm) < 1e-9
  }

  // Keep the latest hand position through buffering, PLAY and the next AUTO fire.
  function placePlatter(deck, seconds) {
    if (deck === earlyReceiver) passage.arrive()
    if (deck.stoppedRecordingState === "ended") deck.stoppedRecordingState = null
    const targetMs = deck.clampPosition(seconds) * 1000
    if (Math.abs(deck.platterTime() * 1000 - targetMs) > 1) {
      show.cancel(deck)
      if (roomEnd?.deck === deck) roomEnd = null
      if (state.pendingEntry === deck.id) state.cancelEntry?.()
      passage.mixChanged()
    } else if (deck === earlyReceiver) {
      // The parked head is already here. Seeking the queued voice would start it before the beat.
      return
    }
    passage.seek(deck, targetMs)
    if (deck.loop.on && (targetMs < deck.loop.startMs || targetMs >= deck.loop.endMs)) clearLoop(deck)
    deck._cued = true
    deck._pendingSeekMs = targetMs
    // Keep a stopped record parked at its cue until a voice takes it.
    // A failed media element will not send canplay for this load.
    if ((!deck.entry && deck.el.error) || deck._seekQueued) return
    deck._seekQueued = true
    const seek = () => {
      deck._seekQueued = false
      if (deck._pendingSeekMs == null) return
      if (deck.id === state.activeDeck) deck._seekGuard = true
      deck.seek(deck.clampPosition(deck._pendingSeekMs / 1000))
      deck._pendingSeekMs = null
    }
    if (deck.entry) seek()
    else deck.whenReady(seek)
  }

  function platterWillResume(deck) {
    return jog[deck.id].resumeToken === deck.playToken
  }

  // Touch (platter top on hardware, or a mouse-drag on the on-screen wheel) grabs
  // the record: playback becomes an AUDIBLE scratch driven by the hand. Without
  // the decoded PCM yet, it degrades to the old silent scrub.
  function jogTouch(deckId, held, inputTime) {
    const deck = decks[deckId]
    const j = jog[deckId]
    if (held === j.held) return
    const s = scratch[deckId]
    // A scratch-drop transition owns the deck's worklet (active with no
    // auto-scratch): refuse the grab — the jog would fight its command stream
    // and its release would steal the transition's stop.
    if (held && (state.pendingEntry === deckId || deck.cueState || deck.stopBrake || (s.active && !autoScratch[deckId]))) return
    j.held = held
    if (deck.trackId == null) {
      if (!held) emit("deckFreed", {deck: deckId})
      return
    }
    if (held) {
      show.cancel()
      passage.mixChanged()
      // Still a gesture: without one, a nudge that has not settled drops the recording.
      const fromRecording = !!deck.entry
      cancelBend(deckId)
      applyRate(deck, "bend")
      stopAutoScratch(deckId)
      if (deck.audible() || deck.playPending) {
        deck.pause()
        j.resumeToken = deck.playToken
      }
      if (scratchArm(deckId, {fromRecording})) {
        s.hand = true
        s.active = true
        s.token = deck.loadToken
        scratchScrub(deckId, deck.platterTime() * sr, inputTime)
        // The crossfader stays the DJ's — a jog scratch NEVER moves it. Lucas
        // works the fader by hand to open/close the scratch (transform/chop
        // cuts), so scratching a deck the crossfader has cut is silent until he
        // brings the fader over. (This used to auto-slide to center 0.5 for
        // audibility, which fought the hand and parked the fader in the middle.)
      }
    } else {
      const resume = platterWillResume(deck)
      j.resumeToken = null
      if (s.active) {
        scratchEnd(deckId, resume)
      } else if (resume) {
        resumePlatter(deck, s.fromRecording)
      }
      releaseDeck(deck)
    }
  }

  function jogTurn(deckId, delta, inputTime) {
    if (earlyReceiver) passage.arrive()
    const deck = decks[deckId]
    if (!delta || deck.trackId == null || deck.cueState) return
    if (deck.stopBrake) return // the brake owns playbackRate until it finishes
    const j = jog[deckId]
    const s = scratch[deckId]
    if (s.active && j.held) {
      // Real scratch (and only when the JOG owns the session — a scratch-drop
      // transition or an auto-scratch must not be fought over the worklet):
      // move the record; the worklet turns the position stream into velocity.
      deck._cued = true
      deck._pendingSeekMs = null
      scratchScrub(deckId, s.pos + delta * RAMP.jogTickS * sr, inputTime)
      return
    }
    if (s.active) return // a scratch transition or pad owns the playhead
    if (j.held || !deck.audible()) {
      // Fallback (no PCM/worklet) or fine seek while paused: nudge the position.
      const step = j.held ? RAMP.jogTickS : RAMP.jogSeekStepS
      placePlatter(deck, deck.platterTime() + delta * step)
      return
    }
    // Edge nudge while playing: bend the tempo, then decay back to base —
    // never a position jump (that skip was audible).
    const bend = Math.min(Math.max(j.bend + delta * RAMP.bendStep, -RAMP.bendMax), RAMP.bendMax)
    if (bend !== j.bend) {
      show.cancel(deck)
      passage.mixChanged()
    }
    j.bend = bend
    applyRate(deck, "bend")
    if (!j.decay) {
      j.decay = setInterval(() => {
        j.bend *= RAMP.bendDecay
        if (Math.abs(j.bend) < 0.003) {
          j.bend = 0
          clearInterval(j.decay)
          j.decay = null
        }
        applyRate(deck, "bend")
      }, 60)
    }
  }

  // ── auto-scratch: hold a pad → the idle deck scratches a chosen pattern; the
  // speed bar selects beat subdivisions and the worklet plays one phrase ─────
  function startAutoScratch(deckId, pattern) {
    passage.arrive()
    const deck = decks[deckId]
    if (deck.trackId == null) return {ok: false, reason: "empty"}
    // The passage owns the crossfader and stops the outgoing record: giving both back
    // afterwards would freeze its glide or start the old record again.
    if (transitioning()) return {ok: false, reason: "busy"}
    if (deck.cueState || jog[deckId].held) return {ok: false, reason: "held"}
    stopAutoScratch(deckId)
    // Still active after the stop = a scratch-drop transition owns the deck
    // (mid-run its outgoing deck is paused, so the pad's "idle deck" pick can
    // land here). Refuse — arming would kill its audio and split its fader.
    if (scratch[deckId].active) return {ok: false, reason: "busy"}
    if (!scratchArm(deckId)) return {ok: false, reason: "not_ready"}
    // Withdraw a queued rehearsal before reading the head or the deck's play intent.
    passage.mixChanged()
    const wasPlaying = deck.audible() || deck.playPending
    const other = decks[otherId(deckId)]
    const bed = other.audible() ? other : deck
    const center = deck.platterTime() * sr
    const sourceTime = bed.platterTime()
    const grid = scratchPulse(getScratchPcm(bed.trackId), sr, sourceTime, bed.bpm)
    const s = scratch[deckId]
    const a = {
      pattern, center, groove: scratchGroove(getScratchPcm(deck.trackId), center, sr), bed, grid, sourceTime, clock: ctx.currentTime, measuredAt: sourceTime,
      load: bed.loadToken, seek: bed.seekVersion, playingReference: bed.audible() || wasPlaying,
      savedXfade: returnPosition(), faderVersion, wasPlaying, timer: null
    }
    autoScratch[deckId] = a
    s.active = true
    s.token = deck.loadToken
    if (wasPlaying) deck.pause()
    s.pos = center
    schedulePad(deckId)
    a.timer = setInterval(() => tickAutoScratch(deckId), 16)
    emit("scratchReference", {measured: !!grid, bpm: grid ? 60 / grid.period : bed.bpm})
    return {ok: true}
  }

  function schedulePad(deckId) {
    const a = autoScratch[deckId], s = scratch[deckId]
    const now = ctx.currentTime, bed = a.bed
    const position = bed.audible() ? bed.platterTime() : a.sourceTime + (now - a.clock) * bed.playbackRate
    const period = a.grid?.period ?? 60 / (bed.bpm || 120)
    const phase = a.grid ? (position - a.grid.origin) / period : 0
    // Within one analysis hop of a beat, a press belongs to that beat.
    const waitBeats = a.grid && a.playingReference ? Math.max(0, Math.ceil(phase - .01 / period) - phase) : 0
    a.liveRate = bed.playbackRate
    const start = now + waitBeats * period / a.liveRate
    const turn = period / (a.liveRate * scratchDivisions[s.rate - 1])
    const travel = Math.min(RAMP.scratchDepthS, turn * .35) * sr
    const room = Math.max(0, s.length - 3 - a.groove)
    const depth = room < travel && a.groove > room ? -Math.min(travel, a.groove) : Math.min(travel, room)
    a.nextStroke = scratchPhrase(a.pattern, {start, period: turn, center: a.groove, depth,
      length: s.length, sampleRate: sr})
    s.node.port.postMessage(a.nextStroke)
    if (a.faderVersion === faderVersion) {
      // Keep the backing record open during the pickup and return the mix at
      // the end of this one-shot even if the UI thread sleeps through the cut.
      const restored = xfadeGains(a.savedXfade)
      for (const side of ["a", "b"]) {
        const gain = xfade[side].gain
        // Cancelling an unfinished landing alone snaps back to its start.
        // Only the audio clock can say whether the ramp is still running.
        if (now < xfade.rampEnd) takeOver(gain, restored[side], RAMP.manualFaderTau)
        else gain.cancelScheduledValues(now)
        gain.setTargetAtTime(.5, start, .004)
        gain.setTargetAtTime(restored[side], a.nextStroke.end, RAMP.manualFaderTau)
      }
    }
  }

  function tickAutoScratch(deckId) {
    const a = autoScratch[deckId]
    if (!a) return
    const now = ctx.currentTime
    if (a.nextStroke && now >= a.nextStroke.start) {
      a.stroke = a.nextStroke
      a.nextStroke = null
      // Rhythmically gate the scratch at the needle. Keep the backing record
      // audible through every rest, and yield the fader as soon as the DJ moves it.
      if (a.faderVersion === faderVersion && xfade.pos !== .5) {
        xfade.pos = .5
        emit("xfadePos", {pos: .5, automated: true})
      }
    }
    // A held pad plays one phrase. A later clock estimate cannot retrigger it.
    if (a.stroke && !a.nextStroke) {
      if (now >= a.stroke.end) {
        stopAutoScratch(deckId)
        releaseDeck(decks[deckId])
      }
      return
    }
    const other = decks[otherId(deckId)]
    const bed = other.audible() ? other : a.bed
    const position = bed.platterTime()
    const jumped = bed !== a.bed || bed.loadToken !== a.load || bed.seekVersion !== a.seek
    if (jumped || (bed.audible() && Math.abs(position - a.measuredAt) >= 3)) {
      const grid = scratchPulse(getScratchPcm(bed.trackId), sr, position, bed.bpm)
      const old = a.grid
      const shift = grid && old ? (grid.origin - old.origin) / old.period : 0
      const changed = Boolean(grid) !== Boolean(old) ||
        (grid && old && (Math.abs(grid.period / old.period - 1) > .015 || Math.abs(shift - Math.round(shift)) > .06))
      Object.assign(a, {bed, grid, load: bed.loadToken, seek: bed.seekVersion, measuredAt: position,
        playingReference: bed.audible(), sourceTime: position, clock: now})
      if (jumped || changed) schedulePad(deckId)
    }
    if (bed.playbackRate !== a.liveRate) schedulePad(deckId)
  }

  // Normal pad release: put the fader back where the DJ had it and hand playback
  // back to the media element.
  function stopAutoScratch(deckId) {
    const a = autoScratch[deckId]
    if (!a) return
    clearInterval(a.timer)
    autoScratch[deckId] = null
    scratch[deckId].pos = a.center // resume where the scratch began, not mid-swing
    scratchEnd(deckId, a.wasPlaying)
    if (a.faderVersion === faderVersion) {
      const waits = faderWillOpen()
      setCrossfader(a.savedXfade)
      if (waits) openingFor = faderVersion // still loading: it opens when it sounds
    }
    emit("scratchEnded", {deck: deckId})
  }

  // Forcible teardown when something else takes over the deck (a transition, a
  // load): stop both auto- and jog-scratch WITHOUT resuming — the new owner
  // drives the deck. Restores the crossfader only when asked (a load shouldn't
  // leave it chopped; a transition wants to steer it itself).
  function resetScratch(deckId, restoreXfade) {
    const s = scratch[deckId]
    const a = autoScratch[deckId]
    if (a) {
      clearInterval(a.timer)
      autoScratch[deckId] = null
      if (restoreXfade && a.faderVersion === faderVersion) setCrossfader(a.savedXfade)
    }
    if (s.active) {
      s.active = false
      s.hand = false
      balanceJogMix()
      if (s.node) s.node.port.postMessage({type: "stop"})
      emit("scratchEnded", {deck: deckId})
    }
  }

  function setAutoScratchRate(deckId, rate) {
    if (!Number.isFinite(rate)) return
    const division = Math.min(scratchDivisions.length, Math.max(1, Math.round(rate)))
    if (division === scratch[deckId].rate) return
    scratch[deckId].rate = division
    if (autoScratch[deckId]) schedulePad(deckId)
  }

  function scratchReady(deckId) {
    return !!(scratch[deckId].node && decks[deckId].trackId != null && getScratchPcm(decks[deckId].trackId))
  }

  // The live scratch read-head in seconds while a scratch is active (so the
  // on-screen vinyl can spin WITH the scratch), else null.
  function scratchPosSec(deckId) {
    const s = scratch[deckId]
    if (!s.active) return null
    const pad = autoScratch[deckId]
    const phrase = s.dropPhrase || (pad?.nextStroke && ctx.currentTime >= pad.nextStroke.start ? pad.nextStroke : pad?.stroke)
    return (phrase ? scratchPosition(phrase, ctx.currentTime) : s.pos) / sr
  }

  // ── beat loops (pads AUTO/MANUAL da controladora + chips na tela) ───────────

  const loopTimers = {a: null, b: null}

  function clearLoop(deck) {
    deck.loop = {on: false, startMs: null, endMs: null, beats: null}
    if (loopTimers[deck.id]) {
      clearInterval(loopTimers[deck.id])
      loopTimers[deck.id] = null
    }
    emit("loopState", {deck: deck.id, ...deck.loop})
  }

  function armLoopChecker(deck) {
    deck.fx.loopStarted()
    if (loopTimers[deck.id]) return
    loopTimers[deck.id] = setInterval(() => {
      if (deck.audible() && !deck.seeking()) wrapLoop(deck)
    }, 20)
  }

  function wrapLoop(deck) {
    const {on, startMs, endMs} = deck.loop
    const pos = deck.positionMs()
    if (!on || endMs <= startMs || pos < endMs) return false
    // A late timer may have crossed more than one beat. Carry the overrun
    // into this pass so each repetition stays in phase with the other deck.
    const positionAfter = seconds => (startMs + (pos - endMs + seconds * 1000) % (endMs - startMs)) / 1000
    deck.seek(positionAfter(0), positionAfter, {loopWrap: true})
    return true
  }

  function beatMs(deck) {
    return 60_000 / (deck.bpm || 120) // source time, like currentTime and loop points
  }

  function loopFits(deck, endMs) {
    return !Number.isFinite(deck.duration) || endMs <= deck.duration * 1000
  }

  function restartingLoop(deck) {
    return deck.loop.on && deck.wantsPlayback && deck.ended()
  }

  function beatLoop(deckId, beats) {
    if (earlyReceiver) passage.arrive()
    const deck = decks[deckId]
    if (deck.trackId == null) return
    if (deck.loop.on && deck.loop.beats === beats) {
      passage.mixChanged()
      clearLoop(deck)
      return
    }
    const start = Math.round((scratchPosSec(deckId) ?? deck.platterTime()) * 1000)
    const endMs = start + beats * beatMs(deck)
    if (!loopFits(deck, endMs)) {
      emit("loopTooLong", {deck: deckId, beats})
      return
    }
    show.cancel(deck)
    passage.mixChanged()
    deck._cued = true
    deck.loop = {on: true, startMs: start, endMs, beats}
    armLoopChecker(deck)
    emit("loopState", {deck: deckId, ...deck.loop})
  }

  function loopControl(deckId, action) {
    const deck = decks[deckId]
    if (deck.trackId == null) return
    const loop = deck.loop
    if (action === "in") {
      deck.loop = {on: false, startMs: deck.positionMs(), endMs: null, beats: null}
    } else if (action === "out" && loop.startMs != null) {
      const endMs = Math.max(deck.positionMs(), loop.startMs + 30)
      if (!loopFits(deck, endMs)) return
      deck.loop = {...loop, on: true, endMs, beats: null}
      armLoopChecker(deck)
    } else if (action === "toggle" && loop.endMs != null) {
      deck.loop = {...loop, on: !loop.on}
      if (deck.loop.on) armLoopChecker(deck)
    } else if (["half", "double"].includes(action) && loop.endMs != null) {
      const factor = action === "half" ? 0.5 : 2
      const length = (loop.endMs - loop.startMs) * factor
      const endMs = loop.startMs + Math.max(length, 30)
      if (!loopFits(deck, endMs)) return
      // Resizing releases the original pad. Its pulse still matters for a hand
      // sweep until the minimum loop length takes it off the beat grid.
      const beats = loop.beats ?? loop.resizedBeats
      deck.loop = {...loop, endMs, beats: null, resizedBeats: beats && length >= 30 ? beats * factor : null}
    } else if (action === "reloop" && loop.endMs != null) {
      // Reloop: the last loop back on, from its start, like a hardware reloop.
      deck.loop = {...loop, on: true}
      armLoopChecker(deck)
      deck.seek(loop.startMs / 1000)
    }
    if (deck.loop.on) show.cancel(deck)
    emit("loopState", {deck: deckId, ...deck.loop})
  }

  function deckHeld(id) {
    return Boolean(state.pendingEntry === id || decks[id].cueState || jog[id].held || scratch[id].active)
  }

  function releaseDeck(deck) {
    if (!deckBusy(deck.id)) emit("deckFreed", {deck: deck.id})
    retryReadyHint(deck)
    // The pause ran out under this hand: the next record was waiting for it to let go.
    const rest = state.breatherGap?.rest
    if (deck.id === state.activeDeck && rest?.overdue) rest.end(true)
  }

  function deckBusy(id) {
    const deck = decks[id]
    return deck.audible() || deck.playPending || restartingLoop(deck) || deckHeld(id)
  }

  // Panic rescue: undo a transition that just fired — the outgoing deck comes
  // back on air with a neutral chain, the incoming is pulled off, and the
  // server hears transitionCancelled to rewind the set pointer.
  function cancelTransition({keepFader = false} = {}) {
    if (!roomAvailable) return {ok: false, reason: "room_unavailable"}
    if (earlyReceiver) {
      passage.arrive()
      if (earlyReceiver) {
        passage.mixChanged()
        return {ok: true}
      }
    }
    if (state.cancelEntry) {
      const outgoing = decks[state.rescue.deck]
      state.cancelEntry()
      if (activeBreatherGap()) return {ok: true} // the old phrase ended on purpose
      state.waitingForNext = false
      if (outgoing.ended()) replay(outgoing)
      return {ok: true} // the server still has the outgoing record
    }
    if (!state.lastFireAt || performance.now() - state.lastFireAt > 30_000) {
      return {ok: false, reason: "nothing"}
    }
    return undoTransition(keepFader)
  }

  function undoTransition(keepFader, {failedTrackId, keepVoice = false} = {}) {
    const rescue = state.rescue
    if (!rescue) return {ok: false, reason: "nothing"}
    const rescued = decks[rescue.deck]
    const dropped = decks[otherId(rescue.deck)]
    if (!rescued.trackId || rescued.loadToken !== rescue.load) return {ok: false, reason: "nothing"}
    restoreOutgoing(rescued, dropped, keepFader ? returnPosition() : sideOf(rescued.id), false,
      {keepVoice})
    const event = {trackId: rescued.trackId, deck: rescued.id}
    if (failedTrackId) event.failedTrackId = failedTrackId
    emit("transitionCancelled", event)
    // A broken file with no copy: nothing sounds, and nobody may believe it does.
    if (rescued.el.error && !rescued.entry) rescued.recordError()
    return {ok: true}
  }

  function restoreDeckMix(deck, now) {
    // An echo-out blooms the feedback: back on air, the DJ's own echo starts from rest.
    // Before the mix: an open echo knob sizes its channel from this value.
    deck.feedback.gain.value = ECHO_FEEDBACK
    scheduleDeckEqAndLevel(deck, deck.controls, true, now)
    if (deck.controls.echo) setManualEcho(deck, deck.controls.echo, now)
    else deck.clearEcho(0.2)
  }

  function restoreOutgoing(rescued, dropped, position, keepIncoming, {keepVoice = false} = {}) {
    const head = state.stopScratchDrop ? scratchPosSec(rescued.id) : null
    const recording = head === null ? null : getDeckAudio(rescued.trackId)
    interruptTransition() // cancels every scheduled pause/ramp of the fired run
    settleTransitionParams(rescued)
    settleTransitionParams(dropped)
    const now = ctx.currentTime
    // When both records stay, a blend may have been moving either of them when the drop stopped it.
    for (const deck of keepIncoming && dropped.audible() ? [rescued, dropped] : [rescued]) {
      restoreDeckMix(deck, now)
      deck.dry.gain.linearRampToValueAtTime(1, now + (recording && deck === rescued ? 0.02 : 0.25))
      deck.bass.gain.linearRampToValueAtTime(0, now + 0.25)
    }
    if (keepIncoming && dropped.audible()) { // it comes up as a brake brings it, not at once
      dropped.settleGain(dropped.gain)
      dropped.gain.gain.linearRampToValueAtTime(dropped.controls.level, now + 0.2)
    }
    // A brake mid-flight left the rate collapsed — restore the deck's own.
    rescued.el.preservesPitch = !rescued.vinylMode
    rescued.el.playbackRate = rescued.baseRate
    // When the incoming record failed or was refused, the working voice stays, and so does the
    // only one a broken file has. Manual cancellation still hands a decoded play back to its
    // receiver at the current position.
    if (rescued.el.error ? !rescued.entry : rescued.el.paused && !(keepVoice && rescued.entry)) {
      if (recording && head < recording.duration) {
        rescued.play(head * 1000)
        rescued.playDecoded(recording, head)
        if (rescued.el.error) rescued.followRecording() // no canplay will come for that seek
      } else {
        replay(rescued)
      }
    }
    if (!keepIncoming) {
      dropped.pause({parkReceiver: true})
      dropped.bass.gain.setValueAtTime(0, now)
    }
    setCrossfader(position)
    rescued._seekGuard = true
    takeFloor(rescued.id)
    state.postponeMs = 0
    state.lastFireAt = null
    // The gesture called off had put the incoming face back at the top, whatever its level.
    for (const {id} of [rescued, dropped]) emit("mixApplied", {deck: id, mix: deckMix(id)})
  }

  // A breather's last phrase fades to the end of the record. A jump back before it means
  // the song goes on: undo the phrase, and let the breather wait for its point again.
  function leaveBreatherTail(deck, ms) {
    const gap = state.breatherGap
    if (!gap || gap.rest.begun || ms >= gap.fromMs || !deck.audible() ||
        !ownsOutgoing(deck, state.transitionToken)) return
    restoreOutgoing(deck, decks[otherId(deck.id)], returnPosition(), true)
  }

  function pauseTransport(deck) {
    show.cancel(deck)
    const other = decks[otherId(deck.id)]
    // The DJ stops the record a drop is leaving, and the other one already plays. Calling the
    // drop off would leave it wherever the blend before the drop had got to.
    if (state.landDrop && state.pendingEntry === other.id && other.audible()) {
      state.landDrop(CUT_OVERLAP_S)
      finishOutgoing(deck, state.transitionToken)
    }
    state.cancelEntry?.()
    passage.mixChanged()
    if (roomAvailable && state.activeDeck === deck.id && other.audible() && !other.cueState) {
      // Restore the mix to the outgoing deck, respecting a manual fader takeover.
      const keepFader = state.faderVersion !== faderVersion
      if (state.rescue?.deck === other.id && cancelTransition({keepFader}).ok) return
      takeFloor(other.id)
      state.hint = null
      emit("deckStarted", {deck: other.id, trackId: other.trackId})
    } else if (state.activeDeck === deck.id && state.breatherGap) {
      interruptTransition()
      settleTransitionParams(deck)
      neutralizeIncoming(deck, "cut")
      state.firedForTrack = null
    }
    deck.pause()
  }

  watchOutgoing(decks.a)
  watchOutgoing(decks.b)
  ctx.addEventListener("sinkchange", wireOutputs, {signal: mediaEvents.signal})
  globalThis.navigator?.mediaDevices?.addEventListener("devicechange", wireOutputs, {signal: mediaEvents.signal})
  wireOutputs()

  return {
    ctx,
    decks,

    resume() {
      if (roomAvailable && ctx.state === "suspended") ctx.resume()
    },

    loadDeck(deckId, track, {autoplay = false, atMs = track.opening?.start_ms ?? 0} = {}) {
      if (autoplay && !roomAvailable) return false
      const deck = decks[deckId]
      if (earlyReceiver) passage.arrive()
      const saved = passage.current()
      if (!autoplay && atMs === 0 && saved?.pair.to === deckId && saved.pair.toLoad === deck.loadToken &&
          ["armed", "confirmed", "starting"].includes(saved.phase) && deck.trackId === track.id && !deck.el.error && !deck.el.ended) {
        return "unchanged"
      }
      if (deck === earlyReceiver) passage.mixChanged()
      if (state.pendingEntry === deckId) state.cancelEntry?.()
      // Only a silent breather frees a deck that still owns a live set boundary.
      if (!autoplay && sessionDeck() === deckId && !activeBreatherGap()) return false
      if (deckBusy(deckId) || !deck.load(track, atMs, track.opening ? atMs : undefined, {keep: autoplay})) return false
      // Replacing a reserved record withdraws the old timed handoff, even with AUTO on.
      if (!autoplay && saved?.pair.to === deckId) decks[saved.pair.from].waitForTrackEnd = true
      // A fresh load is a fresh instrument — loop off (chips/região avisados),
      // FX neutros, tempo natural. Vale para preload manual também.
      resetDeck(deck)
      // Parked on a verse by hand: a cue the next hint and the natural end keep.
      if (!autoplay && atMs !== (track.opening?.start_ms ?? 0)) deck._cued = true
      if (state.hint && state.hint.deck === deckId) {
        // The DJ overrode the armed preload: the hint must point at what is
        // REALLY on the deck, and the old track's entry point means nothing.
        state.hint = {
          ...state.hint,
          track,
          transition: state.hint.transition && {...state.hint.transition, to_ms: null},
        }
      }
      if (autoplay) {
        // New ownership: whatever an interrupted transition still had
        // scheduled for these decks must not run.
        interruptTransition()
        this.resume()
        setCrossfader(sideOf(deckId))
        startPlatter(deck, atMs, {autoplay})
        startOnFloor(deck)
      } else {
        retryReadyHint(deck)
      }
      return true
    },

    // The revocable lookahead: (re)load the hint's track on the idle deck. A
    // fresh hint for the same boundary simply replaces the preload — this is
    // how a live set edit swaps the next track before the transition fires.
    armHint(hint) {
      if (earlyReceiver) passage.arrive()
      if (hint.source_track_id && state.activeDeck && decks[state.activeDeck].trackId !== hint.source_track_id) return null
      const idle = state.activeDeck === "a" ? "b" : "a"
      const deck = decks[idle]
      if ((state.cancelEntry || deck === earlyReceiver) && deck.trackId === hint.track.id) {
        state.hint = {...hint, deck: idle}
        return idle // a repeated lookahead cannot revoke a start already requested
      }
      // With both records playing, the next one waits for the outgoing deck: only an
      // entry reserved on the deck this hint loads has to give way. The console asks on
      // every frame, so a drop between the two would never land if it gave way as well.
      if (state.pendingEntry === idle && !state.landDrop) state.cancelEntry?.()
      // A jog-held, auto-scratching or scratch-DROP-owned deck is IN THE DJ'S
      // HANDS — loading over it would make the release play a different track
      // than the one scratching. The scratch[].active case is the palette
      // Rasgo/Rebobina killer: right after those fire, the server's next hint
      // arrives while the outgoing deck is still mid-scratch (it looks idle —
      // paused, not audible); loading over it aborted the deferred drop and
      // the incoming deck never started. Dead air, stuck crossfader, frozen
      // scratch visuals. The hint parks as pending and re-arms after the drop.
      state.hintWaiting = deckBusy(idle) ? hint : null
      if (state.hintWaiting) return false
      const atMs = hintPosition(hint)
      const cueMs = hint.transition?.to_ms ?? transportCue(hint.track)
      // WebKit can leave a paused decoded platter's backup at HAVE_CURRENT_DATA.
      // Refresh it once on reuse, retaining the canplay gate and any new DJ cue.
      // A new address, such as the browser's own copy, is worth taking while this one loads.
      const stalled = (deck.resumeFromRecording || deck.src !== hint.track.src) && !deck._cued && !deck.ready()
      if (deck.trackId !== hint.track.id || deck.el.error || deck.el.ended || stalled) {
        resetDeck(deck)
        deck.load(hint.track, atMs, cueMs)
      } else if (!deck._cued) {
        deck._pendingSeekMs = atMs
        deck.cueMs = cueMs
      }
      state.hint = {...hint, deck: idle}
      retryReadyHint(deck)
      return idle
    },

    clearHint() {
      state.hint = state.hintWaiting = null
      if (state.cancelEntry && !state.breatherGap) {
        const from = decks[state.activeDeck]
        state.cancelEntry()
        if (from.ended()) handleEnded(from)
        return
      }
      if (state.breatherGap || state.waitingForNext) {
        const from = decks[state.activeDeck]
        const gap = state.breatherGap
        const originalLoaded = !gap || ownsOutgoing(from, state.transitionToken)
        const final = !originalLoaded || !from.audible()
        interruptTransition()
        if (originalLoaded) {
          settleTransitionParams(from)
          neutralizeIncoming(from, "cut")
        }
        state.firedForTrack = null
        if (final) handleEnded(from, gap?.fromTrackId ?? from.trackId)
      }
    },

    setShowArmed: show.setArmed,
    // Fill a missing tempo without reloading media, retiming an active echo
    // or replacing a DJ-selected tempo when a later analysis completes.
    supplyTempo(trackId, bpm) {
      if (!Number.isFinite(bpm) || bpm <= 0) return
      for (const deck of Object.values(decks)) {
        if (deck.trackId !== trackId || !deck.showTrack || deck.bpm > 0) continue
        deck.bpm = bpm
        deck.showTrack.bpm = bpm
      }
    },
    updateShowMarkers(trackId, markers) {
      for (const deck of Object.values(decks)) {
        if (deck.trackId !== trackId || !deck.showTrack) continue
        deck.showTrack.markers = markers
        show.markersChanged(deck)
      }
    },

    setAuto(on) {
      if (on && !state.autoOn && state.activeDeck) decks[state.activeDeck].waitForTrackEnd = false
      state.autoOn = on
      if (!on && state.breatherGap?.naturalEnding) {
        const endedId = state.breatherGap.fromTrackId
        interruptTransition()
        state.firedForTrack = null
        handleEnded(decks[state.activeDeck], endedId)
      } else if (!on && state.waitingForNext) {
        state.waitingForNext = false
        handleEnded(decks[state.activeDeck])
      }
    },

    // "No ar" for the UI and for manual fires: crossfader side wins when both
    // decks are running.
    rehearsal,
    prepareRehearsalEcho,
    deckMix,
    punchLevel: () => punchLevel,
    canRecallBass: (pair, mix) => bassReady(decks[pair.from], decks[pair.to], mix),
    canMeasureBlend: (pair, mix) => canMeasureBlend(decks[pair.from], decks[pair.to], mix),
    armPassage: (pair, plan, kind, reference) => passage.arm(pair, plan, kind, reference, rehearsal.splices(plan, kind)),
    confirmPassage: passage.confirm,
    setRoomOutputAvailable(available) {
      if (roomAvailable === available) return
      roomAvailable = available
      if (!available) {
        show.cancel()
        // Unplugging can leave a running browser rendering into its default device.
        deviceFeed.disconnect(ctx.destination)
        const gap = activeBreatherGap()
        if (gap && state.cancelEntry) gap.attemptedLoad = null
        state.cancelEntry?.()
        cancelRoomReading()
        programMeter?.stop()
      } else {
        deviceFeed.connect(ctx.destination)
        if (sessionDeck()) programMeter?.start()
      }
      passage.setRoomAvailable(available)
      if (!available) return

      const ended = roomEnd
      roomEnd = null
      const rest = state.breatherGap?.rest, from = decks[state.activeDeck]
      if (ended) handleEnded(ended.deck, ended.trackId, ended.saved)
      else if (state.waitingForNext && from?.ended()) handleEnded(from)
      else if (rest?.overdue) rest.end()
      else if (from && state.hint?.transition && from.positionMs() >= firePoint(autoHint(from).transition, from)) {
        // The ordinary AUTO window passed unheard. Keep this record until its next boundary.
        from._seekGuard = true
      }
    },
    editPassageMix() { passage.mixChanged("draft") },
    clearPassageReadings() {
      programMeter?.cancel()
      cancelRoomReading()
    },
    disarmPassage() {
      const current = passage.current()
      if (current) decks[current.pair.from]._seekGuard = true
      passage.disarm()
    },
    passage: passage.current,
    awaitingNextLoad() {
      const retired = state.rescue
      return !!retired && state.activeDeck === otherId(retired.deck) &&
        decks[retired.deck].loadToken === retired.load && state.hint?.deck !== retired.deck
    },
    audibleDeck: audibleDeckId,
    programDeck,
    sessionDeck,

    // The DJ pressed a transition button: fire it NOW, from the deck the
    // crossfader says is on air, into the other deck. Works with AUTO on or
    // off — the server hears the same transition_started either way.
    fireManual(type) {
      if (!roomAvailable) return {ok: false, reason: "room_unavailable"}
      if (passage.current()) return {ok: false, reason: "passage_reserved"}
      // Double-click guard: two near-simultaneous fires would reverse the
      // transition that just started and double-advance the boundary.
      if (state.lastFireAt && performance.now() - state.lastFireAt < 400) {
        return {ok: false, reason: "too_fast"}
      }
      const fromId = audibleDeckId()
      if (!fromId) return {ok: false, reason: "no_audible"}
      const to = decks[otherId(fromId)]
      if (to.trackId == null) return {ok: false, reason: "empty_target"}
      if (deckHeld(to.id) || deckHeld(fromId)) return {ok: false, reason: "deck_held"}
      if (to.el.error) return {ok: false, reason: "target_error"}
      if (!to.audible() && !to.ready()) return {ok: false, reason: "target_loading"}
      this.resume()
      fireTransition(decks[fromId], to, {type: type, to_ms: null}, "manual", "palette")
      return {ok: true, from: fromId, to: to.id, type}
    },

    // The fire point AUTO is actually watching — engine-clamped against the real
    // media duration, plus any postponement. The countdown and the waveform flag
    // paint THIS number, never the server's (which can disagree on VBR files).
    firePointMs() {
      const hint = state.hint
      const active = state.activeDeck
      if (!hint || !hint.transition || !active || decks[active].waitForTrackEnd) return null
      return firePoint(autoHint(decks[active]).transition, decks[active])
    },

    // "Ainda não!" — push the AUTO fire point forward for this boundary only.
    // Postponed past the end of the track, the `ended` fallback still advances.
    // Durante um respiro, W ESTICA o silêncio (a pista ainda está agradecendo)
    // e devolve o novo restante em ms.
    postponeFire(ms) {
      if (passage.current()) return null
      const gap = state.breatherGap
      if (gap) {
        if (gap.rest.begun) {
          state.cancelEntry?.()
          gap.attemptedLoad = null
        }
        return gap.rest.extend(ms)
      }
      if (this.firePointMs() == null) return null
      state.postponeMs += ms
      return this.firePointMs()
    },

    // "Agora!" — fire the armed hint immediately with its planned type/to_ms
    // (the keyboard cousin of AUTO's own fire; works with AUTO off too).
    // Durante um respiro, T PULA o resto do silêncio: a próxima entra já.
    fireHint() {
      if (!roomAvailable) return {ok: false, reason: "room_unavailable"}
      if (passage.current()) return {ok: false, reason: "passage_reserved"}
      const gap = activeBreatherGap()
      if (gap) {
        gap.rest.end(true)
        return {ok: true, type: "respiro"}
      }
      const hint = state.hint
      const active = state.activeDeck
      if (state.lastFireAt && performance.now() - state.lastFireAt < 400) {
        return {ok: false, reason: "too_fast"}
      }
      if (!hint || !active || !decks[active].audible()) {
        return {ok: false, reason: "no_hint"}
      }
      if (!hintFireable(hint)) return {ok: false, reason: "target_loading"}
      const from = decks[active]
      if (state.firedForTrack === from.trackId) return {ok: false, reason: "too_fast"}
      this.resume()
      const transition = hint.transition || {type: "cut", to_ms: hintPosition(hint)}
      boundaryOnce(from.trackId, () => fireTransition(from, decks[hint.deck], transition, "manual", "hint", hint.set_id))
      return {ok: true, type: transition.type || "cut"}
    },

    cancelTransition,

    playPause(deckId) {
      if (earlyReceiver) passage.arrive()
      const deck = decks[deckId]
      if (jog[deckId].held || autoScratch[deckId]) return // the needle is already under the DJ's hand
      this.resume()
      if (state.cancelEntry && state.pendingEntry === deckId) {
        cancelTransition()
        return
      }
      const latchPreview = deck.cueState === "preview"
      if (!roomAvailable && (latchPreview || (!deck.audible() && !deck.playPending))) return
      deck.cueState = null
      if (!latchPreview && (deck.audible() || deck.playPending)) {
        pauseTransport(deck)
      } else if (deck.el.error && !getDeckAudio(deck.trackId)) {
        // Its file failed while it was silent: nothing will ever start, so nobody may believe it did.
        emit("deckError", {deck: deckId, trackId: deck.trackId, wasPlaying: false})
      } else if (deck.trackId) {
        // Release transition automation and resume at the DJ's live mixer settings.
        interruptTransition({keepPassage: true})
        settleTransitionParams(deck)
        const now = ctx.currentTime
        restoreDeckMix(deck, now)
        deck.dry.gain.linearRampToValueAtTime(1, now + 0.2)
        deck.bass.gain.linearRampToValueAtTime(0, now + 0.15)
        if (!latchPreview || (!deck.audible() && !deck.playPending)) {
          if (!deck.el.error) startPlatter(deck)
          else if (!playCopy(deck)) return emit("deckError", {deck: deckId, trackId: deck.trackId, wasPlaying: false})
        }
        startOnFloor(deck)
      }
    },

    cueButton(deckId, pressed) {
      const deck = decks[deckId]
      if (!pressed) {
        const held = deck.cueState
        deck.cueState = null
        if (held === "preview") {
          deck.pause()
          this.cueTo(deckId, deck.cueMs)
        }
        if (held) releaseDeck(deck)
        return
      }
      if (!deck.trackId || deckHeld(deckId)) return
      passage.mixChanged()
      deck.cueState = "held"
      const atMs = Math.round(deck.platterTime() * 1000)
      if (deck.audible() || deck.playPending) {
        deck.resumeFromRecording = !!deck.entry
        pauseTransport(deck)
        this.cueTo(deckId, deck.cueMs)
      } else if ((deck._cued || deck._pendingSeekMs == null) && Math.abs(atMs - deck.cueMs) > 20) {
        deck.cueMs = atMs
        deck._cued = true
      } else {
        this.resume()
        if (deck.el.error) {
          if (!playCachedCue(deck, deck.clampPosition(deck.cueMs / 1000))) return
          deck.followRecording()
        } else {
          startPlatter(deck, deck.cueMs)
        }
        deck.cueState = "preview"
        deck._cued = true
      }
    },

    cueTo(deckId, ms) {
      const deck = decks[deckId]
      if (deck.trackId == null) return
      leaveBreatherTail(deck, ms)
      placePlatter(deck, ms / 1000)
      const pattern = autoScratch[deckId]
      if (scratch[deckId].active && (jog[deckId].held || pattern)) {
        // Reset the worklet head on a jump; a held pattern also releases at its center.
        const position = deck.clampPosition(ms / 1000) * sr
        scratch[deckId].node.port.postMessage({type: "stop"})
        if (pattern) {
          pattern.center = position
          pattern.groove = scratchGroove(getScratchPcm(deck.trackId), position, sr)
          pattern.stroke = null
          scratch[deckId].pos = position
          schedulePad(deckId)
        } else scratchScrub(deckId, position)
      }
    },

    // Jog físico e de tela: topo segurado = vinil na mão; borda = nudge.
    jogTouch,
    jogTurn,
    startAutoScratch(deckId, pattern) {
      const result = startAutoScratch(deckId, pattern)
      if (result.ok) show.cancel()
      return result
    },
    stopAutoScratch(deckId) {
      if (!autoScratch[deckId]) return
      stopAutoScratch(deckId)
      releaseDeck(decks[deckId])
    },
    setAutoScratchRate,
    scratchReady,
    scratchPosSec,

    // Loops de batida (pads AUTO) e loop manual (in/out/liga/metade).
    beatLoop,
    loopControl,

    loopState(deckId) {
      return {...decks[deckId].loop}
    },

    sync(deckId) {
      show.cancel(decks[deckId])
      passage.arrive()
      return syncTempo(decks[deckId], decks[otherId(deckId)], true)
    },

    setRate(deckId, rate, midiStep = 0) {
      const deck = decks[deckId]
      const next = Math.min(Math.max(rate, 1 - PITCH_RATE_CLAMP), 1 + PITCH_RATE_CLAMP)
      if (midiStep && !handTakes(deckId, next, midiStep, deck.baseRate)) return
      passage.arrive()
      if (reservedMidiJitter(deck.baseRate, next, midiStep) || keepQueuedTempo(deck, next)) return
      const retimed = deck.baseRate !== next
      if (retimed) show.cancel(deck)
      deck.stopBrake?.()
      deck.baseRate = next
      applyRate(deck, "pitch")
      // The pitch fader moved the record against the audio clock, like a seek.
      if (retimed) deck.fx.moved()
    },

    // ── efeitos de performance (coisas que a controladora não tem) ─────────────

    // Filtro bipolar: -1 = afogado no low-pass, 0 = neutro, +1 = só ar (high-pass).
    setFilter(deckId, value) {
      setLiveDeckControl(deckId, "filter", Math.min(Math.max(value, -1), 1), applyFilter)
      decks[deckId].fx.filterMoved()
    },

    // Eco manual: abre o send do delay (já sincronizado ao BPM no load).
    setEchoSend(deckId, value) {
      setLiveDeckControl(deckId, "echo", Math.min(Math.max(value, 0), 1), setManualEcho)
    },

    // "Tom": tilt EQ grave↔agudo. v<0 puxa grave e abafa agudo (quente),
    // v>0 o contrário (brilhante). Nodes próprios — não encosta no bass_swap.
    setTone(deckId, value) {
      setLiveDeckControl(deckId, "tone", Math.min(Math.max(value, -1), 1), applyTone)
    },

    // Efeito de um clique (eco na voz, salão, rádio): arma no próximo ponto da
    // letra ou da grade; um segundo toque cancela. context = {lyrics, gridPhaseMs}.
    oneClickFx(deckId, kind, context) {
      const deck = decks[deckId]
      if (kind === "repete" && context?.move && show.overlaps(deck, context.move)) {
        return {ok: false, reason: "ocupado"}
      }
      return deck.fx.fire(kind, context)
    },

    // Modo VINIL: o pitch passa a mudar a afinação junto com o tempo.
    // O flag persiste por SYNC/freio — só o reset da cadeia (novo load) desliga.
    setVinylMode(deckId, on) {
      const deck = decks[deckId]
      deck.stopBrake?.()
      if (deck.vinylMode !== on) {
        show.cancel(deck)
        passage.mixChanged()
        deck.entry?.setMode(on, deck.playbackRate)
      }
      deck.vinylMode = on
      applyRate(deck, "pitch")
    },

    // Ejeta um deck parado: solta a mídia e zera a cadeia. Recusado no ar.
    eject(deckId) {
      const deck = decks[deckId]
      if (deckBusy(deckId)) return false
      deck.pause()
      deck.loadToken++
      deck.trackId = null
      deck._pendingSeekMs = null
      deck.bpm = null
      deck.durationMs = null
      deck.el.removeAttribute("src")
      deck.el.load()
      retainScratch(deck, null)
      resetDeck(deck)
      if (state.hint && state.hint.deck === deckId) this.clearHint()
      return true
    },

    // PUNCH ("estourado"): abaixa o threshold e sobe o drive juntos — em 0 o
    // compressor não pega nada (transparente), no talo esmaga e engorda.
    setPunch(value) {
      const next = Math.min(1, Math.max(0, value))
      const recalled = passage.arrive()
      if (punchLevel !== next) {
        show.setArmed(false)
        passage.mixChanged()
      }
      punchLevel = punch.set(next)
      if (recalled) emit("punchApplied", {level: punchLevel})
    },

    setCrossfader(pos, midiStep) {
      if (midiStep && !handTakes("crossfader", pos, midiStep, xfade.pos, xfade.goal)) return
      if (Math.abs(pos - xfade.pos) > (midiStep || 0) + Number.EPSILON) show.setArmed(false)
      const open = inTheRoom(), version = faderVersion
      setCrossfader(pos, midiStep)
      if (faderVersion !== version) markTakenOut(open)
    },
    setCrossfaderCurve,
    setDeckLevel,
    setMasterLevel,

    // "Comprimento" das transições, em segundos de referência (o crossfade base).
    // Escala TODAS as transições em volta desse número; aceita valor quebrado.
    setTransitionLength(seconds) {
      const s = Math.min(Math.max(seconds, 1.5), 20)
      state.transitionScale = s / REF_LEN_S
      return s
    },

    // ── headphone cue (PFL) ────────────────────────────────────────────────────

    togglePfl(deckId) {
      cue.on[deckId] = !cue.on[deckId]
      const now = ctx.currentTime
      const g = cue[deckId].gain
      g.cancelScheduledValues(now)
      g.setTargetAtTime(cue.on[deckId] ? 1 : 0, now, 0.01)
      emit("pflState", {...cue.on})
      return cue.on[deckId]
    },

    pflState() {
      return {...cue.on}
    },

    setCueLevel(value) {
      const now = ctx.currentTime
      cue.bus.gain.cancelScheduledValues(now)
      cue.bus.gain.setTargetAtTime(Math.min(Math.max(value, 0), 1.2), now, RAMP.manualFaderTau)
    },

    // The routable phones stream (fallback when the output device is stereo).
    cueStream() {
      return cueStreamDest.stream
    },

    cueMode() {
      return {mode: cue.mode, maxChannels: routedChannels}
    },

    // Point the WHOLE context at another output device (e.g. the controller's
    // 4-channel interface) and rewire main/phones for what it offers.
    async setOutputDevice(deviceId) {
      rehearsal.stop()
      const previous = ctx.sinkId, wasRunning = ctx.state === "running"
      try {
        await ctx.setSinkId(deviceId)
      } catch (error) {
        const needsResume = () => roomAvailable && !mediaEvents.signal.aborted && ctx.state === "suspended" && ctx.sinkId === previous
        // A driver can fail after suspending the renderer. Keep output controls
        // available even if resuming the original room needs another gesture.
        if (wasRunning && needsResume()) {
          ctx.resume().catch(() => { if (needsResume()) emit("roomOutputSuspended") })
        }
        throw error
      }
      if (!mediaEvents.signal.aborted) wireOutputs()
      return this.cueMode()
    },

    stopAll() {
      programMeter?.stop()
      interruptTransition({resumeOutgoing: false}) // no in-flight cleanup may outlive a stop
      decks.a.pause()
      decks.b.pause()
      // Full clean stop: no frozen mid-transition FX, no ghost resume from a
      // jog release, chips/sliders told via the resetChain events.
      for (const d of ["a", "b"]) {
        decks[d].cueState = null
        resetScratch(d, true)
        cancelBend(d)
        resetDeck(decks[d])
      }
      state.activeDeck = null
      state.hint = null
    },

    // Pause without losing state — used when another audio source (o player
    // global) takes over; loads and the armed hint survive. Params settle at
    // their CURRENT values, except what an effect held: pausing gives that back.
    // Resuming via playPause re-sanitizes the chain.
    pauseAll() {
      programMeter?.stop()
      rehearsal.stop()
      interruptTransition({resumeOutgoing: false})
      for (const d of ["a", "b"]) {
        decks[d].cueState = null
        resetScratch(d, true)
        settleTransitionParams(decks[d])
        // Last: pausing releases the deck's effects, and that release must outlive the settle.
        decks[d].pause()
      }
    },

    snapshot() {
      const deckSnap = (deck) => ({
        trackId: deck.trackId,
        posMs: deck.positionMs(),
        durMs: (deck.duration || 0) * 1000,
        playing: deck.audible(),
      })

      return {
        score: show.snapshot(),
        activeDeck: state.activeDeck,
        audibleDeck: audibleDeckId(),
        auto: state.autoOn,
        xfadePos: xfade.pos,
        postponeMs: state.postponeMs,
        hintReady: hintFireable(state.hint),
        // The next boundary is a breather: the outgoing song ends for real (fx_booth echoes its last line).
        breatherNext: state.hint?.transition?.breather === true,
        // A transition is steering the decks: Auto arms nothing until it is over.
        transitioning: transitioning(),
        waitingForNext: state.waitingForNext,
        breatherTail: Boolean(state.breatherGap && !state.breatherGap.rest.begun),
        breather: (() => {
          const gap = activeBreatherGap()
          return gap ? {fromTrackId: gap.fromTrackId, remainingMs: gap.rest.remainingMs()} : null
        })(),
        a: deckSnap(decks.a),
        b: deckSnap(decks.b),
      }
    },

    levels() {
      return {a: decks.a.level(), b: decks.b.level(), master: masterRms()}
    },

    destroy() {
      show.setArmed(false)
      prepareRehearsalEcho()
      programMeter?.stop()
      rehearsal.stop()
      clearTimeout(autoCueTimer)
      mediaEvents.abort()
      interruptTransition({resumeOutgoing: false})
      state.activeDeck = null
      state.hint = null
      xfadeGlide++
      cancelAnimationFrame(xfadeAnim)
      for (const d of ["a", "b"]) {
        decks[d].fx.destroy()
        retainScratch(decks[d], null)
        if (loopTimers[d]) clearInterval(loopTimers[d])
        if (jog[d].decay) clearInterval(jog[d].decay)
        // Scratch timers outlive the hook otherwise (setInterval keeps posting
        // to a torn-down worklet after unmount).
        if (autoScratch[d]) clearInterval(autoScratch[d].timer)
        const node = scratch[d].node
        if (node) {
          node.port.close()
          node.disconnect()
          scratch[d].node = null
          scratch[d].level = null
        }
      }
      decks.a.recordStopped = decks.b.recordStopped = null
      decks.a.pause()
      decks.b.pause()
      for (const track of cueStreamDest.stream.getTracks()) track.stop()
      decks.a.destroyGraph()
      decks.b.destroyGraph()
      const nodes = [
        xfade.a,
        xfade.b,
        scratchMix,
        punch.input,
        punch.compressor,
        punch.output,
        punch.gate,
        master,
        masterAnalyser,
        pfl,
        cue.a,
        cue.b,
        cue.bus,
        ...outputNodes,
      ]
      for (const node of nodes) {
        try {
          node.disconnect()
        } catch (_e) {
          // already disconnected
        }
      }
    },
  }

  function after(seconds, fn) {
    return setTimeout(fn, seconds * 1000)
  }
}
