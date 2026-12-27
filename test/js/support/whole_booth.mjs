// The browser half of test/beatgrid_web/live/whole_booth_test.exs: the real console and the
// real engine, on the page the server rendered, with one simulated clock for the records, the
// audio context, the timers and the frames. It reads one JSON command per line and answers with
// what the console told the server and what the room hears. Nothing here makes a sound.
//   node whole_booth.mjs <page.html>      JSDOM_MODULE points at jsdom when it is not installed here
import {readFileSync} from "node:fs"
import {createRequire} from "node:module"
import {createInterface} from "node:readline"
import {SimContext} from "./sim_audio.mjs"

const {JSDOM} = createRequire(import.meta.url)(process.env.JSDOM_MODULE || "jsdom")
const LENGTH_S = 60, STEP_MS = 10, FRAME_MS = 250, LOADS_MS = 40
const page = readFileSync(process.argv[2], "utf8").replace(/<script[\s\S]*?<\/script>|<link[^>]*>/g, "")
const {window} = new JSDOM(page, {url: "http://localhost/discotecagem"}), {document} = window
const $ = id => document.getElementById(id)

// ── one clock ──
let now = 1000, timerId = 0, frameId = 0
const timers = new Map(), frames = new Map()
const later = (fn, ms, every) => { timers.set(++timerId, {fn, due: now + Math.max(ms || 0, 1), every}); return timerId }
const RealDate = Date
class SimDate extends RealDate {
  constructor(...args) { args.length ? super(...args) : super(RealDate.UTC(2026, 11, 24, 12) + now) }
  static now() { return now }
}
const clock = {
  setTimeout: later, clearTimeout: id => timers.delete(id),
  setInterval: (fn, ms) => later(fn, ms, Math.max(ms || 0, 1)), clearInterval: id => timers.delete(id),
  requestAnimationFrame: fn => { frames.set(++frameId, fn); return frameId }, cancelAnimationFrame: id => frames.delete(id),
}
class Observer { observe() {} unobserve() {} disconnect() {} }
performance.now = () => now

// ── the page: layout and drawing answer nothing ──
let online = true, copies = 0
const missing = new Set() // records whose file the browser cannot open
const opens = src => src.startsWith("blob:") || (online && ![...missing].some(id => src.includes(id)))
const devices = Object.assign(new window.EventTarget(), {enumerateDevices: async () => [], getUserMedia: async () => ({getTracks: () => []})})
Object.assign(window, clock, {ResizeObserver: Observer, matchMedia: () => ({matches: false, addEventListener() {}, removeEventListener() {}})})
Object.assign(globalThis, clock, {window, document, Date: SimDate, ResizeObserver: Observer, IntersectionObserver: Observer,
  fetch: async src => opens(src) ? {ok: true, status: 200, blob: async () => src, arrayBuffer: async () => new ArrayBuffer(8)} : {ok: false, status: 404}})
for (const name of ["localStorage", "sessionStorage", "Event", "CustomEvent", "KeyboardEvent", "MouseEvent", "HTMLElement", "Element",
  "Node", "MutationObserver", "AbortController", "AbortSignal"]) globalThis[name] = window[name]
globalThis.getComputedStyle = window.getComputedStyle.bind(window)
Object.defineProperty(globalThis, "navigator", {value: Object.assign(Object.create(window.navigator), {mediaDevices: devices}), configurable: true})
URL.createObjectURL = src => `blob:${src}#${++copies}`
URL.revokeObjectURL = () => {}
const pen = new Proxy({}, {get: (kept, key) => kept[key] ?? (() => ({addColorStop() {}, width: 10, data: new Uint8ClampedArray(4)}))})
window.HTMLCanvasElement.prototype.getContext = () => pen
Object.assign(window.HTMLElement.prototype, {scrollIntoView() {}, setPointerCapture() {}, releasePointerCapture() {}, getAnimations: () => [],
  animate: () => ({finished: Promise.resolve(), cancel() {}, play() {}, pause() {}, addEventListener() {}})})
Object.assign(window.HTMLDialogElement.prototype, {showModal() { this.open = true }, close() { this.open = false }})

