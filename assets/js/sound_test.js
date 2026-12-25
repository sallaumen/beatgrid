import {pageSounding} from "./keep_playing.js"

// A click unlocks audio in milliseconds; a browser that will not never answers.
const UNLOCK_MS = 2000
const TONE_S = 0.4, GAP_S = 0.25, LEVEL = 0.1

const wait = ms => new Promise(resolve => setTimeout(resolve, ms))

function tone(ctx, pan, at) {
  const oscillator = ctx.createOscillator(), gain = ctx.createGain(), panner = ctx.createStereoPanner()
  oscillator.frequency.value = 440
  panner.pan.value = pan
  gain.gain.setValueAtTime(0, at)
  gain.gain.linearRampToValueAtTime(LEVEL, at + 0.03)
  gain.gain.setValueAtTime(LEVEL, at + TONE_S - 0.05)
  gain.gain.linearRampToValueAtTime(0, at + TONE_S)
  oscillator.connect(gain).connect(panner).connect(ctx.destination)
  oscillator.start(at)
  oscillator.stop(at + TONE_S)
}

// Browsers name the outputs only after a microphone permission, which this test never asks for.
async function outputName(sinkId) {
  try {
    const devices = await navigator.mediaDevices.enumerateDevices()
    const output = devices.find(d => d.kind === "audiooutput" && d.deviceId === (sinkId || "default"))
    return output?.label || null
  } catch {
    return null
  }
}

// The night check's sound test. It answers "played" or "refused"; only the DJ says "heard".
export default {
  mounted() {
    this.onClick = event => { if (event.target.closest("[data-sound-play]")) this.play() }
    this.onDevices = () => this.report("sound_devices_changed", {})
    this.el.addEventListener("click", this.onClick)
    navigator.mediaDevices?.addEventListener("devicechange", this.onDevices)
  },

  destroyed() {
    this.gone = true
    this.el.removeEventListener("click", this.onClick)
    navigator.mediaDevices?.removeEventListener("devicechange", this.onDevices)
    this.ctx?.close().catch(() => {})
  },

  report(event, payload) {
    if (!this.gone) this.pushEvent(event, payload).catch(() => {})
  },

  async play() {
    if (this.ctx) return
    if (pageSounding()) return this.report("sound_refused", {reason: "playing"})
    // Safari unlocks audio only inside the click, so this cannot wait for the server.
    const ctx = this.ctx = new AudioContext()
    try {
      const unlocked = Promise.race([ctx.resume(), wait(UNLOCK_MS)])
      // The booth may be playing in another window, which only the server knows.
      const {playing} = await this.pushEvent("sound_probe", {})
      await unlocked
      if (playing || pageSounding()) return this.report("sound_refused", {reason: "playing"})
      if (ctx.state !== "running") return this.report("sound_refused", {reason: "blocked"})
      const start = ctx.currentTime + 0.05
      tone(ctx, -1, start)
      tone(ctx, 1, start + TONE_S + GAP_S)
      await wait((0.05 + 2 * TONE_S + GAP_S + 0.1) * 1000)
      if (ctx.state !== "running") return this.report("sound_refused", {reason: "blocked"})
      this.report("sound_played", {device: await outputName(ctx.sinkId)})
    } catch {
      this.report("sound_refused", {reason: "blocked"})
    } finally {
      ctx.close().catch(() => {})
      this.ctx = null
    }
  }
}
