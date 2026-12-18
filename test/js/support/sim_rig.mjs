// The REAL engine and effect controller on the simulated audio clock of sim_audio.mjs.
// One clock moves everything: the record, the context and the page timers, in 1 ms steps.
import {SimContext, SimMedia, SimNode} from "./sim_audio.mjs"

let sharedCtx = null

// A stereo "record": a 440 Hz mid with an 880 Hz side, `seconds` long.
export function stereoRecord(seconds = 40, rate = 8000) {
  const left = new Float32Array(rate * seconds), right = new Float32Array(left.length)
  for (let i = 0; i < left.length; i++) {
    const mid = .25 * Math.sin(2 * Math.PI * 440 * i / rate), side = .10 * Math.sin(2 * Math.PI * 880 * i / rate)
    left[i] = mid + side; right[i] = mid - side
  }
  return {sampleRate: rate, length: left.length, duration: seconds, numberOfChannels: 2, getChannelData: ch => ch === 0 ? left : right}
}

// createOneClickFx on a deck whose nodes are simulated. `at(ms)` plays that long.
export async function fxRig(t, {audio = null, pcm = null, rate = 1, sampleRate = 44100, taken = () => false} = {}) {
  const {createOneClickFx} = await import("../../../assets/js/dj/one_click_fx.js")
  t.mock.timers.enable({apis: ["setTimeout", "setInterval"]})
  const ctx = new SimContext({sampleRate})
  const node = type => new SimNode(ctx, type)
  const deck = {
    id: "a", loadToken: 1, bpm: 120, durationMs: 60_000, playing: true, position: 9_000,
    playbackRate: rate, vinylMode: false, el: {playbackRate: rate}, controls: {filter: 0}, loop: {on: false},
    hpf: node("hpf"), lpf: node("lpf"), voice: node("voice"), toneTreble: node("toneTreble"), dry: node("dry"),
    remixOutput: node("remixOutput"), analyser: node("analyser"), input: node("input"),
    audible() { return this.playing },
    positionMs() { return Math.round(this.position) },
  }
  deck.hpf.frequency.intrinsic = 10
  deck.lpf.frequency.intrinsic = 20_000
  deck.voice.gain.intrinsic = 0
  deck.hpf.connect(deck.lpf)
  deck.lpf.connect(deck.voice)
  deck.toneTreble.connect(deck.dry)
  const events = []
  const fx = createOneClickFx(ctx, deck, (_name, payload) => events.push(payload), () => ({db: 0, peaks: []}),
    taken, () => true, () => ({pcm, audio, sampleRate: audio?.sampleRate ?? sampleRate}))
  const at = ms => {
    for (let i = 0; i < ms; i++) {
      if (deck.playing) deck.position += deck.playbackRate
      ctx.advance(0.001)
      t.mock.timers.tick(1)
    }
  }
  return {ctx, deck, events, fx, at}
}

// The engine with two media decks. `run(ms)` plays that long on every clock.
export async function engineRig(t, callbacks = {}) {
  t.mock.timers.enable({apis: ["setTimeout", "setInterval", "Date"], now: 1000})
  t.mock.method(performance, "now", () => Date.now())
  // engine.js keeps ONE AudioContext for the life of the module: so does this rig.
  const ctx = sharedCtx ??= new SimContext({sampleRate: 8000})
  globalThis.window = {AudioContext: function () { return ctx }}
  globalThis.requestAnimationFrame = () => 1
  globalThis.cancelAnimationFrame = () => {}
  const {createEngine} = await import("../../../assets/js/dj/engine.js")
  const a = new SimMedia(), b = new SimMedia()
  const reports = []
  const engine = createEngine({deckElA: a, deckElB: b, callbacks: {oneClickFx: report => reports.push(report), ...callbacks}})
  t.after(() => engine.destroy())
  const track = id => ({id, src: id, duration_ms: 60_000, bpm: 120})
  const run = ms => {
    for (let i = 0; i < ms; i++) {
      for (const el of [a, b]) if (!el.paused && !el.ended) el.currentTime += el.playbackRate / 1000
      ctx.advance(0.001)
      t.mock.timers.tick(1)
    }
    for (const el of [a, b]) if (!el.paused) el.dispatchEvent(new Event("timeupdate"))
  }
  return {ctx, a, b, engine, reports, track, run}
}