const ctx = new SimContext({sampleRate: 8000})
const pcm = Float32Array.from({length: LENGTH_S * 400}, (_, i) => Math.sin(i / 3) * .5)
ctx.decodeAudioData = async () => ({duration: LENGTH_S, length: pcm.length, sampleRate: 400, numberOfChannels: 2, getChannelData: () => pcm})
ctx.setSinkId = async () => {}
window.AudioContext = globalThis.AudioContext = function () { return ctx }

// The page's <audio> elements, on the simulated clock.
const say = (el, ...events) => { for (const name of events) el.dispatchEvent(new window.Event(name)) }
const records = ["dj-audio-a", "dj-audio-b", "dj-cue-audio"].map(id => {
  const el = $(id), sim = {paused: true, ended: false, readyState: 0, currentTime: 0, duration: NaN, playbackRate: 1,
    preservesPitch: true, error: null, seeking: false, srcObject: null}
  for (const key of Object.keys(sim)) Object.defineProperty(el, key, {get: () => sim[key], set: value => { sim[key] = value }})
  // As in the HTML spec: PLAY waits for a file that is still opening and is refused by one that cannot.
  let wanted = null
  const refuse = name => { wanted?.reject(Object.assign(new Error(name), {name})); wanted = null }
  el.load = () => {
    const {src} = el
    refuse("AbortError")
    Object.assign(sim, {paused: true, ended: false, currentTime: 0, readyState: 0, duration: NaN, error: null})
    later(() => {
      if (!src || el.src !== src) return
      if (!opens(src)) {
        sim.error = {code: 4}
        refuse("NotSupportedError")
        return say(el, "error")
      }
      Object.assign(sim, {duration: LENGTH_S, readyState: 4})
      say(el, "loadedmetadata", "durationchange", "canplay", "canplaythrough")
      if (!sim.paused) say(el, "playing")
      wanted?.resolve()
      wanted = null
    }, LOADS_MS)
  }
  el.play = () => {
    if (denyStart) return Promise.reject(new DOMException("Gesture required", "NotAllowedError"))
    if (sim.error) return Promise.reject(Object.assign(new Error("NotSupportedError"), {name: "NotSupportedError"}))
    if (sim.ended) sim.currentTime = 0
    sim.paused = sim.ended = false
    say(el, "play")
    if (sim.readyState < 3) return new Promise((resolve, reject) => { wanted = {resolve, reject} })
    say(el, "playing")
    return Promise.resolve()
  }
  el.pause = () => { refuse("AbortError"); if (!sim.paused) { sim.paused = true; later(() => say(el, "pause"), 1) } }
  el.setSinkId = async () => {}
  return {el, sim}
})

// ── the console, with a socket the test can cut ──
const {DjConsole} = await import("../../../assets/js/dj/console.js")
const handlers = {}, errors = []
let pushes = []
const hook = Object.assign(Object.create(DjConsole), {
  el: $("dj-console"),
  handleEvent(name, fn) { handlers[name] = fn },
  pushEvent(name, payload) {
    if (!online) return Promise.reject(new Error("no server"))
    pushes.push([name, payload ?? {}])
    return Promise.resolve({})
  },
})
process.on("unhandledRejection", error => errors.push(String(error?.stack || error)))
const settle = async () => { for (let i = 0; i < 12; i++) await null }

let silentMs = 0, longestSilenceMs = 0
async function play(ms) {
  for (let t = 0; t < ms; t += STEP_MS) {
    now += STEP_MS
    ctx.advance(STEP_MS / 1000)
    for (const {el, sim} of records) {
      if (sim.paused || !sim.duration) continue
      sim.currentTime = Math.min(sim.currentTime + STEP_MS / 1000 * sim.playbackRate, sim.duration)
      if (sim.currentTime === sim.duration) { sim.ended = sim.paused = true; say(el, "pause", "ended") }
    }
    for (const [id, timer] of [...timers]) {
      if (timer.due > now) continue
      if (timer.every) timer.due = now + timer.every
      else timers.delete(id)
      timer.fn()
    }
    await settle()
    if (now % FRAME_MS < STEP_MS) {
      for (const {el, sim} of records) if (!sim.paused) say(el, "timeupdate")
      const due = [...frames.values()]
      frames.clear()
      for (const paint of due) paint(now)
      await settle()
    }
    // A record behind a closed fader runs, and the room hears nothing.
    silentMs = hook.engine.programDeck() ? 0 : silentMs + STEP_MS
    longestSilenceMs = Math.max(longestSilenceMs, silentMs)
  }
}

// ── what a hand, a cable or a disk does ──
const active = () => hook.engine.snapshot().activeDeck
const click = el => el?.dispatchEvent(new window.MouseEvent("click", {bubbles: true, cancelable: true, detail: 1}))
const breakFile = deck => {
  const el = deck && $("dj-audio-" + deck)
  if (!el?.src) return
  el.error = {code: 3}
  say(el, "error")
  if (opens(el.src)) el.error = null // a lost file keeps its error, and PLAY says so
}
let denyStart = false
const gestures = {
  denyStart: on => {
    denyStart = on
    // A decoded start can sound even though its native backup was refused.
    if (on) delete ctx.decodeAudioData
  },
  play: which => click($("dj-play-" + (which === "active" ? active() || "a" : active() === "a" ? "b" : "a"))),
  key: key => document.body.dispatchEvent(new window.KeyboardEvent("keydown", {key, bubbles: true, cancelable: true})),
  seek: seconds => { if (active()) $("dj-audio-" + active()).currentTime = seconds },
  cueAt: ms => hook.engine.cueTo(active(), ms),
  fader: value => { $("dj-xfader").value = value; say($("dj-xfader"), "input") },
  fire: n => { const buttons = [...document.querySelectorAll("#dj-transitions [data-dj-fire]")]; click(buttons[n % buttons.length]) },
  jog: () => {
    for (const pressed of active() ? [true, false] : []) {
      window.dispatchEvent(new window.CustomEvent("dj:midi", {detail: {type: "jog_touch", deck: active(), pressed, inputTime: now}}))
    }
  },
  noCopies: () => { delete ctx.decodeAudioData },
  breakOnAir: () => breakFile(active()), breakIdle: () => breakFile(active() === "a" ? "b" : "a"),
  lose: id => missing.add(id),
  click: event => click(document.querySelector({auto: "[data-dj-auto]", loop: "#dj-set-loop"}[event] ?? `[phx-click="${event}"]`)),
  cut: () => { online = false; hook.disconnected() }, back: () => { online = true; hook.reconnected() },
  // Nobody walks away with the record on air behind a closed fader.
  handsOff: () => {
    if (hook.engine.sessionDeck() && !hook.engine.programDeck()) gestures.fader(50)
    silentMs = longestSilenceMs = 0
  },
}

function heard() {
  const snap = hook.engine.snapshot(), deck = hook.engine.sessionDeck(), {next} = hook.session
  const onAir = hook.session.report(snap, deck).playing_track_id
  return {
    on_air: onAir, follows: next?.source_track_id ?? null, reserve: hook.reserve.after(onAir)?.track.id ?? null,
    playing: !!deck, active: snap.activeDeck, a: snap.a.trackId, b: snap.b.trackId,
    sounding: ["a", "b"].filter(id => hook.engine.decks[id].audible()).map(id => snap[id].trackId),
    next: next?.track.id ?? null, auto: snap.auto, loop: hook.storedLoop(),
    passing: !!snap.transitioning, longest_silence_ms: longestSilenceMs,
  }
}
function answer() {
  process.stdout.write(JSON.stringify({pushes, heard: heard(), errors}) + "\n")
  pushes = []
}

hook.mounted()
await play(20)
answer()
for await (const line of createInterface({input: process.stdin})) {
  const [kind, name, value] = JSON.parse(line)
  try {
    if (kind === "server") handlers[name]?.(value)
    if (kind === "do") gestures[name](value)
    await play(kind === "play" ? name : STEP_MS)
  } catch (error) { errors.push(String(error?.stack || error)) }
  answer()
}
process.exit(0)
