import assert from "node:assert/strict"
import test from "node:test"
import {cueChorus} from "../../assets/js/dj/chorus_entry.js"
import {paintDeckStatus} from "../../assets/js/dj/deck_status.js"
import {createEngine} from "../../assets/js/dj/engine.js"
import {getDeckAudio, loadPeaks, pendingAudioDecode} from "../../assets/js/dj/waveform.js"
import {watchRoomOutput} from "../../assets/js/dj/outputs.js"
import {audioClock} from "./fixtures/audio_clock.mjs"

// Media events and the clock are controlled independently: decoding can stall
// while wall time advances, and canplay can arrive after a stop or a new hint.
class Media extends EventTarget {
  paused = true
  ended = false
  readyState = 3
  currentTime = 0
  duration = 60
  playbackRate = 1
  plays = 0
  load() { this.ended = false; this.currentTime = 0 }
  removeAttribute(name) { delete this[name] }
  play() { this.plays++; this.paused = false; this.ended = false; return Promise.resolve() }
  pause() { this.paused = true }
  at(seconds) { this.currentTime = seconds; this.dispatchEvent(new Event("timeupdate")) }
  end() {
    this.currentTime = this.duration
    this.paused = this.ended = true
    this.dispatchEvent(new Event("ended"))
  }
  ready() { this.readyState = 3; this.dispatchEvent(new Event("canplay")) }
}

class Param {
  value = 1
  setValueAtTime(value) { this.value = value }
  linearRampToValueAtTime(value) { this.value = value }
  exponentialRampToValueAtTime(value) { this.value = value }
  setTargetAtTime(value) { this.value = value }
  cancelScheduledValues() {}
}

class AudioNodeStub {
  constructor() {
    for (const name of ["gain", "frequency", "Q", "delayTime", "threshold", "ratio", "knee", "attack", "release"]) {
      this[name] = new Param()
    }
  }
  connect() {}
  disconnect() {}
}

class Context extends EventTarget {
  currentTime = 0
  destination = {maxChannelCount: 2}
  sampleRate = 8000
  audioWorklet = {addModule: async () => {}}
  createChannelMerger() { return new AudioNodeStub() }
  createChannelSplitter() { return new AudioNodeStub() }
  createMediaElementSource() { return new AudioNodeStub() }
  createBiquadFilter() { return new AudioNodeStub() }
  createConstantSource() { return Object.assign(new AudioNodeStub(), {offset: new Param(), start() {}, stop() {}}) }
  createBufferSource() { return Object.assign(new AudioNodeStub(), {playbackRate: new Param(), start() {}, stop() {}}) }
  createMediaStreamDestination() {
    const track = {readyState: "live", stop() { this.readyState = "ended" }}
    return Object.assign(new AudioNodeStub(), {stream: {getTracks: () => [track]}})
  }
  createDynamicsCompressor() { return new AudioNodeStub() }
  createGain() { return new AudioNodeStub() }
  createAnalyser() { return new AudioNodeStub() }
  createDelay() { return new AudioNodeStub() }
}

function waveformLabel(engine, id) {
  const readout = {dataset: {}}
  paintDeckStatus(readout, engine.decks[id], engine.scratchPosSec(id))
  return readout.textContent
}

function booth(t, callbacks = {}, firstTrackId = "one") {
  t.mock.timers.enable({apis: ["setTimeout", "setInterval", "Date"], now: 1000})
  t.mock.method(performance, "now", () => Date.now())
  globalThis.window = {AudioContext: Context}
  globalThis.requestAnimationFrame = () => 1
  globalThis.cancelAnimationFrame = () => {}
  const a = new Media(), b = new Media()
  const advances = [], ends = []
  const engine = createEngine({deckElA: a, deckElB: b, callbacks: {
    transitionStarted: event => advances.push(event),
    trackEnded: event => ends.push(event),
    ...callbacks
  }})
  t.after(() => engine.destroy())
  const track = id => ({id, src: id, duration_ms: 60_000, bpm: 120})
  engine.loadDeck("a", track(firstTrackId), {autoplay: true})
  engine.setAuto(true)
  const hint = (transition, id = "two", setId) => engine.armHint({track: track(id), transition, set_id: setId})
  const breath = {type: "echo", breather: true, from_ms: 56_000, to_ms: 500, gap_ms: 2500}
  return {a, b, engine, hint, breath, advances, ends, tick: ms => t.mock.timers.tick(ms)}
}

async function scratchBooth(t, ids, channels = 1, callbacks = {}, beforeDecode) {
  const commands = [], scratchLevels = []
  globalThis.AudioWorkletNode = class extends AudioNodeStub {
    constructor(_ctx, name) { super(); this.name = name }
    connect(node) { if (this.name === "scratch-processor") scratchLevels.push(node.gain) }
    port = {postMessage: message => {
      commands.push(message)
      if (message?.type === "pattern" && message.token != null) {
        setTimeout(() => this.port.onmessage?.({data: {type: "finished", token: message.token}}),
          (message.end - message.start) * 1000)
      }
    }, close() {}}
  }
  t.after(() => { delete globalThis.AudioWorkletNode })
  const rig = booth(t, callbacks)
  beforeDecode?.(rig)
  t.mock.method(globalThis, "fetch", async () => new Response(new ArrayBuffer(0)))
  const samples = new Float32Array(8 * 8000)
  for (const id of [ids].flat()) {
    await loadPeaks(id, id, {decodeAudioData: async () => ({
      length: samples.length, sampleRate: 8000, duration: 8, numberOfChannels: channels, getChannelData: () => samples
    })})
  }
  return {...rig, commands, scratchLevels}
}

async function showBooth(t, id, callbacks = {}) {
  const rig = booth(t, callbacks)
  const {engine} = rig
  const level = new Float32Array(60_000).fill(.25)
  t.mock.method(globalThis, "fetch", async () => new Response(new ArrayBuffer(0)))
  await loadPeaks(id, id, {decodeAudioData: async () => ({
    duration: 60, sampleRate: 1000, length: level.length, numberOfChannels: 1, getChannelData: () => level
  })})
  engine.stopAll()
  engine.loadDeck("a", {id, src: id, bpm: 120, markers: [{type: "cue", source: "auto", ms: 30_000, role: "repeated_section", repeat_ms: 51_000}]}, {autoplay: true})
  const clock = engine.ctx.currentTime
  t.after(() => { engine.ctx.currentTime = clock })
  const advance = (ms, position) => {
    engine.ctx.currentTime = clock + ms / 1000
    rig.a.at(position)
  }
  return {...rig, advance, score: () => engine.snapshot().score}
}

function automaticRepeat(fromMs, protectUntilMs) {
  return {move: {id: "repete@" + fromMs, fromMs, landMs: fromMs + 2000, sliceBeats: 2, protectUntilMs}}
}

test("Show already on the audio clock keeps its section when Auto requests Repete", async t => {
  const {engine, advance, score} = await showBooth(t, "show-first")
  getDeckAudio("show-first").getChannelData(0).fill(.05, 30_000)
  engine.setShowArmed(true)
  advance(0, 28.8)
  assert.equal(score().events[0].kind, "beat_tuck")
  assert.deepEqual(engine.oneClickFx("a", "repete", automaticRepeat(29_500)), {ok: false, reason: "ocupado"})
  assert.equal(engine.decks.a.fx.state("repete"), "off")
  advance(1100, 29.9)
  assert.equal(score().events[0].status, "active")
  advance(1250, 30.05)
  assert.equal(score().events[0].status, "played")
})

for (const fromMs of [26_000, 28_000]) {
  test(`Show yields to Repete at ${fromMs} through the original bar before the chorus`, async t => {
    const {engine, advance, score, tick} = await showBooth(t, "repeat-first-" + fromMs)
    const {ctx} = engine, {a} = engine.decks
    const original = ctx.createConstantSource
    const audio = audioClock(ctx)
    t.after(() => { ctx.createConstantSource = original })
    advance(0, fromMs / 1000 - 1)
    assert.equal(engine.oneClickFx("a", "repete", automaticRepeat(fromMs, 30_000)).ok, true)
    engine.setShowArmed(true)
    assert.deepEqual(score().events, [], "the protected passage cannot advertise a competing Show")
    advance(850, fromMs / 1000 - .15)
    tick(850)
    assert.equal(a.fx.state("repete"), "on")
    audio(28_800 - fromMs + 150)
    advance(29_800 - fromMs, 28.8)
    assert.equal(a.fx.state("repete"), fromMs === 26_000 ? "off" : "on")
    advance(30_200 - fromMs, 29.2)
    assert.deepEqual(score().events, [], "the last bar stays original even after Repete has completed")
    engine.cueTo("a", 24_000)
    advance(35_000 - fromMs, 28.8)
    tick(80) // the cached voice follows the audio clock after the seek
    advance(35_400 - fromMs, 29.2)
    tick(80)
    assert.equal(score().events[0]?.status, "active", "a fresh pass has no stale reservation")
  })
}

test("cancelling an armed Repete returns its slot to Show without disturbing a later block", async t => {
  const {engine, advance, score} = await showBooth(t, "show-released")
  advance(0, 25)
  const repeat = automaticRepeat(26_000, 30_000)
  assert.equal(engine.oneClickFx("a", "repete", repeat).state, "armed")
  engine.setShowArmed(true)
  assert.deepEqual(engine.oneClickFx("a", "repete", repeat), {ok: false, reason: "ocupado"})
  assert.deepEqual(score().events, [], "a duplicate request never cancels the original")
  assert.equal(engine.oneClickFx("a", "repete", {}).state, "off")
  advance(3800, 28.8)
  assert.equal(engine.oneClickFx("a", "repete", automaticRepeat(30_000)).state, "armed")
  advance(4200, 29.2)
  assert.equal(score().events[0]?.status, "active")
})

test("Show is opt-in and reports a performed gesture once, even after the DJ rewinds", async t => {
  const settled = []
  const {engine, advance, score} = await showBooth(t, "show-performance", {showSettled: e => settled.push(e)})
  assert.deepEqual(score(), {armed: false, awaitingAudio: false, trackId: "show-performance", positionMs: 0, events: []})
  engine.setShowArmed(true)
  assert.deepEqual(score().events.map(e => e.status), ["upcoming"])
  advance(0, 28.8)
  advance(350, 29.15)
  assert.equal(score().events[0].status, "active")
  advance(1250, 30.05)
  assert.deepEqual(score().events.map(e => e.status), ["played"])
  engine.cueTo("a", 24_000)
  advance(1350, 24.1)
  assert.deepEqual(score().events.map(e => e.status), ["played"])
  assert.deepEqual(settled.map(e => [e.trackId, e.deck, e.kind, e.atMs, e.status]),
    [["show-performance", "a", "bass_lift", 29_000, "played"]])
})

test("live mixer takeover releases the effect and keeps the DJ's settings until Show is rearmed", async t => {
  const {engine, advance, score} = await showBooth(t, "show-takeover")
  engine.setShowArmed(true)
  engine.setFilter("b", .2)
  assert.equal(score().armed, true)
  advance(0, 28.8)
  advance(400, 29.2)
  engine.setFilter("a", .3)
  assert.equal(score().armed, false)
  assert.deepEqual(score().events.map(e => e.status), ["interrupted"])
  assert.equal(engine.deckMix("a").filter, .3)
  assert.equal(engine.decks.a.bass.gain.value, 0)
  advance(2000, 30.8)
  assert.deepEqual(score().events.map(e => e.status), ["interrupted"])
})

test("closing the master before an FX attack cancels it even if the room reopens before the next tick", async t => {
  const settled = []
  const {engine, advance, score} = await showBooth(t, "show-master", {showSettled: event => settled.push(event)})
  engine.setShowArmed(true)
  advance(0, 28.95)
  engine.setMasterLevel(0)
  engine.ctx.currentTime += .075
  engine.setMasterLevel(1)
  advance(1150, 30.1)
  assert.deepEqual(settled, [])
  assert.deepEqual(score().events, [])
  assert.equal(score().armed, true)
})

test("an FX attack cannot be scheduled into a master fader still ramping down to silence", async t => {
  const settled = []
  const {engine, advance} = await showBooth(t, "show-muted", {showSettled: event => settled.push(event)})
  engine.setShowArmed(true)
  // A real AudioParam keeps its current value when an exponential target is set.
  t.mock.method(Param.prototype, "setTargetAtTime", function() {})
  engine.setMasterLevel(0)
  advance(0, 28.95)
  engine.ctx.currentTime += .075
  engine.setMasterLevel(1)
  advance(1150, 30.1)
  assert.deepEqual(settled, [])
})

test("a pending envelope cannot play through a pause, a later seek, or a replacement load", async t => {
  const settled = []
  const {engine, advance, score} = await showBooth(t, "show-pause", {showSettled: e => settled.push(e)})
  engine.setShowArmed(true)
  advance(0, 28.9)
  engine.playPause("a")
  assert.deepEqual(score().events, [])
  engine.cueTo("a", 31_000)
  advance(2500, 31)
  assert.deepEqual(score().events, [])
  engine.loadDeck("a", {id: "replacement", src: "replacement", bpm: 128}, {autoplay: true})
  assert.equal(settled.length, 0)
  assert.equal(score().trackId, "replacement")
  assert.deepEqual(score().events, [])
})

test("a stalled clock and a seek across the entire cue cannot manufacture a completed effect", async t => {
  const {engine, a, advance, score} = await showBooth(t, "show-stall")
  engine.setShowArmed(true)
  advance(0, 28.75)
  engine.ctx.currentTime += 2
  a.currentTime = 41
  a.dispatchEvent(new Event("seeking"))
  assert.deepEqual(score().events, [])
})

test("an edited section immediately withdraws the previous plan and keeps comparable marker updates idempotent", async t => {
  const {engine, advance, score} = await showBooth(t, "show-edit")
  engine.setShowArmed(true)
  advance(0, 28.8)
  const cue = {ms: 30_000, type: "cue", source: "auto", role: "repeated_section", repeat_ms: 51_000}
  engine.updateShowMarkers("show-edit", [cue])
  advance(300, 29.1)
  assert.deepEqual(score().events.map(e => e.status), ["active"])
  engine.updateShowMarkers("show-edit", [{...cue, ms: 40_000}])
  assert.deepEqual(score().events.map(e => [e.endMs, e.status]), [[30_000, "interrupted"], [40_000, "upcoming"]])
})

test("autoplay from a saved position follows the cached recording when the media clock stalls", async t => {
  const id = "recorded-show-start"
  const {engine, b} = await scratchBooth(t, id, 2)
  const now = engine.ctx.currentTime
  t.after(() => { engine.ctx.currentTime = now })
  assert.ok(engine.loadDeck("b", {id, src: id}, {autoplay: true, atMs: 2750}))
  engine.ctx.currentTime = now + 0.125
  assert.equal(engine.snapshot().b.posMs, 2875)
  assert.equal(b.plays, 1)
})

function coldStart(t, id, callbacks) {
  const {engine, b} = booth(t, callbacks)
  const response = Promise.withResolvers()
  const clip = new Float32Array(8 * engine.ctx.sampleRate)
  t.mock.method(globalThis, "fetch", () => response.promise)
  engine.ctx.decodeAudioData = async () => ({
    length: clip.length, duration: 8, sampleRate: engine.ctx.sampleRate,
    numberOfChannels: 1, getChannelData: () => clip,
  })
  t.after(() => { delete engine.ctx.decodeAudioData })
  async function finish(ok = true) {
    const ready = pendingAudioDecode(id)
    assert.ok(ready, "the gesture requested the shared waveform decode")
    response.resolve(new Response(new ArrayBuffer(1), {status: ok ? 200 : 404}))
    if (ok) await ready
    else await assert.rejects(ready)
  }
  return {engine, b, track: {id, src: id}, finish}
}

for (const gesture of ["autoplay", "preloaded PLAY", "held CUE", "armed PLAY"]) {
  test(`a cold ${gesture} starts the first audible frame from the selected recording offset`, async t => {
    const {engine, b, track, finish} = coldStart(t, "cold-start-" + gesture)
    if (gesture === "armed PLAY") engine.armHint({track, transition: {to_ms: 2750}})
    else engine.loadDeck("b", track, {atMs: 2750, autoplay: gesture === "autoplay"})
    if (gesture === "held CUE") engine.cueButton("b", true)
    else if (gesture !== "autoplay") engine.playPause("b")
    assert.equal(b.plays, 0, "the imprecise native seek must stay silent")
    assert.equal(engine.decks.b.playPending, true)
    await finish()
    assert.ok(engine.decks.b.entry)
    assert.equal(engine.snapshot().b.posMs, 2750)
    assert.equal(b.plays, 1, "the native backup follows the recording")
  })
}

test("a record stopped before it could sound says its deck is free", t => {
  const freed = []
  const {engine, b, track} = coldStart(t, "stopped-while-opening", {deckFreed: e => freed.push(e.deck)})
  engine.loadDeck("b", track, {atMs: 2750, autoplay: true})
  assert.equal(engine.decks.b.playPending, true)
  freed.length = 0
  engine.playPause("b")
  t.mock.timers.tick(1)
  assert.equal(b.plays, 0, "its media never started, so it has no pause to report")
  assert.deepEqual(freed, ["b"])
})

test("releasing a cold CUE prevents its late decode from playing a replacement", async t => {
  const {engine, b, track, finish} = coldStart(t, "release-cold-cue")
  engine.loadDeck("b", track, {atMs: 2750})
  engine.cueButton("b", true)
  const decoding = finish()
  engine.cueButton("b", false)
  assert.ok(engine.loadDeck("b", {id: "replacement", src: "replacement"}))
  await assert.rejects(decoding)
  assert.equal(b.plays, 0)
  assert.equal(engine.decks.b.playPending, false)
})

test("a hand move while the first PLAY decodes replaces the original offset", async t => {
  const {engine, track, finish} = coldStart(t, "move-cold-cue")
  engine.loadDeck("b", track, {atMs: 2750, autoplay: true})
  engine.cueTo("b", 3500)
  await finish()
  assert.ok(engine.decks.b.entry)
  assert.equal(engine.snapshot().b.posMs, 3500)
})

test("a failed waveform decode preserves native playback for a playable record", async t => {
  const {engine, b, track, finish} = coldStart(t, "native-backup-on-decode-error")
  engine.loadDeck("b", track, {atMs: 2750, autoplay: true})
  await finish(false)
  assert.equal(engine.decks.b.playPending, false)
  assert.equal(b.currentTime, 2.75)
  assert.equal(b.plays, 1)
})

for (const [fromId, mode] of [["a", "auto"], ["b", "manual"]]) {
  test(`the ${mode} cut from ${fromId} starts the cached stereo recording at its actual cue`, async t => {
    const id = "recorded-cut-" + fromId
    const {engine, a, b, hint} = await scratchBooth(t, id, 2)
    const toId = fromId === "a" ? "b" : "a", from = fromId === "a" ? a : b
    if (fromId === "b") {
      engine.stopAll()
      engine.loadDeck(fromId, {id: "out", src: "out"}, {autoplay: true})
    }
    hint({type: "cut", from_ms: 48_000, to_ms: 1500}, id)
    if (mode === "manual") {
      engine.cueTo(toId, 2750)
      engine.setVinylMode(toId, true)
      engine.setRate(toId, 1.06)
    }
    const rate = mode === "manual" ? 1.06 : 1
    const expected = mode === "manual" ? 2.75 : 1.5
    const started = []
    const create = engine.ctx.createBufferSource.bind(engine.ctx)
    t.mock.method(engine.ctx, "createBufferSource", () => {
      const source = create()
      source.start = (when, offset) => started.push({when, offset, rate: source.playbackRate.value, channels: source.buffer.numberOfChannels})
      return source
    })
    const now = engine.ctx.currentTime
    if (mode === "manual") assert.equal(engine.fireManual("cut").ok, true)
    else from.at(48)
    await Promise.resolve()
    assert.deepEqual(started, [{when: now, offset: expected, rate, channels: 2}])
    engine.ctx.currentTime = now + 0.125
    assert.equal(engine.snapshot()[toId].posMs, Math.round((expected + 0.125 * rate) * 1000))
    engine.ctx.currentTime = now
  })
}

for (const [i, type] of ["bass_swap", "crossfade", "fade", "echo", "filter", "lowpass"].entries()) {
  test(`${type} plays the cached incoming cue when the native clock stops after play`, async t => {
    const id = "stalled-cue-" + type
    const {engine, a, b, hint, advances} = await scratchBooth(t, id, 2)
    const toId = i % 2 ? "a" : "b"
    const from = toId === "b" ? a : b
    if (toId === "a") {
      engine.stopAll()
      engine.loadDeck("b", {id: "out", src: "out", bpm: 120}, {autoplay: true})
    }
    hint({type, from_ms: 48_000, to_ms: 740}, id)
    if (i % 2) {
      engine.cueTo(toId, 1880)
      assert.equal(engine.fireManual(type).ok, true)
    } else from.at(48)
    await Promise.resolve()
    const cue = i % 2 ? 1880 : 740
    assert.equal(engine.decks[toId].el.currentTime, cue / 1000)
    const now = engine.ctx.currentTime
    engine.ctx.currentTime = now + 0.4
    assert.equal(engine.decks[toId].positionMs(), cue + 400)
    engine.ctx.currentTime = now
    assert.equal(advances.length, 1)
    assert.equal(advances[0].type, type)
  })
}

test("ordinary transitions keep the accepted native entry if its cached source cannot start", async t => {
  const id = "declined-warm-effect"
  const {engine, hint, b, advances} = await scratchBooth(t, id)
  hint({type: "bass_swap", from_ms: 48_000, to_ms: 740}, id)
  t.mock.method(engine.ctx, "createBufferSource", () => { throw Error("audio allocation refused") })
  engine.fireManual("bass_swap")
  await Promise.resolve()
  b.at(1.35)
  assert.equal(engine.decks.b.positionMs(), 1350)
  assert.equal(engine.decks.b.audible(), true)
  assert.equal(engine.decks.b.mediaGain.gain.value, 1)
  assert.deepEqual(advances.map(e => e.type), ["bass_swap"])
})

test("a breather keeps its silence and then plays the cached cue if the native clock stalls", async t => {
  const id = "stalled-breather-cue"
  const {engine, a, b, hint, breath, advances, tick} = await scratchBooth(t, id)
  hint(breath, id)
  a.end()
  tick(2499)
  assert.equal(b.plays, 0)
  assert.equal(engine.decks.b.entry, null)
  tick(1)
  await Promise.resolve()
  const now = engine.ctx.currentTime
  engine.ctx.currentTime = now + .5
  assert.equal(engine.decks.b.positionMs(), 1000)
  engine.ctx.currentTime = now
  assert.equal(b.currentTime, .5)
  assert.deepEqual(advances.map(e => e.toTrackId), [id])
})

test("a set rehearsal waits for the retired deck to receive its next track", async t => {
  const {engine, hint, a, tick} = booth(t)
  hint({type: "crossfade", from_ms: 48_000})
  assert.equal(engine.awaitingNextLoad(), false)
  a.at(48)
  await Promise.resolve()
  assert.equal(engine.awaitingNextLoad(), true)
  assert.equal(hint(null, "three"), false)
  tick(10_000)
  assert.equal(engine.awaitingNextLoad(), true, "the retired track is still on the platter")
  assert.equal(hint(null, "three"), "a")
  assert.equal(engine.awaitingNextLoad(), false)
})

test("a cold native cut keeps the outgoing signal through its fader ramp, including a musical rest", async t => {
  const {engine, a, b, hint, tick, advances} = booth(t)
  hint({type: "cut", from_ms: 48_000}, "no-decoded-stereo")
  a.at(48)
  await Promise.resolve()
  assert.equal(engine.sessionDeck(), "b")
  assert.equal(a.paused, false)
  assert.equal(b.paused, false)
  tick(200)
  assert.equal(a.paused, false)
  tick(100)
  assert.equal(a.paused, true)
  assert.equal(advances.length, 1)
})

for (const fromId of ["a", "b"]) {
  test(`an incoming track ending inside the cut from ${fromId} finishes the correct track`, async t => {
    const {engine, a, b, hint, tick, ends} = booth(t)
    const from = fromId === "a" ? a : b
    const to = fromId === "a" ? b : a
    if (fromId === "b") {
      engine.stopAll()
      engine.loadDeck("b", {id: "out", src: "out"}, {autoplay: true})
    }
    hint({type: "cut", from_ms: 48_000, to_ms: 59_950}, "short-entry")
    from.at(48)
    await Promise.resolve()
    tick(50)
    to.end()
    tick(250)
    assert.deepEqual(ends.map(event => event.trackId), ["short-entry"])
    assert.equal(engine.sessionDeck(), null)
  })
}

test("the old cut timer leaves a rescued deck playing at the manual fader position", async t => {
  const {engine, a, b, hint, tick, ends} = booth(t)
  hint({type: "cut", from_ms: 48_000, to_ms: 59_950})
  a.at(48)
  await Promise.resolve()
  engine.setCrossfader(0.36)
  engine.playPause("b")
  b.end()
  tick(250)
  assert.equal(engine.sessionDeck(), "a")
  assert.equal(a.paused, false)
  assert.equal(engine.snapshot().xfadePos, 0.36)
  assert.deepEqual(ends, [])
})

test("a cut between two running decks never restarts the receiving recording from its old cue", async t => {
  const {engine, a, b, hint, tick} = await scratchBooth(t, "already-spinning", 2)
  hint({type: "cut", to_ms: 1500}, "already-spinning")
  engine.playPause("b")
  b.at(4.75)
  const starts = t.mock.method(engine.ctx, "createBufferSource")
  assert.equal(engine.fireManual("cut").ok, true)
  assert.equal(b.currentTime, 4.75)
  assert.equal(b.plays, 1)
  assert.equal(starts.mock.callCount(), 0)
  tick(10)
  assert.equal(a.paused, true)
  assert.equal(b.paused, false)
})

function pendingCut(t, fromId = "a", callbacks = {}, type = "cut") {
  const rig = booth(t, callbacks)
  const {engine} = rig
  if (fromId === "b") {
    engine.stopAll()
    engine.loadDeck("b", {id: "one", src: "one", duration_ms: 60_000}, {autoplay: true})
  }
  const toId = fromId === "a" ? "b" : "a"
  const from = rig[fromId], to = rig[toId]
  const next = {type, from_ms: 48_000, to_ms: 1500}
  rig.hint(next)
  const attempts = []
  const play = Promise.withResolvers()
  t.mock.method(to, "play", () => {
    attempts.push(to.currentTime)
    // HTMLMediaElement may clear paused before playback actually starts.
    to.paused = false
    return play.promise
  })
  from.at(48)
  return {...rig, fromId, toId, from, to, next, play, attempts}
}

test("a revised marker changes the AUTO window and entry while the same records stay loaded", async t => {
  const {engine, a, b, hint, advances} = booth(t)
  hint({type: "cut", from_ms: 48_000, to_ms: 7500})
  const load = engine.decks.b.loadToken
  hint({type: "cut", from_ms: 51_000, to_ms: 250})
  a.at(48)
  assert.equal(b.plays, 0)
  a.at(51)
  await Promise.resolve()
  assert.equal(engine.decks.b.loadToken, load)
  assert.equal(b.currentTime, 0.25)
  assert.equal(advances.length, 1)
})

test("a marker refresh during decoder startup keeps the entry that the receiving deck accepted", async t => {
  const {hint, play, attempts, advances, to} = pendingCut(t)
  hint({type: "cut", from_ms: 51_000, to_ms: 250})
  play.resolve()
  await Promise.resolve()
  assert.deepEqual(attempts, [1.5])
  assert.equal(to.currentTime, 1.5)
  assert.equal(advances.length, 1)
})

for (const [index, type] of ["crossfade", "fade", "bass_swap", "echo", "filter", "lowpass"].entries()) {
  test(`a refused ${type} leaves the outgoing record playing and the set ready to retry`, async t => {
    const fromId = index % 2 ? "b" : "a"
    const {engine, from, to, toId, play, advances, attempts, tick} = pendingCut(t, fromId, {}, type)
    assert.equal(engine.sessionDeck(), fromId)
    assert.deepEqual(advances, [])
    tick(4500)
    play.reject(new Error("decoder refused the entry"))
    await Promise.resolve()
    tick(20_000)
    assert.equal(from.paused, false)
    assert.equal(to.paused, true)
    assert.equal(engine.snapshot().xfadePos, fromId === "a" ? 0 : 1)
    assert.equal(attempts.length, 1)
    assert.deepEqual(advances, [])
    to.play.mock.restore()
    assert.equal(engine.fireHint().ok, true)
    await Promise.resolve()
    assert.deepEqual(advances.map(event => [event.deck, event.type]), [[toId, type]])
    assert.equal(to.currentTime, 1.5)
  })
}

for (const fromId of ["a", "b"]) {
  test(`cut from ${fromId} keeps the room until the receiver starts and publishes once`, async t => {
    const {engine, from, to, toId, play, attempts, advances, ends, tick} = pendingCut(t, fromId)
    assert.equal(from.paused, false)
    assert.equal(engine.sessionDeck(), fromId)
    assert.equal(engine.snapshot().xfadePos, fromId === "a" ? 0 : 1)
    tick(900)
    from.at(48.9)
    assert.equal(engine.fireManual("cut").ok, false)
    assert.equal(attempts.length, 1)
    assert.deepEqual(advances, [])
    from.end()
    assert.deepEqual(ends, [])
    play.resolve()
    await Promise.resolve()
    assert.equal(engine.sessionDeck(), toId)
    assert.deepEqual(advances.map(e => e.deck), [toId])
    assert.equal(to.currentTime, 1.5)
  })

  test(`a refused cut from ${fromId} keeps the outgoing record and can be retried`, async t => {
    const rig = pendingCut(t, fromId)
    const {engine, from, to, toId, play, attempts, advances, tick} = rig
    play.reject(new Error("start refused"))
    await Promise.resolve()
    assert.equal(from.paused, false)
    assert.equal(to.paused, true)
    assert.equal(engine.sessionDeck(), fromId)
    assert.deepEqual(advances, [])
    from.at(48.2)
    assert.equal(attempts.length, 1)
    tick(1000)
    to.play.mock.restore()
    assert.equal(engine.fireHint().ok, true)
    await Promise.resolve()
    tick(250)
    assert.equal(from.paused, true)
    assert.deepEqual(advances.map(e => e.deck), [toId])
  })
}

for (const action of ["rescue", "stop", "replace", "clear", "pause"]) {
  test(`${action} revokes an unconfirmed cut even if its play resolves late`, async t => {
    const cancelled = []
    const {engine, from, to, next, hint, play, advances} =
      pendingCut(t, "a", {transitionCancelled: event => cancelled.push(event)})
    if (action === "rescue") assert.equal(engine.cancelTransition().ok, true)
    if (action === "stop") engine.stopAll()
    if (action === "replace") assert.equal(hint(next, "third"), "b")
    if (action === "clear") engine.clearHint()
    if (action === "pause") engine.playPause("a")
    play.resolve()
    await Promise.resolve()
    assert.deepEqual(advances, [])
    assert.deepEqual(cancelled, [])
    assert.equal(to.paused, true)
    assert.equal(from.paused, ["stop", "pause"].includes(action))
    if (action === "replace") assert.equal(engine.snapshot().b.trackId, "third")
  })
}

test("a failed receiver after the outgoing ends releases the session exactly once", async t => {
  const {from, play, engine, ends, advances} = pendingCut(t)
  from.end()
  play.reject(new Error("receiver refused after the last frame"))
  await Promise.resolve()
  from.end()
  assert.deepEqual(ends.map(e => e.trackId), ["one"])
  assert.deepEqual(advances, [])
  assert.equal(engine.sessionDeck(), null)
})

test("replacing the receiver after the outgoing ends retries the replacement once", async t => {
  const {from, to, hint, next, play, advances} = pendingCut(t)
  from.end()
  to.play.mock.restore()
  hint(next, "new")
  to.ready()
  await Promise.resolve()
  play.resolve()
  await Promise.resolve()
  assert.deepEqual(advances.map(e => e.toTrackId), ["new"])
})

test("a duplicate lookahead or resting MIDI fader doesn't revoke a cut", async t => {
  const {engine, hint, next, play, advances} = pendingCut(t)
  assert.equal(hint(next), "b")
  engine.setCrossfader(1 / 127, 1 / 127)
  play.resolve()
  await Promise.resolve()
  assert.deepEqual(advances.map(e => e.toTrackId), ["two"])
})

test("moving the incoming cue while a cut waits keeps the new cue and the outgoing track", async t => {
  const {engine, play, from, to, advances} = pendingCut(t)
  engine.cueTo("b", 3500)
  play.resolve()
  await Promise.resolve()
  assert.equal(to.currentTime, 3.5)
  assert.equal(to.paused, true)
  assert.equal(from.paused, false)
  assert.deepEqual(advances, [])
})

test("the fader takes over a pending cut and a late rejection leaves the new load alone", async t => {
  const refused = []
  const {engine, from, play, advances} = pendingCut(t, "a", {entryRefused: e => refused.push(e)})
  engine.setCrossfader(.35)
  assert.equal(engine.loadDeck("b", {id: "replacement", src: "replacement"}), true)
  play.reject(new Error("old play stopped"))
  await Promise.resolve()
  assert.equal(from.paused, false)
  assert.equal(engine.snapshot().xfadePos, .35)
  assert.equal(engine.snapshot().b.trackId, "replacement")
  assert.deepEqual(advances, [])
  assert.deepEqual(refused, [])
})

test("a scratch without decoded audio waits for its fallback cut to start", async t => {
  const {a, b, engine, advances, hint} = booth(t)
  hint(null)
  t.mock.method(b, "play", () => Promise.reject(new Error("receiver not playing")))
  assert.equal(engine.fireManual("scratch_cut").ok, true)
  await Promise.resolve()
  assert.equal(a.paused, false)
  assert.deepEqual(advances, [])
})

test("media errors report whether the source was playing before the pause", t => {
  const reports = []
  const {a, engine} = booth(t, {deckError: event => reports.push(event)})
  engine.playPause("a")
  a.error = {code: 3}
  a.dispatchEvent(new Event("error"))
  assert.equal(reports.at(-1).wasPlaying, false)

  a.error = null
  engine.playPause("a")
  a.error = {code: 3}
  a.dispatchEvent(new Event("error"))
  assert.equal(reports.at(-1).wasPlaying, true)
})

test("a breather echo leaves headroom when every delayed repeat lands in phase", t => {
  const {engine, a, hint, breath} = booth(t)
  hint(breath)
  a.at(56)
  const {dry, echoSend, feedback} = engine.decks.a
  const coherentPeak = dry.gain.value + echoSend.gain.value / (1 - feedback.gain.value)
  assert.ok(echoSend.gain.value > 0)
  assert.ok(feedback.gain.value > 0)
  assert.ok(coherentPeak <= 1 + 1e-6, String(coherentPeak))
})

test("a breather echo closes the old delay before counting the full silence", async t => {
  const readings = []
  const {engine, a, b, hint, breath, tick, advances} = booth(t, {programScore: data => readings.push(data)})
  hint(breath)
  a.at(56)
  const previousDelay = engine.decks.a.delay
  a.end()
  assert.equal(engine.decks.a.echoSend.gain.value, 0)
  assert.notEqual(engine.decks.a.delay, previousDelay)
  tick(8)
  assert.equal(engine.snapshot().breather.remainingMs, 2500)
  tick(2499)
  assert.equal(b.plays, 0)
  tick(1)
  assert.equal(b.plays, 1)
  await Promise.resolve()
  assert.deepEqual(advances.map(x => x.toTrackId), ["two"])
  assert.deepEqual(readings, [])
})

test("an already ringing deck also clears its echoes when the AUTO window was missed", t => {
  const {engine, a, b, hint, breath, tick} = booth(t)
  engine.setEchoSend("a", 0.6)
  const old = engine.decks.a.delay
  hint(breath)
  a.end()
  assert.notEqual(engine.decks.a.delay, old)
  tick(2507)
  assert.equal(b.plays, 0)
  tick(1)
  assert.equal(b.plays, 1)
})

test("a missing room pause duration falls back to three seconds and honors an explicit zero", async t => {
  for (const [name, gap, expected] of [["default", undefined, 3000], ["zero", 0, 0]]) {
    await t.test(name, t => {
      const {engine, a, hint, breath} = booth(t)
      hint({...breath, type: "cut", gap_ms: gap})
      a.end()
      assert.equal(engine.snapshot().breather.remainingMs, expected)
    })
  }
})

test("a clean dry breather keeps its original duration and delay", t => {
  const {engine, a, b, hint, breath, tick} = booth(t)
  hint({...breath, type: "cut"})
  const old = engine.decks.a.delay
  a.at(56)
  a.end()
  assert.equal(engine.decks.a.delay, old)
  tick(2500)
  assert.equal(b.plays, 1)
})

test("clearing a silent echo gap restores the deck fader unless the DJ already took it over", t => {
  const routes = new Map()
  t.mock.method(AudioNodeStub.prototype, "connect", function(target) {
    if (!routes.has(this)) routes.set(this, target)
  })
  const {a, engine, hint, breath} = booth(t)
  const routedLevel = routes.get(engine.decks.a.gain).gain
  hint(breath)
  a.at(56)
  a.end()
  assert.equal(routedLevel.value, 0)
  engine.clearHint()
  assert.equal(routedLevel.value, 1)

  engine.playPause("a")
  a.at(40)
  hint(breath)
  a.at(56)
  a.end()
  assert.equal(routedLevel.value, 0)
  engine.setCrossfader(0.35)
  const manual = routedLevel.value
  engine.clearHint()
  assert.equal(routedLevel.value, manual)
})

for (const fromId of ["a", "b"]) {
  test(`a refused breather entry from ${fromId} waits for an explicit retry at the new cue`, async t => {
    const refused = []
    const {a, b, engine, hint, breath, advances, ends, tick} = booth(t, {entryRefused: e => refused.push(e.deck)})
    const toId = fromId === "a" ? "b" : "a", from = fromId === "a" ? a : b, to = fromId === "a" ? b : a
    if (fromId === "b") {
      engine.stopAll()
      engine.loadDeck("b", {id: "out", src: "out"}, {autoplay: true})
    }
    const requests = []
    t.mock.method(to, "play", () => {
      const gate = Promise.withResolvers()
      to.paused = false
      requests.push(gate)
      return gate.promise
    })
    hint(breath)
    from.end()
    tick(2499)
    assert.equal(requests.length, 0)
    tick(1)
    assert.equal(requests.length, 1)
    assert.equal(engine.sessionDeck(), fromId)
    engine.fireHint()
    to.ready()
    assert.equal(requests.length, 1)
    requests[0].reject(Error("output unavailable"))
    await Promise.resolve()
    assert.deepEqual(refused, [toId])
    assert.equal(engine.snapshot().breather.remainingMs, 0)
    to.ready()
    hint(breath)
    from.end()
    tick(10_000)
    assert.equal(requests.length, 1)
    assert.equal(from.paused, true)
    assert.equal(to.paused, true)
    assert.deepEqual(ends, [])
    assert.deepEqual(advances, [])
    engine.cueTo(toId, 4750)
    engine.fireHint()
    assert.equal(requests.length, 2)
    assert.equal(to.currentTime, 4.75)
    requests[1].resolve()
    await Promise.resolve()
    assert.deepEqual(advances.map(e => e.toTrackId), ["two"])
    assert.equal(engine.sessionDeck(), toId)
    assert.equal(engine.snapshot().breather, null)
  })
}

for (const action of ["cue", "replace", "extend", "clear", "stop", "fader", "cancel"]) {
  test(`a pending breather entry yields to ${action} and ignores its late play`, async t => {
    const {a, b, engine, hint, breath, advances, ends, tick} = booth(t)
    const first = Promise.withResolvers()
    const play = t.mock.method(b, "play", () => { b.paused = false; return Promise.resolve() })
    play.mock.mockImplementationOnce(() => { b.paused = false; return first.promise })
    hint(breath)
    a.end()
    tick(2500)
    assert.equal(play.mock.callCount(), 1)
    if (action === "cue") {
      engine.cueTo("b", 4200)
      b.ready()
    }
    if (action === "replace") hint({...breath, to_ms: 4200}, "replacement")
    if (action === "extend") assert.equal(engine.postponeFire(1200), 1200)
    if (action === "fader") engine.setCrossfader(0.35)
    if (action === "cancel") assert.equal(engine.cancelTransition().ok, true)
    if (action === "clear") engine.clearHint()
    if (action === "stop") engine.stopAll()
    first.resolve()
    await Promise.resolve()
    if (action === "fader" || action === "cancel") {
      assert.equal(a.paused, true)
      assert.equal(b.paused, true)
      assert.equal(engine.sessionDeck(), "a")
      assert.equal(engine.snapshot().breather.remainingMs, 0)
      assert.deepEqual(advances, [])
      if (action === "fader") assert.equal(engine.snapshot().xfadePos, 0.35)
      return
    }
    if (action === "clear" || action === "stop") {
      b.ready()
      tick(5000)
      assert.equal(play.mock.callCount(), 1)
      assert.deepEqual(advances, [])
      assert.deepEqual(ends.map(e => e.trackId), action === "clear" ? ["one"] : [])
      assert.equal(engine.snapshot().breather, null)
      return
    }
    if (action !== "replace") {
      assert.deepEqual(advances, [])
      assert.equal(b.paused, true)
      if (action === "cue") engine.fireHint()
      else {
        tick(1199)
        assert.equal(play.mock.callCount(), 1)
        tick(1)
      }
    }
    await Promise.resolve()
    assert.equal(play.mock.callCount(), 2)
    assert.deepEqual(advances.map(e => e.toTrackId), [action === "replace" ? "replacement" : "two"])
    assert.equal(b.currentTime, action === "extend" ? 0.5 : 4.2)
  })
}

test("a missed AUTO window still waits the full breather after ended", async t => {
  const {a, b, hint, breath, advances, tick} = booth(t)
  hint(breath)
  a.end()
  tick(2499)
  assert.equal(b.plays, 0)
  assert.equal(advances.length, 0)
  tick(1)
  assert.equal(b.plays, 1)
  assert.equal(b.currentTime, 0.5)
  await Promise.resolve()
  assert.equal(advances.length, 1)
})

test("AUTO uses the media's real end and waits through a stalled final phrase", async t => {
  const {a, b, hint, breath, advances, engine, tick} = booth(t)
  hint({...breath, from_ms: 36_000})
  assert.equal(engine.firePointMs(), 56_000)
  a.at(56)
  tick(12_000)
  assert.equal(a.paused, false)
  assert.equal(b.plays, 0)
  assert.equal(advances.length, 0)
  a.end()
  tick(8) // release the final echo before the configured silence
  assert.equal(engine.snapshot().breather.remainingMs, 2500)
  assert.equal(engine.postponeFire(1000), 3500)
  tick(2600)
  assert.equal(b.plays, 0)
  assert.equal(engine.fireHint().ok, true)
  tick(5000)
  assert.equal(b.plays, 1)
  await Promise.resolve()
  assert.equal(advances.length, 1)
})

test("a set edit during the gap plays the current successor once", async t => {
  const {a, b, hint, breath, advances, tick} = booth(t)
  hint(breath)
  a.at(56)
  a.end()
  tick(8)
  hint({...breath, to_ms: 1500}, "replacement")
  tick(2500)
  await Promise.resolve()
  assert.deepEqual(advances.map(e => e.toTrackId), ["replacement"])
  assert.equal(b.currentTime, 1.5)
})

test("ended waits for the authorized preload to become playable", async t => {
  const {a, b, hint, advances, ends} = booth(t)
  hint(null)
  b.readyState = 1
  a.end()
  assert.equal(ends.length, 0)
  assert.equal(b.plays, 0)
  b.ready()
  b.ready()
  await Promise.resolve()
  assert.deepEqual(advances.map(e => e.toTrackId), ["two"])
  assert.equal(b.plays, 1)
})

test("stop cancels a buffered autoplay and a pending breather", t => {
  const {a, b, hint, breath, engine, tick} = booth(t)
  hint(breath)
  a.at(56)
  a.end()
  engine.stopAll()
  tick(10_000)
  assert.equal(b.plays, 0)
  a.readyState = 1
  engine.loadDeck("a", {id: "restart", src: "restart"}, {autoplay: true})
  engine.stopAll()
  a.ready()
  assert.equal(a.paused, true)
})

test("rescue cannot play a new preload in place of the outgoing record", async t => {
  const {a, b, hint, engine, advances, tick} = booth(t)
  hint({type: "cut", from_ms: 50_000})
  a.at(50)
  assert.equal(b.plays, 1)
  await Promise.resolve()
  tick(250)
  assert.equal(hint(null, "three"), "a")
  assert.equal(engine.cancelTransition().ok, false)
  assert.equal(a.plays, 1)
  assert.equal(advances.length, 1)
})

test("starting a set routes the first deck to the audience after the fader was left on B", t => {
  const {engine} = booth(t)
  engine.setCrossfader(1)
  engine.stopAll()
  engine.loadDeck("a", {id: "first", src: "first"}, {autoplay: true})
  assert.equal(engine.snapshot().xfadePos, 0)
})

test("manual early breather fades the phrase, keeps the set live, then releases once", async t => {
  const {a, b, hint, breath, engine, advances, tick} = booth(t)
  engine.setAuto(false)
  hint(breath)
  a.at(20)
  assert.equal(engine.fireHint().ok, true)
  tick(4000)
  tick(350)
  tick(8)
  assert.equal(a.paused, true)
  assert.equal(b.paused, true)
  assert.equal(engine.sessionDeck(), "a")
  tick(2500)
  await Promise.resolve()
  assert.equal(engine.sessionDeck(), "b")
  assert.equal(b.plays, 1)
  assert.deepEqual(advances.map(e => e.origin), ["hint"])
})

test("a cleared, loading or stopped successor never steals playback later", t => {
  const {a, b, hint, breath, engine, advances, ends, tick} = booth(t)
  hint(breath)
  b.readyState = 1
  a.end()
  tick(2500)
  assert.equal(b.plays, 0)
  engine.clearHint()
  b.ready()
  assert.equal(b.plays, 0)
  assert.equal(ends.length, 1)
  assert.equal(advances.length, 0)
})

test("reconnecting during an overlap follows the incoming deck in both directions", async t => {
  const {a, b, hint, engine, tick} = booth(t)
  hint({type: "crossfade", from_ms: 48_000})
  a.at(48)
  await Promise.resolve()
  assert.equal(a.paused || b.paused, false)
  assert.equal(engine.sessionDeck(), "b")
  tick(9000)
  hint({type: "crossfade", from_ms: 48_000}, "three")
  b.at(48)
  await Promise.resolve()
  assert.equal(a.paused || b.paused, false)
  assert.equal(engine.sessionDeck(), "a")
})

test("a cancelled AUTO blend stays on the rescued track inside the same fire window", async t => {
  const {a, hint, engine, advances} = booth(t)
  const next = {type: "crossfade", from_ms: 50_000}
  hint(next)
  a.at(50)
  await Promise.resolve()
  assert.equal(engine.cancelTransition().ok, true)
  hint(next)
  a.at(51)
  assert.deepEqual(advances.map(e => e.toTrackId), ["two"])
  assert.equal(engine.sessionDeck(), "a")
})

test("manual fire takes a sequential hint directly even with AUTO off", async t => {
  const {a, b, hint, engine, advances} = booth(t)
  hint(null)
  engine.setAuto(false)
  a.at(22)
  assert.equal(engine.fireHint().ok, true)
  assert.equal(b.plays, 1)
  await Promise.resolve()
  assert.deepEqual(advances.map(e => e.type), ["cut"])
})

test("postponing during the final phrase extends the upcoming gap", t => {
  const {a, b, hint, breath, engine, tick} = booth(t)
  hint(breath)
  a.at(56)
  assert.equal(engine.postponeFire(1000), 3500)
  a.end()
  tick(8)
  tick(3499)
  assert.equal(b.plays, 0)
  tick(1)
  assert.equal(b.plays, 1)
})

test("CUE returns a playing deck to its marker and previews only while held", t => {
  const {engine, a} = booth(t)
  engine.stopAll()
  engine.loadDeck("a", {id: "intro", src: "intro", markers: [{type: "intro", ms: 2100}]}, {autoplay: true})
  a.at(25)
  engine.cueButton("a", true)
  assert.equal(a.paused, true)
  assert.equal(a.currentTime, 2.1)
  engine.cueButton("a", false)
  engine.cueButton("a", true)
  assert.equal(a.paused, false)
  a.at(2.9)
  engine.cueButton("a", false)
  assert.equal(a.paused, true)
  assert.equal(a.currentTime, 2.1)
})

test("a temporary cue belongs to its deck and PLAY latches a held preview", t => {
  const {engine, a, b} = booth(t)
  engine.loadDeck("b", {id: "preview", src: "preview"})
  engine.cueTo("b", 3500)
  engine.cueButton("b", true)
  engine.cueButton("b", false)
  assert.equal(b.plays, 0)
  engine.cueButton("b", true)
  assert.equal(engine.sessionDeck(), "a")
  assert.equal(b.plays, 1)
  b.at(4)
  engine.playPause("b")
  engine.cueButton("b", false)
  assert.equal(b.paused, false)
  assert.equal(b.plays, 1)
  assert.equal(b.currentTime, 4)
  assert.equal(engine.sessionDeck(), "b")
  assert.equal(a.paused, false)
  engine.cueButton("b", true)
  assert.equal(b.currentTime, 3.5)
  assert.equal(b.paused, true)
})

test("releasing CUE before canplay never starts the preview later", t => {
  const {engine, b} = booth(t)
  engine.loadDeck("b", {id: "preview", src: "preview"})
  b.readyState = 1
  engine.cueButton("b", true)
  engine.cueButton("b", false)
  b.ready()
  assert.equal(b.plays, 0)
  assert.equal(engine.sessionDeck(), "a")
})

test("manual LOAD cannot replace a platter that the DJ is holding", t => {
  const {engine, b} = booth(t)
  engine.loadDeck("b", {id: "original", src: "original"})
  engine.jogTouch("b", true)
  assert.equal(engine.loadDeck("b", {id: "replacement", src: "replacement"}), false)
  assert.equal(b.src, "original")
  engine.jogTouch("b", false)
  assert.equal(engine.loadDeck("b", {id: "replacement", src: "replacement"}), true)
})

test("a manual crossfader move wins over the second phase of a bass swap", t => {
  const {engine, hint, tick} = booth(t)
  hint({type: "bass_swap", from_ms: 50_000})
  assert.equal(engine.fireHint().ok, true)
  tick(300)
  engine.setCrossfader(0.27)
  tick(15_000)
  tick(5000)
  assert.equal(engine.snapshot().xfadePos, 0.27)
})

for (const type of ["crossfade", "fade", "filter", "lowpass", "echo", "bass_swap"]) {
  test(`closing the incoming deck by hand during ${type} keeps the record on the floor`, async t => {
    const cancelled = []
    const {engine, a, b, hint, tick} = booth(t, {transitionCancelled: e => cancelled.push(e.trackId)})
    hint({type, from_ms: 48_000})
    a.at(48)
    await Promise.resolve()
    tick(700)
    engine.setCrossfader(0)
    tick(30_000)
    assert.equal(engine.snapshot().xfadePos, 0)
    assert.equal(a.paused, false)
    assert.equal(engine.decks.a.gain.gain.value, 1)
    assert.equal(b.paused, true)
    assert.equal(engine.sessionDeck(), "a")
    assert.equal(cancelled.length, 1)
  })
}

test("a quick cut back during a blend stays part of the blend", async t => {
  const cancelled = []
  const {engine, a, b, hint, tick} = booth(t, {transitionCancelled: e => cancelled.push(e)})
  hint({type: "crossfade", from_ms: 48_000})
  a.at(48)
  await Promise.resolve()
  tick(700)
  engine.setCrossfader(0)
  tick(300)
  engine.setCrossfader(1)
  tick(30_000)
  assert.deepEqual(cancelled, [])
  assert.equal(a.paused, true)
  assert.equal(b.paused, false)
})

test("two quick cuts during a blend stay part of the blend", async t => {
  const cancelled = []
  const {engine, a, b, hint, tick} = booth(t, {transitionCancelled: e => cancelled.push(e)})
  hint({type: "crossfade", from_ms: 48_000})
  a.at(48)
  await Promise.resolve()
  tick(700)
  engine.setCrossfader(0)
  tick(200)
  engine.setCrossfader(1)
  tick(300)
  engine.setCrossfader(0) // still closed when the first cut turns 0.6 s old
  tick(150)
  engine.setCrossfader(1)
  tick(30_000)
  assert.deepEqual(cancelled, [])
  assert.equal(a.paused, true)
  assert.equal(b.paused, false)
})

test("the crossfader resting on a finished record does not start it again", async t => {
  const cancelled = []
  const {engine, a, b, hint, breath, tick} = booth(t, {transitionCancelled: e => cancelled.push(e)})
  hint(breath)
  a.at(56)
  a.end()
  const plays = a.plays
  engine.setCrossfader(0) // a touch at the end it is already on, during the rest
  tick(700)
  assert.equal(a.plays, plays)
  assert.ok(engine.snapshot().breather)
  tick(2500)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  assert.deepEqual(cancelled, [])
})

for (const [ending, transition] of [
  ["a respiro", {type: "cut", breather: true, from_ms: 56_000, to_ms: 500, gap_ms: 2500}],
  ["the rest of a natural ending", {type: "cut", finish_at_end: true, ending_gap_ms: 500, to_ms: 0}],
]) {
  test(`the crossfader touched during ${ending} still opens for the next record`, async t => {
    const {engine, a, b, hint, tick} = booth(t)
    hint(transition)
    a.at(56)
    a.end()
    engine.setCrossfader(0)
    tick(3000)
    await Promise.resolve()
    tick(1000)
    assert.equal(b.plays, 1)
    assert.equal(engine.snapshot().xfadePos, 1)
  })
}

test("the crossfader closed after a finished blend does not call the old record back", async t => {
  const cancelled = []
  const {engine, a, b, hint, tick} = booth(t, {transitionCancelled: e => cancelled.push(e)})
  hint({type: "crossfade", from_ms: 48_000})
  a.at(48)
  await Promise.resolve()
  tick(30_000)
  assert.equal(a.paused, true)
  engine.setCrossfader(0) // the crowd sings
  tick(700)
  assert.equal(a.paused, true)
  assert.equal(b.paused, false)
  assert.deepEqual(cancelled, [])
})

test("a resting MIDI fader cannot take the floor from the record AUTO put on air", async t => {
  const away = []
  const {engine, a, hint, tick} = booth(t, {handAway: e => away.push(e.control)})
  const midi = code => engine.setCrossfader(code / 127, 1 / 127)
  engine.setCrossfader(0)
  midi(0)
  hint({type: "cut", from_ms: 48_000, to_ms: 0})
  a.at(48)
  await Promise.resolve()
  tick(1000)
  assert.equal(engine.snapshot().xfadePos, 1)
  midi(1)
  midi(0)
  assert.equal(engine.snapshot().xfadePos, 1, "noise at rest")
  midi(12)
  assert.equal(engine.snapshot().xfadePos, 1, "a bump")
  assert.deepEqual(away, ["crossfader"])
  midi(127)
  midi(90)
  assert.equal(engine.snapshot().xfadePos, 90 / 127, "the hand reached the position on screen")
})

test("a resting MIDI pitch fader cannot undo SYNC on the record that is playing", t => {
  const {engine} = booth(t)
  const step = .4 / 126
  engine.setRate("a", 1, step)
  engine.setRate("a", 1.06)
  engine.setRate("a", 1 + step, step)
  assert.equal(engine.decks.a.baseRate, 1.06)
  engine.setRate("a", 1.08, step)
  assert.equal(engine.decks.a.baseRate, 1.08, "a real move that crosses the tempo takes over")
})

test("AUTO waits for the DJ to release the armed platter at the end of the other deck", async t => {
  const {engine, a, b, hint, advances} = booth(t)
  hint(null)
  engine.jogTouch("b", true)
  a.end()
  assert.equal(b.plays, 0)
  engine.jogTouch("b", false)
  assert.equal(b.plays, 1)
  await Promise.resolve()
  assert.equal(advances.length, 1)
})

test("taking a preloaded deck live from CUE consumes its own hint", t => {
  const {engine, b, hint, advances} = booth(t)
  hint({type: "cut", from_ms: 50_000})
  engine.cueButton("b", true)
  engine.playPause("b")
  engine.cueButton("b", false)
  b.at(50)
  assert.equal(engine.snapshot().activeDeck, "b")
  assert.equal(advances.length, 0)
  assert.equal(b.plays, 1)
})

test("PLAY starts at the temporary cue marked with the jog on a freshly loaded track", t => {
  const {engine, b, hint} = booth(t)
  hint(null)
  engine.jogTurn("b", 48)
  const mark = b.currentTime
  engine.cueButton("b", true)
  engine.cueButton("b", false)
  engine.playPause("b")
  assert.equal(b.currentTime, mark)
})

test("updating a transition for the loaded track preserves its temporary cue", t => {
  const {engine, b, hint} = booth(t)
  hint(null)
  engine.cueTo("b", 2100)
  engine.cueButton("b", true)
  engine.cueButton("b", false)
  hint({type: "cut", from_ms: 50_000, to_ms: 0})
  engine.cueButton("b", true)
  assert.equal(b.currentTime, 2.1)
  assert.equal(b.paused, false)
})

test("stopping the incoming deck with CUE keeps a manual fader setting during the overlap", t => {
  const {engine, a, b, hint, tick} = booth(t)
  hint({type: "crossfade", from_ms: 48_000})
  a.at(48)
  engine.setCrossfader(0.36)
  engine.cueButton("b", true)
  engine.cueButton("b", false)
  tick(15_000)
  assert.equal(a.paused, false)
  assert.equal(b.paused, true)
  assert.equal(engine.snapshot().xfadePos, 0.36)
})

test("releasing the platter after CUE cannot restart a finished preview", t => {
  const {engine, b, hint} = booth(t)
  hint(null)
  engine.cueButton("b", true)
  engine.jogTouch("b", true)
  engine.cueButton("b", false)
  engine.jogTouch("b", false)
  assert.equal(b.paused, true)
  assert.equal(b.plays, 1)
})

test("grabbing a nudged deck keeps it live and releases it at its set tempo", t => {
  const {engine, a, tick} = booth(t)
  engine.setRate("a", 1.04)
  engine.jogTurn("a", 8)
  assert.ok(a.playbackRate > 1.04)
  engine.jogTouch("a", true)
  assert.equal(engine.sessionDeck(), "a")
  assert.equal(a.paused, true)
  engine.jogTouch("a", false)
  tick(180)
  assert.equal(a.paused, false)
  assert.equal(a.playbackRate, 1.04)
})

test("manual platter placement survives PLAY and AUTO on a preloaded cue", t => {
  const {engine, a, b, hint} = booth(t)
  hint({type: "cut", to_ms: 4000, from_ms: 50_000})
  engine.jogTurn("b", 4)
  const mark = b.currentTime
  assert.ok(mark > 4 && mark < 4.5)
  a.at(50)
  assert.equal(b.currentTime, mark)
  engine.playPause("b")
  engine.jogTurn("b", -1)
  const earlier = b.currentTime
  engine.playPause("b")
  assert.ok(earlier < mark)
  assert.equal(b.currentTime, earlier)
})

test("a buffered start waits for platter release even when canplay arrives under the hand", t => {
  const {engine, b} = booth(t)
  b.readyState = 0
  engine.loadDeck("b", {id: "queued", src: "queued"}, {autoplay: true, atMs: 8000})
  engine.jogTouch("b", true)
  engine.jogTurn("b", 4)
  b.ready()
  assert.equal(b.plays, 0)
  engine.jogTouch("b", false)
  assert.equal(b.plays, 1)
  assert.ok(b.currentTime > 8 && b.currentTime < 8.2)
})

test("scrubbing up to the end of a paused deck cannot skip to the following track", t => {
  const {engine, a, ends} = booth(t)
  engine.playPause("a")
  a.at(59.98)
  engine.jogTurn("a", 7)
  assert.ok(a.currentTime < 60)
  assert.equal(ends.length, 0)
})

test("SYNC matches the reference pitch, cancels the receiving nudge, and keeps the beat placement", t => {
  const {engine, a, b, hint, tick} = booth(t)
  hint(null)
  engine.playPause("b")
  a.at(10.25)
  b.at(12.04)
  engine.setRate("a", 1.05)
  engine.jogTurn("a", -8)
  engine.jogTurn("b", 8)
  assert.equal(engine.sync("b"), true)
  tick(60)
  assert.equal(b.playbackRate, 1.05)
  assert.equal(b.currentTime, 12.04)
  assert.equal(a.currentTime, 10.25)
  assert.ok(a.playbackRate < 1.05)
})

test("repeating SYNC on the same pitched tempo keeps the confirmed passage", t => {
  const rig = booth(t)
  const {engine} = rig
  preparePassage(rig, "cut")
  engine.decks.a.bpm = engine.decks.b.bpm = 133.01
  engine.setRate("a", .97)
  engine.setRate("b", .97)
  assert.ok(engine.confirmPassage().ok)
  assert.ok(engine.sync("b"))
  assert.equal(engine.passage().phase, "confirmed")
  assert.equal(engine.deckMix("b").rate, .97)
})

test("SYNC reports its limit and keeps a closer manual tempo when the target is out of range", t => {
  const {engine, b, hint} = booth(t)
  hint(null)
  engine.setRate("a", 1.2)
  assert.equal(engine.sync("b"), false)
  assert.equal(b.playbackRate, 1.08)
  engine.setRate("b", 1.18)
  assert.equal(engine.sync("b"), false)
  assert.equal(b.playbackRate, 1.18)
  engine.setRate("b", 1.2)
  assert.equal(engine.sync("b"), true)
  assert.equal(b.playbackRate, 1.2)
})

test("a loaded replacement cannot inherit the previous track's decaying pitch bend", t => {
  const {engine, a, tick} = booth(t)
  engine.jogTurn("a", 12)
  engine.playPause("a")
  engine.loadDeck("a", {id: "new", src: "new"}, {autoplay: true})
  tick(60)
  assert.equal(a.playbackRate, 1)
})

test("rescuing a vinyl brake restores the DJ's pitch and key-lock setting permanently", t => {
  const {engine, a, hint, tick} = booth(t)
  hint(null)
  engine.setRate("a", 1.06)
  engine.setVinylMode("a", true)
  assert.equal(engine.fireManual("brake").ok, true)
  tick(120)
  assert.equal(engine.cancelTransition().ok, true)
  tick(2000)
  assert.equal(a.playbackRate, 1.06)
  assert.equal(a.preservesPitch, false)
})

test("a vinyl brake slows the audible recording and rescue keeps it off stalled media", async t => {
  const {engine, a, hint, tick} = await scratchBooth(t, "brake-receiver")
  hint(null, "brake-receiver")
  const deck = engine.decks.a, sr = engine.ctx.sampleRate
  const buffer = {duration: 60, sampleRate: sr, length: 60 * sr}
  deck.playDecoded(buffer, 12, engine.deckMix("a"))
  assert.equal(engine.fireManual("brake").ok, true)
  await Promise.resolve()
  engine.ctx.currentTime = .25
  tick(250)
  assert.ok(deck.entry)
  assert.ok(deck.playbackRate < .9)
  assert.ok(deck.platterTime() > 12 && a.currentTime < 1)
  assert.equal(engine.cancelTransition().ok, true)
  engine.ctx.currentTime = .75
  tick(500)
  assert.ok(deck.entry)
  assert.equal(deck.playbackRate, 1)
  assert.equal(a.preservesPitch, true)
  assert.ok(deck.platterTime() > 12.5)
})

test("toggling key lock twice keeps the on-air recording and its cue position", t => {
  const {engine, a} = booth(t)
  const deck = engine.decks.a, sr = engine.ctx.sampleRate
  const buffer = {duration: 60, sampleRate: sr, length: 60 * sr}
  deck.playDecoded(buffer, 12, engine.deckMix("a"))
  for (const vinyl of [true, false]) {
    engine.ctx.currentTime += .5
    const position = deck.platterTime()
    engine.setVinylMode("a", vinyl)
    assert.ok(deck.entry)
    assert.equal(a.preservesPitch, !vinyl)
    engine.ctx.currentTime += .1
    assert.ok(Math.abs(deck.platterTime() - (position + .1)) < .001)
    assert.equal(a.currentTime, 0)
  }
})

test("rescuing a bass swap restores the outgoing low end after the bass has crossed", async t => {
  const {engine, a, b, hint, tick} = booth(t)
  hint(null)
  assert.equal(engine.fireManual("bass_swap").ok, true)
  await Promise.resolve()
  tick(4500)
  assert.ok(engine.decks.a.bass.gain.value < 0)
  assert.equal(engine.cancelTransition().ok, true)
  tick(15_000)
  assert.equal(engine.decks.a.bass.gain.value, 0)
  assert.equal(a.paused, false)
  assert.equal(b.paused, true)
})

test("a four-beat loop spans four source beats after pitching the track", t => {
  const {engine, a} = booth(t)
  engine.setRate("a", 1.2)
  a.at(8)
  engine.beatLoop("a", 4)
  assert.equal(engine.loopState("a").endMs, 10_000)
})

test("jogging a paused deck beyond a loop keeps the new beat placement", t => {
  const {engine, a, tick} = booth(t)
  a.at(8)
  engine.beatLoop("a", 1)
  engine.playPause("a")
  engine.jogTurn("a", 18)
  tick(20)
  assert.ok(a.currentTime > 8.5)
  assert.equal(engine.loopState("a").on, false)
})

test("one turn of the held DJ2GO2 maps to 1.8 seconds even before scratch audio is decoded", t => {
  const {engine, b, hint} = booth(t)
  hint({to_ms: 4000})
  engine.jogTouch("b", true)
  for (let n = 0; n < 4; n++) engine.jogTurn("b", 59)
  assert.ok(Math.abs(b.currentTime - 5.8) < 0.0001)
  engine.jogTurn("b", -59)
  engine.jogTouch("b", false)
  engine.playPause("b")
  assert.ok(Math.abs(b.currentTime - 5.35) < 0.0001)
})

test("letting go after a completed crossfade does not restart the retired deck", async t => {
  const {engine, a, b, hint, tick} = booth(t)
  hint({type: "crossfade", from_ms: 48_000})
  a.at(48)
  await Promise.resolve()
  engine.jogTouch("a", true)
  tick(9000)
  engine.jogTouch("a", false)
  assert.equal(a.paused, true)
  assert.equal(b.paused, false)
  assert.equal(hint(null, "three"), "a")
})

test("a playing platter held by hand can receive the set when the other deck ends", t => {
  const {engine, a, b, hint, ends} = booth(t)
  hint(null)
  engine.playPause("b")
  engine.setAuto(false)
  engine.jogTouch("a", true)
  b.end()
  assert.equal(engine.sessionDeck(), "a")
  assert.equal(ends.length, 0)
  engine.jogTouch("a", false)
  assert.equal(a.paused, false)
})

test("eject clears a waiting jog position before the next record", t => {
  const {engine, b, hint} = booth(t)
  b.readyState = 0
  hint({to_ms: 8000})
  engine.jogTurn("b", 2)
  assert.equal(engine.eject("b"), true)
  assert.equal(engine.decks.b.platterTime(), 0)
  b.ready()
  assert.equal(b.currentTime, 0)
})

test("adjusting an entry before metadata waits for the actual audio duration", t => {
  const {engine, b} = booth(t)
  b.readyState = 0
  b.duration = NaN
  engine.loadDeck("b", {id: "vbr", src: "vbr", duration_ms: 20_000}, {atMs: 25_000})
  engine.jogTurn("b", 5)
  b.duration = 60
  b.ready()
  assert.ok(Math.abs(b.currentTime - 25.18) < .001)
})

test("a beat loop on a preloaded deck starts at the visible entry, even before canplay", t => {
  const {engine, b, hint} = booth(t)
  b.readyState = 0
  hint({type: "cut", to_ms: 8000, from_ms: 50_000})
  engine.beatLoop("b", 4)
  assert.equal(engine.loopState("b").startMs, 8000)
  assert.equal(engine.loopState("b").endMs, 10_000)
  b.ready()
  engine.playPause("b")
  assert.equal(b.currentTime, 8)
})

test("late loop checks keep beat phase, even if a background timer misses several laps", t => {
  const {engine, a, tick} = booth(t)
  a.at(10)
  engine.beatLoop("a", 1)
  a.currentTime = 10.518
  tick(20)
  assert.ok(Math.abs(a.currentTime - 10.018) < 0.000001)
  a.currentTime = 12.625
  tick(20)
  assert.equal(a.currentTime, 10.125)
  assert.equal(engine.loopState("a").on, true)
})

test("the loop pads: half a beat, halve, double within the record, and reloop back to the start", t => {
  const {engine, a} = booth(t)
  a.at(10)
  engine.beatLoop("a", 0.5)
  assert.deepEqual(engine.loopState("a"), {on: true, startMs: 10_000, endMs: 10_250, beats: 0.5})
  engine.loopControl("a", "double")
  assert.equal(engine.loopState("a").endMs, 10_500)
  assert.equal(engine.loopState("a").beats, null, "a resized loop is no longer the pad's")
  engine.loopControl("a", "half")
  assert.equal(engine.loopState("a").endMs, 10_250)
  // Off, the record runs on; Reloop turns the last loop back on from its start.
  engine.loopControl("a", "toggle")
  a.currentTime = 30
  engine.loopControl("a", "reloop")
  assert.equal(engine.loopState("a").on, true)
  assert.equal(a.currentTime, 10)
  // A loop that would run past the end of the record does not double.
  a.duration = 14
  engine.beatLoop("a", 8)
  assert.equal(engine.loopState("a").endMs, 14_000)
  engine.loopControl("a", "double")
  assert.equal(engine.loopState("a").endMs, 14_000)
})

test("a hot cue inside the loop keeps it, and an earlier hot cue exits it immediately", t => {
  const {engine, a} = booth(t)
  a.at(10)
  engine.beatLoop("a", 4)
  engine.cueTo("a", 11_000)
  assert.equal(engine.loopState("a").on, true)
  engine.cueTo("a", 0)
  assert.equal(a.currentTime, 0)
  assert.equal(engine.loopState("a").on, false)
})

test("a pad jump to the AUTO mark does not advance on a timeupdate before seeked", t => {
  const {engine, a, b, hint} = booth(t)
  hint({type: "cut", from_ms: 48_000})
  engine.cueTo("a", 48_000)
  a.at(48)
  assert.equal(b.plays, 0)
  engine.cueTo("a", 46_000)
  a.at(46.1)
  a.at(48)
  assert.equal(b.plays, 1)
})

test("AUTO respects a held loop until the DJ releases it", t => {
  const {engine, a, b, hint} = booth(t)
  hint({type: "cut", from_ms: 48_000})
  a.at(47)
  engine.beatLoop("a", 4)
  a.at(48)
  assert.equal(b.plays, 0)
  engine.beatLoop("a", 4)
  a.at(48.1)
  assert.equal(b.plays, 1)
})

test("a manual transition releases the outgoing loop and keeps the incoming loop and breather", t => {
  const {engine, a, b, hint, breath, tick} = booth(t)
  hint(breath)
  a.at(55)
  engine.beatLoop("a", 8)
  engine.beatLoop("b", 4)
  assert.equal(engine.fireHint().ok, true)
  assert.equal(engine.loopState("a").on, false)
  assert.equal(engine.loopState("b").on, true)
  a.end()
  tick(8)
  tick(2499)
  assert.equal(b.plays, 0)
  tick(1)
  assert.equal(b.plays, 1)
})

test("a native end before the loop timer wraps the deck without advancing or undoing a pause", t => {
  const {engine, a, b, hint, ends} = booth(t)
  hint(null)
  a.at(56)
  engine.beatLoop("a", 8)
  a.end()
  assert.equal(a.currentTime, 56)
  assert.equal(a.paused, false)
  assert.equal(b.plays, 0)
  engine.pauseAll()
  a.end()
  assert.equal(a.paused, true)
  assert.equal(b.plays, 0)
  assert.deepEqual(ends, [])
  assert.equal(engine.sessionDeck(), null)
})

test("an oversized loop leaves a shorter valid loop intact and never truncates a beat", t => {
  const {engine, a} = booth(t)
  a.at(59.2)
  engine.beatLoop("a", 1)
  engine.beatLoop("a", 4)
  assert.deepEqual(engine.loopState("a"), {on: true, beats: 1, startMs: 59_200, endMs: 59_700})
})

test("provisional beat loops are checked against the real duration when it arrives", t => {
  const {engine, b, hint} = booth(t)
  b.readyState = 0
  b.duration = NaN
  hint({type: "cut", from_ms: 48_000, to_ms: 8000})
  engine.beatLoop("b", 8)
  assert.equal(engine.loopState("b").on, true)
  b.duration = 10
  b.dispatchEvent(new Event("durationchange"))
  assert.equal(engine.loopState("b").on, false)
  assert.equal(b.plays, 0)
})

test("a revised set hint keeps a loop set by hand at the prepared entry", t => {
  const {engine, b, hint} = booth(t)
  hint({type: "cut", from_ms: 48_000, to_ms: 8000})
  engine.beatLoop("b", 4)
  hint({type: "cut", from_ms: 49_000, to_ms: 0})
  engine.playPause("b")
  assert.equal(b.currentTime, 8)
})

test("the transport cue recognizes a saved manual marker without a type", t => {
  const {engine} = booth(t)
  engine.loadDeck("b", {id: "old", src: "old", markers: [
    {type: "outro", ms: 0}, {type: "vocal", ms: 1400, label: "Lua"}, {ms: 2750, label: "Entrada"}, {type: "intro", ms: 7000}
  ]})
  assert.equal(engine.decks.b.cueMs, 2750)
})

test("the transport CUE previews the current set entry and preserves a DJ takeover", t => {
  const {engine, b} = booth(t)
  const track = {id: "cue-entry", src: "cue-entry", duration_ms: 60_000, markers: [
    {ms: 1000, type: "cue", source: "auto"}, {ms: 3000, type: "intro", source: "auto"}
  ]}
  const prepare = to_ms => engine.armHint({track, transition: {type: "cut", from_ms: 48_000, to_ms}})
  prepare(7000)
  prepare(9000)
  engine.cueButton("b", true)
  assert.equal(b.currentTime, 9)
  engine.cueButton("b", false)
  prepare(11_000)
  engine.cueButton("b", true)
  assert.equal(b.currentTime, 9)
})

test("a free deck ignores an old automatic novelty point when auditioning its saved cue", t => {
  const {engine, b} = booth(t)
  engine.loadDeck("b", {id: "novelty", src: "novelty", duration_ms: 60_000, markers: [
    {ms: 1000, type: "cue", source: "auto"}, {ms: 3000, type: "intro", source: "manual"}
  ]})
  engine.cueButton("b", true)
  assert.equal(b.currentTime, 3)
})

test("a saved hot cue in the last 300 ms lands on the marker and remains paused", t => {
  const {engine, b, hint, ends} = booth(t)
  hint(null)
  engine.cueTo("b", 59_880)
  assert.equal(b.currentTime, 59.88)
  assert.equal(b.paused, true)
  assert.deepEqual(ends, [])
})

test("a loop seek completing after the pad is released does not suppress AUTO", t => {
  const {engine, a, b, hint, tick} = booth(t)
  hint({type: "cut", from_ms: 48_000})
  a.at(47.75)
  engine.beatLoop("a", 1)
  a.currentTime = 48.55
  tick(20)
  engine.beatLoop("a", 1)
  a.dispatchEvent(new Event("seeked"))
  a.at(48.1)
  assert.equal(b.plays, 1)
})

test("a hot cue under a held jog moves the scratch head and the released platter together", async t => {
  const {engine, b, commands} = await scratchBooth(t, "vinyl")
  engine.loadDeck("b", {id: "vinyl", src: "vinyl"})
  engine.jogTouch("b", true)
  engine.cueTo("b", 6500)
  assert.equal(engine.scratchPosSec("b"), 6.5)
  assert.deepEqual(commands.slice(-2).map(m => m.type), ["stop", "scrub"])
  engine.jogTouch("b", false)
  assert.equal(b.currentTime, 6.5)
  assert.equal(b.paused, true)
})

test("invalid stored tempo is displayed as unknown and uses the fallback beat length", t => {
  const {engine} = booth(t)
  for (const bpm of [-120, NaN, Infinity]) {
    engine.loadDeck("b", {id: "bad-tempo", src: "record", bpm})
    assert.equal(engine.decks.b.bpm, null)
    engine.beatLoop("b", 4)
    assert.equal(engine.loopState("b").endMs - engine.loopState("b").startMs, 2000)
    assert.equal(engine.sync("b"), false)
  }
})

test("pausing the incoming deck during a blend leaves the outgoing record on air", t => {
  const {engine, a, b, hint, tick} = booth(t)
  hint({type: "crossfade", from_ms: 48_000})
  a.at(48)
  tick(500)
  engine.playPause("b")
  tick(12_000)
  assert.equal(a.paused, false)
  assert.equal(b.paused, true)
  assert.equal(engine.sessionDeck(), "a")
  assert.equal(engine.snapshot().xfadePos, 0)
})

for (const [deck, curve] of [["a", "smooth"], ["b", "sharp"]]) {
  test(`the Baby pad shares the two deck gains and releases the ${curve} manual curve`, async t => {
    const connections = new Map()
    t.mock.method(AudioNodeStub.prototype, "connect", function(next) { connections.set(this, next) })
    const {engine, tick} = await scratchBooth(t, "layered-pad")
    engine.stopAll()
    engine.loadDeck(deck, {id: "layered-pad", src: "record"})
    engine.setCrossfaderCurve(curve)
    engine.setCrossfader(.5)
    const gains = ["a", "b"].map(id => connections.get(engine.decks[id].gain).gain)
    const manual = gains.map(g => g.value)
    const targets = gains.map(gain => t.mock.method(gain, "setTargetAtTime"))
    assert.ok(engine.startAutoScratch(deck, "baby").ok)
    tick(16)
    assert.deepEqual(targets.map(g => g.mock.calls[0].arguments[0]), [.5, .5])
    assert.deepEqual(targets.map(g => g.mock.calls[1].arguments[0]), manual)
    assert.ok(targets[0].mock.calls[1].arguments[1] > targets[0].mock.calls[0].arguments[1])
    engine.stopAutoScratch(deck)
    assert.deepEqual(gains.map(g => g.value), manual)
  })
}

test("a pad leaves a settled fader alone during pickup despite floating point residue", async t => {
  const connections = new Map()
  t.mock.method(AudioNodeStub.prototype, "connect", function(next) { connections.set(this, next) })
  const {engine} = await scratchBooth(t, "settled-pad")
  engine.stopAll()
  engine.loadDeck("a", {id: "settled-pad", src: "recording"})
  engine.setCrossfader(1)
  const gains = ["a", "b"].map(id => connections.get(engine.decks[id].gain).gain)
  gains[0].value = 0
  gains[1].value = .9999999979388464
  const targets = gains.map(gain => t.mock.method(gain, "setTargetAtTime"))
  assert.ok(engine.startAutoScratch("a", "baby").ok)
  assert.deepEqual(targets.map(g => g.mock.calls[0].arguments[0]), [.5, .5])
  engine.stopAutoScratch("a")
})

async function grooveBooth(t) {
  const rig = await scratchBooth(t, "pad-groove")
  const {engine} = rig
  // The recording is 100 BPM with a 180 ms pickup; its catalog tag says 120.
  const samples = new Float32Array(8 * 8000)
  for (let at = 1440; at < samples.length - 400; at += 4800) {
    for (let i = 0; i < 400; i++) samples[at + i] = Math.sin(i * .13) * Math.exp(-i / 100)
  }
  const audio = {length: samples.length, duration: 8, sampleRate: 8000, numberOfChannels: 1, getChannelData: () => samples}
  await loadPeaks("groove-bed", "groove-bed", {decodeAudioData: async () => audio})
  engine.stopAll()
  engine.loadDeck("a", {id: "groove-bed", src: "recording", bpm: 120}, {autoplay: true})
  engine.loadDeck("b", {id: "pad-groove", src: "pad"})
  engine.setAuto(false)
  return {...rig, audio}
}

test("a pad pressed between beats waits for the playing record's attack and follows its live rate", async t => {
  const {engine, a, audio, commands, tick} = await grooveBooth(t)
  engine.setVinylMode("a", true)
  engine.setRate("a", 1.1)
  a.at(2.2)
  engine.decks.a.playDecoded(audio, 2.2)
  const clock = engine.ctx.currentTime
  assert.equal(engine.startAutoScratch("b", "transform").ok, true)
  const pattern = commands.findLast(c => c.type === "pattern")
  assert.ok(pattern, "arm a trajectory on the render clock")
  // Next kick at source 2.58 s; one turn per 600 ms source beat.
  assert.ok(Math.abs(pattern.start - clock - .38 / 1.1) < .012)
  assert.ok(Math.abs(pattern.period - .6 / 1.1) < .012)
  tick(16)
  assert.equal(engine.snapshot().xfadePos, 0, "leave the backing track open during the pickup")
  engine.stopAutoScratch("b")
  assert.equal(commands.at(-1).type, "stop", "release before the beat cancels the attack")
})

test("changing the subdivision queues the new speed on a beat and a seek reanchors the held pad", async t => {
  const {engine, a, commands, tick} = await grooveBooth(t)
  a.at(2.2)
  assert.ok(engine.startAutoScratch("b", "chop").ok)
  engine.setAutoScratchRate("b", 3)
  let pattern = commands.findLast(c => c.type === "pattern")
  assert.ok(Math.abs(pattern.period - .3) < .01)
  engine.cueTo("a", 4200)
  tick(16)
  const reanchored = commands.findLast(c => c.type === "pattern")
  assert.notEqual(reanchored, pattern, "follow a seek on the playing record")
  assert.ok(Math.abs(reanchored.start - engine.ctx.currentTime - .18) < .012)
})

test("changing the backing record after the pad attack cannot replay the held phrase", async t => {
  const {engine, a, commands, tick} = await grooveBooth(t)
  a.at(2.2)
  assert.ok(engine.startAutoScratch("b", "transform").ok)
  const original = commands.findLast(command => command.type === "pattern")
  engine.ctx.currentTime = original.start + .2
  a.at(2.78)
  tick(16)
  engine.cueTo("a", 4200)
  tick(16)
  assert.equal(commands.filter(command => command.type === "pattern").length, 1)
  engine.ctx.currentTime = original.end + .01
  tick(16)
  assert.equal(engine.scratchPosSec("b"), null)
  assert.equal(engine.snapshot().xfadePos, 0)
})

test("the scratch pad waits for a running blend, which ends whole", async t => {
  const {engine, a, hint, tick} = await scratchBooth(t, ["blend-out", "blend-in"])
  engine.stopAll()
  engine.loadDeck("a", {id: "blend-out", src: "out"}, {autoplay: true})
  hint(null, "blend-in")
  a.at(3)
  assert.ok(engine.fireManual("crossfade").ok)
  await Promise.resolve()
  tick(2000)
  for (const deck of ["a", "b"]) {
    assert.deepEqual(engine.startAutoScratch(deck, "baby"), {ok: false, reason: "busy"})
    engine.stopAutoScratch(deck)
  }
  tick(10_000)
  assert.equal(a.paused, true)
  assert.equal(engine.snapshot().xfadePos, 1)
  assert.equal(engine.startAutoScratch("a", "baby").reason === "busy", false, "and is back after it")
})

test("PLAY cannot open a second voice on a parked record under the scratch pad", async t => {
  const {engine, b} = await grooveBooth(t)
  engine.cueTo("b", 1200)
  assert.ok(engine.startAutoScratch("b", "baby").ok)
  engine.playPause("b")
  assert.equal(b.paused, true)
  assert.equal(engine.sessionDeck(), "a")
  engine.stopAutoScratch("b")
  assert.equal(engine.snapshot().b.playing, false)
  assert.equal(engine.decks.b.platterTime(), 1.2)
  engine.playPause("b")
  assert.equal(engine.snapshot().b.playing, true)
})

for (const auto of [true, false]) {
  test(`the record the room heard is over while the pad scratches the next one, Auto ${auto ? "on: the pad gives the fader to it" : "off: the fader goes back to the hand"}`, async t => {
    const {engine, a} = await grooveBooth(t)
    engine.setAuto(auto)
    engine.setCrossfader(0)
    engine.playPause("b")
    assert.ok(engine.startAutoScratch("b", "baby").ok)
    a.end()
    engine.stopAutoScratch("b")
    assert.equal(engine.snapshot().b.playing, true)
    assert.equal(engine.snapshot().xfadePos, auto ? 1 : 0)
  })
}

for (const [what, before, after, at] of [
  ["PLAY started the other record again", () => {}, e => e.playPause("a"), 0],
  ["another player paused the booth", () => {}, e => e.pauseAll(), 0],
  ["the DJ moved the fader after the end", () => {}, e => { e.setCrossfader(.3); e.setCrossfader(0) }, 0],
  ["the DJ had moved it before the end", e => { e.setCrossfader(.3); e.setCrossfader(0) }, () => {}, 1],
]) {
  test(`the pad ends after the record the room heard: ${what}`, async t => {
    const {engine, a} = await grooveBooth(t)
    engine.setAuto(true)
    engine.setCrossfader(0)
    engine.playPause("b")
    assert.ok(engine.startAutoScratch("b", "baby").ok)
    before(engine)
    a.end()
    after(engine)
    engine.stopAutoScratch("b")
    assert.equal(engine.snapshot().xfadePos, at)
  })
}

test("a preview that runs out while the pad scratches a parked record leaves the fader alone", async t => {
  const {engine, a} = await grooveBooth(t)
  engine.setAuto(true)
  for (const deck of ["a", "b", "b"]) engine.playPause(deck)
  assert.ok(engine.loadDeck("a", {id: "no-copy", src: "no-copy", bpm: 120}))
  engine.setCrossfader(0)
  engine.cueButton("a", true)
  assert.ok(engine.startAutoScratch("b", "baby").ok)
  Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
  a.dispatchEvent(new Event("pause"))
  engine.stopAutoScratch("b")
  assert.equal(engine.snapshot().xfadePos, 0)
})

test("without attacks the pad starts on the press at the tagged tempo or a neutral 120 BPM", async t => {
  const {engine, commands} = await scratchBooth(t, "quiet-pad")
  for (const bpm of [90, null]) {
    engine.stopAll()
    engine.loadDeck("b", {id: "quiet-pad", src: "pad", bpm})
    assert.ok(engine.startAutoScratch("b", "baby").ok)
    const {start, period} = commands.findLast(c => c.type === "pattern")
    assert.equal(start, engine.ctx.currentTime)
    assert.equal(period, bpm ? 2 / 3 : .5)
    engine.stopAutoScratch("b")
  }
})

test("a pad at a silent lead-in plays the first nearby sound and releases at the chosen cue", async t => {
  const {engine, commands} = await grooveBooth(t)
  engine.stopAll()
  engine.loadDeck("b", {id: "groove-bed", src: "recording", bpm: 100})
  assert.ok(engine.startAutoScratch("b", "baby").ok)
  const stroke = commands.findLast(c => c.type === "pattern")
  assert.equal(stroke.start, engine.ctx.currentTime, "a parked record has no playing phase")
  assert.ok(Math.abs(stroke.center / 8000 - .18) <= .012, "take the first kick after the pickup")
  engine.stopAutoScratch("b")
  assert.equal(engine.decks.b.platterTime(), 0)
})

test("a scratch DROP sends one finite render-clock phrase with both hands already scored", async t => {
  const {engine, commands, tick} = await grooveBooth(t)
  assert.ok(engine.fireManual("chirp").ok)
  await Promise.resolve()
  const phrase = commands.findLast(c => c.type === "pattern")
  assert.ok(phrase && phrase.end > phrase.start, "arm the full gesture when PLAY is accepted")
  const count = commands.length
  tick(200)
  assert.equal(commands.slice(count).some(c => c.type === "scrub"), false, "no UI-driven hand motion")
})

test("repeat reports from a resting rate control cannot restart a pad", async t => {
  const {engine, commands} = await grooveBooth(t)
  assert.ok(engine.startAutoScratch("b", "baby").ok)
  for (let i = 0; i < 8; i++) engine.setAutoScratchRate("b", 2)
  assert.equal(commands.filter(c => c.type === "pattern").length, 1)
})

test("leaving the pad held after its last stroke gives the mix and the platter back", async t => {
  const {engine, commands, tick} = await grooveBooth(t)
  const now = engine.ctx.currentTime
  t.after(() => { engine.ctx.currentTime = now })
  engine.setCrossfader(.14)
  assert.ok(engine.startAutoScratch("b", "baby").ok)
  const phrase = commands.findLast(c => c.type === "pattern")
  engine.ctx.currentTime = phrase.end + .1
  tick(20)
  assert.equal(engine.scratchPosSec("b"), null)
  assert.equal(engine.snapshot().xfadePos, .14)
  assert.equal(commands.filter(c => c.type === "pattern").length, 1)
})

test("an extended scratch drop keeps the outgoing needle moving through the third count", async t => {
  const {engine, a, tick} = await grooveBooth(t)
  engine.setTransitionLength(16)
  a.at(2.58)
  assert.equal(engine.fireManual("scratch_cut").ok, true)
  await Promise.resolve()
  const clock = engine.ctx.currentTime
  t.after(() => { engine.ctx.currentTime = clock })
  engine.ctx.currentTime = clock + 1.30
  const first = engine.scratchPosSec("a")
  engine.ctx.currentTime += .09
  assert.ok(Math.abs(engine.scratchPosSec("a") - first) > .01,
    "the incoming deck is still parked and cannot carry a full-beat pad rest")
})

test("a scratch fired late in a beat lands the incoming record on a recorded attack", async t => {
  const {engine, a, tick, advances} = await grooveBooth(t)
  a.at(2.51)
  assert.equal(engine.fireManual("scratch_cut").ok, true)
  await Promise.resolve()
  tick(640)
  assert.equal(advances.length, 0)
  // Starting late in the beat at 1.98 s, finish the two counts at 3.18 s.
  tick(60)
  assert.deepEqual(advances.map(event => event.type), ["scratch_cut"])
})

test("an unattended scratch without a measured pulse lands a clean cut at the prepared cue", async t => {
  const warnings = []
  const {a, b, hint, advances, tick} = await scratchBooth(t, ["one", "silent-cut-next"], 1,
    {scratchPulseUnavailable: () => warnings.push(true)})
  hint({type: "chirp", from_ms: 48_000, to_ms: 1800}, "silent-cut-next")
  a.at(48.01)
  await Promise.resolve()
  tick(80)
  assert.deepEqual(warnings, [true])
  assert.deepEqual(advances.map(e => [e.type, e.toTrackId]), [["cut", "silent-cut-next"]])
  assert.equal(b.currentTime, 1.8)
})

test("releasing the scratch pad starts the waiting AUTO track at its prepared entry", async t => {
  const {engine, a, b, advances, hint} = await scratchBooth(t, "scratch-entry")
  hint({type: "cut", from_ms: 48_000, to_ms: 5000}, "scratch-entry")
  assert.equal(engine.startAutoScratch("b", "baby").ok, true)
  a.end()
  assert.equal(b.plays, 0)
  engine.stopAutoScratch("b")
  assert.equal(b.plays, 1)
  assert.equal(b.currentTime, 5)
  await Promise.resolve()
  assert.deepEqual(advances.map(event => event.toTrackId), ["scratch-entry"])
})

test("a delayed vinyl drop reserves its receiving record until the handoff lands", async t => {
  const {engine, a, b, hint, advances, tick} = await scratchBooth(t, "vinyl-record")
  a.at(30)
  hint({type: "brake", from_ms: 48_000, to_ms: 2400}, "vinyl-record", "first-show")
  assert.equal(engine.fireHint().ok, true)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  assert.equal(engine.eject("b"), false)
  assert.equal(engine.sessionDeck(), "a")
  engine.cueButton("b", true)
  engine.jogTouch("b", true)
  assert.equal(b.plays, 1)
  assert.deepEqual(advances, [])
  hint({type: "cut", from_ms: 50_000, to_ms: 2400}, "vinyl-record", "next-show")
  tick(3000)
  assert.equal(b.currentTime, 2.4)
  assert.equal(b.plays, 1)
  assert.equal(engine.snapshot().b.trackId, advances[0].toTrackId)
  assert.equal(advances[0].setId, "first-show")
  engine.stopAll()
  assert.equal(engine.eject("b"), true)
})

test("stopping a vinyl drop releases the reserved deck without a delayed restart", async t => {
  const {engine, b, hint, tick} = await scratchBooth(t, "stopped-vinyl")
  hint({type: "brake", from_ms: 48_000}, "stopped-vinyl")
  engine.fireHint()
  await Promise.resolve()
  engine.stopAll()
  assert.equal(engine.loadDeck("b", {id: "new", src: "new"}), true)
  tick(3000)
  assert.equal(b.plays, 1)
  assert.equal(b.paused, true)
})

async function preparedDrop(t, type, fromId = "a", accepted = false, callbacks = {}) {
  const out = "drop-out-" + t.name, into = "drop-in-" + t.name
  const refused = [], start = [], scheduled = []
  const rig = await scratchBooth(t, [out, into], 2, {entryRefused: e => refused.push(e.deck), ...callbacks}, ({engine, hint, a, b}) => {
    // Mount the intended pair before decoding, just as the console does with its two recording slots.
    engine.stopAll()
    engine.loadDeck(fromId, {id: out, src: out, bpm: 120}, {autoplay: true})
    const outgoing = fromId === "a" ? a : b
    outgoing.at(3)
    hint({type, from_ms: 48_000, to_ms: 1500}, into)
  })
  const {engine, a, b} = rig
  const toId = fromId === "a" ? "b" : "a", from = fromId === "a" ? a : b, to = fromId === "a" ? b : a
  engine.cueTo(toId, 2750)
  const gate = Promise.withResolvers()
  t.mock.method(to, "play", () => { to.paused = false; return gate.promise })
  const create = engine.ctx.createBufferSource.bind(engine.ctx)
  t.mock.method(engine.ctx, "createBufferSource", () => {
    const node = create()
    let timer
    node.start = (when, offset) => {
      scheduled.push({when, offset})
      if (when <= engine.ctx.currentTime) start.push(offset)
      else timer = setTimeout(() => start.push(offset), (when - engine.ctx.currentTime) * 1000)
    }
    node.stop = () => clearTimeout(timer)
    return node
  })
  assert.equal(engine.fireManual(type).ok, true)
  if (accepted) {
    gate.resolve()
    await Promise.resolve()
  }
  return {...rig, from, to, fromId, toId, gate, start, scheduled, refused}
}

test("the next recording and both faders are queued at the end of a DROP before the UI can stall", async t => {
  const ramps = []
  t.mock.method(Param.prototype, "linearRampToValueAtTime", function(value, when) {
    this.value = value
    ramps.push({value, when})
  })
  const {engine, commands, scheduled, start} = await preparedDrop(t, "scratch_cut", "a", true)
  const phrase = commands.findLast(c => c.type === "pattern")
  assert.deepEqual(scheduled, [{when: phrase.end, offset: 2.75}])
  assert.deepEqual(start, [], "the incoming cue is reserved in the future")
  const fades = ramps.filter(r => Math.abs(r.when - phrase.end - .06) < .0001)
  assert.deepEqual(fades.map(r => r.value).sort(), [0, 1])
  assert.equal(engine.sessionDeck(), "a")
})

test("canceling the scheduled scratch entry cannot mute a later native record at the old landing", async t => {
  const {engine, toId, commands} = await preparedDrop(t, "chirp", "a", true)
  const phrase = commands.findLast(c => c.type === "pattern")
  const mute = engine.decks[toId].mediaGain.gain
  const cancellation = t.mock.method(mute, "cancelScheduledValues")
  engine.stopAll()
  assert.ok(cancellation.mock.calls.some(c => c.arguments[0] <= phrase.end))
  assert.equal(mute.value, 1)
})

for (const [side, type] of [["b", "spinback"], ["a", "scribble"], ["b", "scratch_cut"], ["a", "chirp"], ["b", "transform"]]) {
  test(`${type} plays at deck level and the next jog keeps its scratch boost`, async t => {
    const {engine, scratchLevels} = await preparedDrop(t, type, side, true)
    const level = scratchLevels[side === "a" ? 0 : 1]
    const outgoing = engine.decks[side]
    const repeats = outgoing.echoSend.gain.value / (1 - outgoing.feedback.gain.value)
    assert.ok(Math.abs(level.value * (1 + repeats) - 1) < 1e-6, "reserve room for the dry stroke and its full echo return")
    if (type === "chirp" || type === "transform") assert.ok(repeats > 0, "the gated stroke keeps its echo")
    engine.cancelTransition()
    engine.jogTouch(side, true)
    assert.equal(level.value, 1.5, "a manual scratch keeps its boost")
    engine.jogTouch(side, false)
  })
}

for (const side of ["a", "b"]) {
  test(`a hand scratch on ${side} shares the room with the opposite record until the DJ cuts it`, async t => {
    const edges = new Map()
    t.mock.method(AudioNodeStub.prototype, "connect", function(next) { edges.set(this, next) })
    const {engine} = await scratchBooth(t, [])
    const track = "jog-overlap-" + side
    const samples = Float32Array.of(side === "a" ? 1 : .125)
    await loadPeaks(track, track, {decodeAudioData: async () => ({
      length: 1, sampleRate: 8000, duration: 1 / 8000, numberOfChannels: 1, getChannelData: () => samples
    })})
    const peak = side === "a" ? Math.SQRT1_2 : .125 * 1.5
    const bed = side === "a" ? "b" : "a"
    engine.stopAll()
    engine.loadDeck(bed, {id: "bed", src: "bed"}, {autoplay: true})
    engine.loadDeck(side, {id: track, src: track})
    engine.setCrossfaderCurve("sharp")
    engine.setCrossfader(.5)
    const leftFader = edges.get(engine.decks.a.gain), rightFader = edges.get(engine.decks.b.gain)
    const room = edges.get(leftFader).gain
    assert.equal(edges.get(leftFader), edges.get(rightFader))
    engine.jogTouch(side, true)
    assert.equal(engine.snapshot().xfadePos, .5)
    assert.ok(Math.abs(room.value * (1 + peak) - 1) < 1e-6)
    engine.setCrossfader(bed === "a" ? 0 : 1)
    assert.equal(room.value, 1, "the cut hides the scratch and keeps the backing record at full level")
    engine.setCrossfader(.5)
    assert.ok(room.value < 1)
    engine.setDeckLevel(bed, .15)
    assert.equal(room.value, 1, "a quiet backing fader leaves space")
    engine.setDeckLevel(bed, 1)
    assert.ok(room.value < 1)
    engine.jogTouch(side, false)
    assert.equal(room.value, 1, "release hands the original mix back")
    engine.jogTouch(side, true)
    engine.stopAll()
    assert.equal(room.value, 1, "a forced stop releases the scratch mix")
    engine.jogTouch(side, false)
    engine.jogTouch(side, true)
    assert.equal(room.value, 1, "a solo scratch keeps its own level")
  })
}

test("manual scratches keep their lift on quiet records and respect the peaks of a new load", async t => {
  const {engine, scratchLevels} = await scratchBooth(t, "quiet-platter")
  const level = scratchLevels[1]
  const load = id => engine.loadDeck("b", {id, src: id})
  assert.ok(load("quiet-platter"))
  engine.jogTouch("b", true)
  assert.equal(level.value, 1.5)
  engine.jogTouch("b", false)

  const hot = new Float32Array(8000)
  hot[7998] = -1.1
  await loadPeaks("loud-platter", "loud-platter", {decodeAudioData: async () => ({
    length: hot.length, sampleRate: 8000, duration: 1, numberOfChannels: 1, getChannelData: () => hot
  })})
  assert.ok(load("loud-platter"))
  engine.jogTouch("b", true)
  assert.ok(Math.abs(level.value * Math.abs(hot[7998]) - Math.SQRT1_2) < 1e-6)
  engine.jogTouch("b", false)
  assert.ok(engine.startAutoScratch("b", "transform").ok)
  assert.ok(level.value < 1)
  engine.stopAutoScratch("b")
})

test("a chirp reserves room for the feedback already on the outgoing deck", async t => {
  const {engine, gate, scratchLevels} = await preparedDrop(t, "chirp")
  const deck = engine.decks.a
  deck.feedback.gain.setValueAtTime(0.8, engine.ctx.currentTime)
  gate.resolve()
  await Promise.resolve()
  assert.equal(deck.feedback.gain.value, 0.8)
  assert.equal(deck.echoSend.gain.value, 0.3)
  assert.ok(Math.abs(scratchLevels[0].value - 0.4) < 1e-6)
})

for (const [fromId, type] of [["a", "brake"], ["b", "scratch_cut"], ["a", "spinback"],
                               ["b", "chirp"], ["a", "transform"], ["b", "scribble"]]) {
  test(`${type} primes privately and lands once on the selected cue from ${fromId}`, async t => {
    const {engine, toId, from, to, start, advances, gate, tick} = await preparedDrop(t, type, fromId)
    const deck = engine.decks[toId]
    assert.equal(deck.mediaGain.gain.value, 0)
    assert.equal(engine.sessionDeck(), fromId)
    assert.deepEqual(advances, [])
    tick(400)
    assert.equal(from.paused, false)
    assert.equal(from.playbackRate, 1)
    gate.resolve()
    await Promise.resolve()
    to.currentTime = 3.65 // the muted native clock has run on past the cue
    assert.equal(engine.snapshot()[toId].playing, false)
    assert.equal(engine.snapshot()[toId].posMs, 2750)
    assert.equal(engine.sessionDeck(), fromId)
    assert.equal(engine.fireManual("cut").ok, false)
    assert.deepEqual(start, [])
    tick(3000)
    assert.deepEqual(start, [2.75])
    assert.deepEqual(advances.map(e => [e.deck, e.type]), [[toId, type]])
    assert.equal(engine.sessionDeck(), toId)
  })
}

for (const [type, side, release] of [["brake", "a", .3], ["scratch_cut", "b", .06],
  ["spinback", "a", .06], ["chirp", "b", .35], ["transform", "a", .35], ["scribble", "b", .06]]) {
  test(`the PA measures ${type} from its actual start through the audible drop from ${side}`, async t => {
    const {engine, from, gate, tick, commands, advances} = await preparedDrop(t, type, side, false, {programScore() {}})
    const ctx = engine.ctx, previousTime = ctx.currentTime
    t.after(() => { ctx.currentTime = previousTime })
    from.dispatchEvent(new Event("playing"))
    await new Promise(resolve => setImmediate(resolve))
    const requests = () => commands.filter(c => c?.id && typeof c.start === "number")
    ctx.currentTime = 7
    tick(320)
    assert.deepEqual(requests(), [], "private preflight leaves the PA reading alone")
    gate.resolve()
    await Promise.resolve()
    assert.deepEqual(requests(), [], "an unfinished gesture cannot publish a landing")
    ctx.currentTime = 9.5
    tick(3000)
    assert.equal(advances[0].type, type)
    // Brake lands on its callback. The pre-scheduled scratch lands at its scored time,
    // including when the main thread receives completion late.
    const landing = type === "brake" ? 9.5 : commands.findLast(c => c?.type === "pattern").end
    assert.deepEqual(requests().map(({start, end}) => [start, end]), [[3, landing + release + 4]])
  })
}

for (const accepted of [false, true]) {
  for (const action of ["cue", "stop", "fader", "replace"]) {
    test(`revoking a ${accepted ? "running" : "waiting"} scratch by ${action} cannot drop later`, async t => {
      const {engine, from, to, toId, advances, start, gate, tick, hint} = await preparedDrop(t, "scratch_cut", "a", accepted)
      if (accepted) tick(150)
      if (action === "cue") engine.cueTo(toId, 4500)
      if (action === "stop") engine.stopAll()
      if (action === "fader") engine.setCrossfader(0.27)
      if (action === "replace") hint(null, "replacement-drop")
      gate.resolve()
      await Promise.resolve()
      tick(4000)
      assert.equal(to.paused, true)
      assert.equal(engine.decks[toId].mediaGain.gain.value, 1)
      assert.deepEqual(advances, [])
      if (accepted && action !== "stop") {
        assert.equal(start.length, 1)
        assert.notEqual(start[0], 2.75) // the outgoing scratch, never the receiving cue
      } else {
        assert.deepEqual(start, [])
      }
      assert.equal(from.paused, action === "stop")
      if (action === "cue") assert.equal(to.currentTime, 4.5)
      if (action === "fader") assert.equal(engine.snapshot().xfadePos, 0.27)
      if (action === "replace") assert.equal(engine.snapshot()[toId].trackId, "replacement-drop")
    })
  }
}

for (const [fromId, type] of [["a", "brake"], ["b", "scratch_cut"]]) {
  test(`a rejected ${type} preflight stays on ${fromId} and gives headphones back`, async t => {
    const reads = []
    const {engine, from, to, toId, gate, advances, start, refused, tick} =
      await preparedDrop(t, type, fromId, false, {programScore: reading => reads.push(reading)})
    gate.reject(Error("not playing"))
    await Promise.resolve()
    tick(5000)
    assert.deepEqual(refused, [toId])
    assert.deepEqual(advances, [])
    assert.deepEqual(reads, [])
    assert.deepEqual(start, [])
    assert.equal(from.paused, false)
    assert.equal(to.paused, true)
    assert.equal(to.currentTime, 2.75)
    assert.equal(engine.decks[toId].mediaGain.gain.value, 1)
    assert.equal(engine.sessionDeck(), fromId)
  })
}

test("rescuing a scratch immediately returns actual outgoing samples even if native play stalls", async t => {
  const {engine, from, toId, start, tick} = await preparedDrop(t, "scratch_cut", "b", true)
  tick(160)
  const stalled = Promise.withResolvers()
  t.mock.method(from, "play", () => { from.paused = false; return stalled.promise })
  engine.cueTo(toId, 4500)
  assert.equal(engine.sessionDeck(), "b")
  assert.ok(engine.decks.b.entry)
  assert.ok(start[0] >= 2.75 && start[0] < 3.25)
  assert.equal(engine.decks[toId].dropCue, null)
  engine.cueTo("b", 3000)
  engine.beatLoop("b", 2)
  engine.cueTo("b", 3250)
  assert.equal(engine.loopState("b").on, true)
  engine.ctx.currentTime += 1.08
  tick(20)
  assert.ok(Math.abs(engine.decks.b.positionMs() - 3330) <= 32)
  assert.equal(engine.decks.b.mediaGain.gain.value, 0)
  engine.cueTo("b", 6000)
  assert.equal(engine.loopState("b").on, false)
  assert.equal(engine.decks.b.positionMs(), 6000)
  assert.equal(engine.decks[toId].platterTime(), 4.5) // remains the operator's newly selected cue
  stalled.resolve()
})

test("a refused private input keeps the loop that is carrying the dance floor", async t => {
  const {engine, a, b, hint} = await scratchBooth(t, "looped-vinyl-in")
  engine.setAuto(false)
  a.at(3)
  engine.beatLoop("a", 4)
  hint(null, "looped-vinyl-in")
  t.mock.method(b, "play", () => Promise.reject(Error("unavailable")))
  engine.fireManual("brake")
  await Promise.resolve()
  assert.equal(engine.loopState("a").on, true)
  assert.equal(a.paused, false)
})

test("a scratch with both decks already playing neither rewinds nor silences the receiver", async t => {
  const reads = []
  const {engine, a, b, hint, advances, tick} = await scratchBooth(t, "one", 1, {programScore: r => reads.push(r)})
  a.at(3)
  hint(null, "already-playing-no-buffer")
  engine.playPause("b")
  b.at(4.25)
  engine.setCrossfader(0.15)
  assert.equal(engine.fireManual("scratch_cut").ok, true)
  assert.equal(b.plays, 1)
  assert.equal(engine.decks.b.mediaGain.gain.value, 1)
  b.at(5.1)
  tick(1200)
  assert.equal(b.plays, 1)
  assert.equal(b.currentTime, 5.1)
  assert.equal(b.paused, false)
  assert.deepEqual(advances.map(e => e.type), ["scratch_cut"])
  assert.deepEqual(reads, [], "an already audible deck has no separate entry to measure")
})

test("ending while the private input opens lands a single cut at the prepared cue", async t => {
  const {from, to, gate, advances, start, engine, toId} = await preparedDrop(t, "brake")
  from.end()
  assert.deepEqual(advances, [])
  gate.resolve()
  await Promise.resolve()
  assert.deepEqual(advances.map(e => e.type), ["cut"])
  assert.deepEqual(start, [2.75])
  assert.equal(to.currentTime, 2.75)
  assert.equal(engine.sessionDeck(), toId)
})

test("missing receiving audio uses an acknowledged cut without decoding on the playback path", async t => {
  const fallback = []
  const {a, b, hint, engine, advances} = booth(t, {dropUnavailable: () => fallback.push(advances.at(-1)?.type)})
  hint({type: "brake"}, "evicted-receiver")
  const gate = Promise.withResolvers()
  t.mock.method(b, "play", () => { b.paused = false; return gate.promise })
  t.mock.method(globalThis, "fetch", () => { throw Error("unexpected fetch on the playback path") })
  assert.equal(engine.fireManual("brake").ok, true)
  assert.equal(a.paused, false)
  assert.deepEqual(advances, [])
  gate.resolve()
  await Promise.resolve()
  assert.deepEqual(advances.map(e => e.type), ["cut"])
  assert.deepEqual(fallback, ["cut"])
})

test("the incoming record also stays reserved throughout a scratch drop", async t => {
  const {engine, a, b, hint, tick} = await scratchBooth(t, ["one", "scratch-ready-the"])
  a.at(3)
  hint(null, "scratch-ready-the")
  assert.equal(engine.fireManual("scratch_cut").ok, true)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  assert.equal(engine.eject("b"), false)
  assert.equal(engine.sessionDeck(), "a")
  tick(1100)
  assert.equal(b.plays, 1)
  assert.equal(engine.snapshot().b.trackId, "scratch-ready-the")
})

for (const type of ["fade", "crossfade", "echo", "filter", "lowpass", "bass_swap", "brake"]) {
  test(`${type} cleanup leaves the next record available for headphone preview`, async t => {
    const {engine, a, b, hint, tick} = booth(t)
    hint(null)
    assert.equal(engine.fireManual(type).ok, true)
    await Promise.resolve()
    engine.playPause("a")
    assert.equal(hint(null, "three"), "a")
    engine.setRate("a", 1.06)
    engine.cueButton("a", true)
    assert.equal(a.paused, false)
    tick(12_000)
    tick(1000) // let the echo tail finish
    assert.equal(b.paused, false)
    assert.equal(a.paused, false)
    assert.equal(a.playbackRate, 1.06)
    engine.cueButton("a", false)
    assert.equal(a.paused, true)
  })
}

test("the tail of a scratch drop preserves the next record's prepared loop", async t => {
  const {engine, a, b, hint, tick} = await scratchBooth(t, ["one", "scratch-ready-the"])
  a.at(3)
  hint(null, "scratch-ready-the")
  assert.equal(engine.fireManual("scratch_cut").ok, true)
  await Promise.resolve()
  tick(1100)
  assert.equal(b.plays, 1)
  assert.equal(hint(null, "three"), "a")
  engine.beatLoop("a", 4)
  tick(300)
  assert.equal(engine.loopState("a").on, true)
})

test("a breather releases the planned track without resetting a reload during the gap", async t => {
  const {engine, a, b, hint, breath, advances, tick} = booth(t)
  hint(breath)
  a.at(56)
  a.end()
  tick(8)
  assert.equal(engine.loadDeck("a", {id: "three", src: "three", bpm: 120}), true)
  engine.beatLoop("a", 4)
  tick(2500)
  assert.equal(b.plays, 1)
  await Promise.resolve()
  assert.deepEqual(advances.map(event => event.toTrackId), ["two"])
  assert.equal(engine.loopState("a").on, true)
})

test("rescuing a scratch drop immediately returns the record to the jog", async t => {
  const {engine, a, b, hint, tick} = await scratchBooth(t, ["one", "scratch-ready-rescuing"])
  a.at(3)
  hint(null, "scratch-ready-rescuing")
  assert.equal(engine.fireManual("scratch_cut").ok, true)
  await Promise.resolve()
  assert.equal(engine.cancelTransition().ok, true)
  engine.jogTouch("a", true)
  engine.jogTurn("a", 59)
  tick(1100)
  assert.equal(a.paused, true)
  assert.ok(Math.abs(engine.scratchPosSec("a") - 3.45) < 0.001)
  engine.jogTouch("a", false)
  assert.equal(a.paused, false)
  assert.ok(Math.abs(a.currentTime - 3.45) < 0.001)
  assert.equal(b.plays, 1)
  assert.equal(b.paused, true)
})

test("stopping a scratch drop cannot silence a new scratch pad on its next tick", async t => {
  const {engine, b, hint, tick, commands} = await scratchBooth(t, ["one", "scratch-ready-stopping"])
  hint(null, "scratch-ready-stopping")
  assert.equal(engine.fireManual("scratch_cut").ok, true)
  await Promise.resolve()
  engine.stopAll()
  assert.equal(engine.startAutoScratch("a", "baby").ok, true)
  const firstCommand = commands.length
  tick(100)
  assert.ok(commands.slice(firstCommand).every(command => command.type === "scrub"))
  assert.notEqual(engine.scratchPosSec("a"), null)
  engine.stopAutoScratch("a")
  assert.equal(engine.scratchPosSec("a"), null)
  assert.equal(b.plays, 1)
  assert.equal(b.paused, true)
})

test("stopping an echo turns off its indicator once", async t => {
  const lights = []
  const {engine, hint, tick} = booth(t, {echoState: ({on}) => lights.push(on)})
  hint(null)
  assert.equal(engine.fireManual("echo").ok, true)
  await Promise.resolve()
  engine.stopAll()
  assert.deepEqual(lights, [true, false])
  tick(12_000)
  assert.deepEqual(lights, [true, false])
})

test("a rescued echo cannot turn off the next echo early", async t => {
  const lights = []
  const {engine, hint, tick} = booth(t, {echoState: ({on}) => lights.push(on)})
  hint(null)
  assert.equal(engine.fireManual("echo").ok, true)
  await Promise.resolve()
  tick(2000)
  assert.equal(engine.cancelTransition().ok, true)
  assert.equal(engine.fireManual("echo").ok, true)
  await Promise.resolve()
  tick(5000)
  assert.deepEqual(lights, [true, false, true])
  tick(2000)
  assert.deepEqual(lights, [true, false, true, false])
})

test("an early bass swap rescue leaves the incoming deck ready to play with flat bass", async t => {
  const {engine, b, hint} = booth(t)
  hint(null)
  assert.equal(engine.fireManual("bass_swap").ok, true)
  await Promise.resolve()
  // The stub applies future ramps immediately. Web Audio still reads -24 dB before the swap.
  engine.decks.b.bass.gain.value = -24
  assert.equal(engine.cancelTransition().ok, true)
  engine.playPause("b")
  assert.equal(b.paused, false)
  assert.equal(engine.decks.b.bass.gain.value, 0)
})

for (const type of ["crossfade", "fade", "filter", "lowpass", "echo", "bass_swap", "brake"]) {
  test(`holding CUE on the same outgoing record survives ${type} cleanup`, async t => {
    const {engine, a, b, hint, tick} = booth(t)
    hint(null)
    assert.equal(engine.fireManual(type).ok, true)
    await Promise.resolve()
    engine.cueButton("a", true)
    engine.cueButton("a", false)
    engine.cueButton("a", true)
    assert.equal(a.paused, false)
    engine.setRate("a", 1.06)
    tick(12_000)
    tick(1000)
    assert.equal(a.paused, false)
    assert.equal(a.playbackRate, 1.06)
    assert.equal(b.paused, false)
    engine.cueButton("a", false)
    assert.equal(a.paused, true)
    assert.equal(engine.sessionDeck(), "b")
  })
}

test("a manual LOAD distinguishes a silent gap from a session waiting for its next record", t => {
  const {engine, a, b, hint, breath, ends} = booth(t)
  const third = {id: "three", src: "three", bpm: 120}
  hint(null)
  b.readyState = 1
  a.end()
  assert.equal(engine.loadDeck("a", third), false)
  engine.stopAll()
  assert.equal(engine.loadDeck("a", {id: "one", src: "one"}, {autoplay: true}), true)
  hint(breath)
  b.ready()
  assert.equal(engine.loadDeck("a", third), false)
  a.end()
  assert.equal(engine.loadDeck("a", third), true)
  assert.equal(engine.snapshot().breather.fromTrackId, "one")
  engine.clearHint()
  assert.deepEqual(ends, [{trackId: "one"}])
  assert.equal(engine.snapshot().a.trackId, "three")
})

for (const method of ["LOAD", "set preload"]) {
  test(`replacing the outgoing record via ${method} turns off its echo light immediately`, async t => {
    const lights = []
    const {engine, a, b, hint, tick} = booth(t, {echoState: ({on}) => lights.push(on)})
    hint(null)
    assert.equal(engine.fireManual("echo").ok, true)
    await Promise.resolve()
    engine.playPause("a")
    assert.deepEqual(lights, [true])
    if (method === "LOAD") {
      assert.equal(engine.loadDeck("a", {id: "three", src: "three"}), true)
    } else {
      assert.equal(hint(null, "three"), "a")
    }
    assert.deepEqual(lights, [true, false])
    tick(12_000)
    assert.deepEqual(lights, [true, false])
    assert.equal(a.paused, true)
    assert.equal(b.paused, false)
  })
}

test("a browser without output selection cannot confirm a switch to the controller", async t => {
  const {engine} = booth(t)
  await assert.rejects(engine.setOutputDevice("numark"))
})

function restoreOutputStub(t, ctx) {
  const originalState = ctx.state, originalSink = ctx.sinkId
  t.after(() => {
    ctx.state = originalState
    ctx.sinkId = originalSink
    delete ctx.setSinkId
    delete ctx.resume
  })
}

test("a driver refusal resumes the running room on its original sink without delaying another choice", async t => {
  const {engine, a, b, advances} = booth(t)
  const {ctx} = engine, driver = Promise.withResolvers(), retry = Promise.withResolvers()
  restoreOutputStub(t, ctx)
  ctx.state = "running"
  ctx.sinkId = "room"
  ctx.setSinkId = async () => { ctx.state = "suspended"; await driver.promise }
  const resumes = []
  ctx.resume = () => { resumes.push(ctx.sinkId); return retry.promise }
  const move = engine.setOutputDevice("controller")
  driver.reject(new Error("driver unavailable"))
  await assert.rejects(move, /driver unavailable/)
  assert.deepEqual(resumes, ["room"])
  assert.equal(a.paused, false)
  assert.equal(b.paused, true)
  assert.deepEqual(advances, [])
  retry.resolve()
})

test("a refused output does not resume a paused, still-running, replaced or destroyed context", async t => {
  const {engine} = booth(t), {ctx} = engine
  restoreOutputStub(t, ctx)
  let resumes = 0
  ctx.resume = async () => { resumes++ }
  for (const cause of ["paused", "running", "replaced", "destroyed"]) {
    ctx.state = cause === "paused" ? "suspended" : "running"
    ctx.sinkId = "room"
    ctx.setSinkId = async () => {
      if (cause !== "running") ctx.state = "suspended"
      if (cause === "replaced") ctx.sinkId = "other"
      if (cause === "destroyed") engine.destroy()
      throw new Error("denied")
    }
    await assert.rejects(engine.setOutputDevice("headphones"), /denied/)
    assert.equal(resumes, 0, cause)
  }
})

test("a failed resume reports the suspended room only while it is still the same output", async t => {
  let warnings = 0
  const {engine} = booth(t, {roomOutputSuspended: () => warnings++})
  const {ctx} = engine
  restoreOutputStub(t, ctx)
  for (const replaced of [false, true]) {
    const resume = Promise.withResolvers()
    ctx.state = "running"
    ctx.sinkId = "room"
    ctx.setSinkId = async () => { ctx.state = "suspended"; throw new Error("driver unavailable") }
    ctx.resume = () => resume.promise
    await assert.rejects(engine.setOutputDevice("controller"), /driver unavailable/)
    if (replaced) ctx.sinkId = "working-room"
    resume.reject(new Error("hardware busy"))
    await Promise.resolve()
    assert.equal(warnings, 1)
  }
})

test("unplugging and reconnecting the four-channel output rewires the PFL during playback", t => {
  const modes = []
  const {a, engine} = booth(t, {cueMode: ({mode}) => modes.push(mode)})
  const {ctx} = engine
  engine.togglePfl("b")
  const changeChannels = count => {
    ctx.destination.maxChannelCount = count
    ctx.dispatchEvent(new Event("sinkchange"))
  }
  t.after(() => { ctx.destination.maxChannelCount = 2 })
  changeChannels(4)
  assert.equal(ctx.destination.channelCount, 4)
  changeChannels(2)
  assert.equal(ctx.destination.channelCount, 2)
  changeChannels(4)
  assert.equal(ctx.destination.channelCount, 4)
  assert.deepEqual(modes, ["stereo", "quad", "stereo", "quad"])
  assert.deepEqual(engine.pflState(), {a: false, b: true})
  assert.equal(a.paused, false)
})

for (const type of ["fade", "filter", "lowpass", "echo", "bass_swap", "brake"]) {
  test(`a loop prepared on the outgoing record survives ${type} cleanup`, async t => {
    const {engine, a, b, hint, tick} = booth(t)
    hint(null)
    assert.equal(engine.fireManual(type).ok, true)
    await Promise.resolve()
    if (!a.paused) engine.playPause("a")
    engine.cueTo("a", 1250)
    engine.beatLoop("a", 2)
    tick(12_000)
    tick(1000)
    assert.deepEqual(engine.loopState("a"), {on: true, startMs: 1250, endMs: 2250, beats: 2})
    assert.equal(a.paused, true)
    assert.equal(b.paused, false)
    assert.equal(engine.loadDeck("a", {id: "fresh", src: "fresh"}), true)
    assert.equal(engine.loopState("a").on, false)
  })
}

for (const mode of ["suggestion", "manual", "saved", "cued", "replacement"]) {
  test(`fade handoff keeps the intended channel envelope for ${mode}`, async t => {
    const {engine, hint, a, advances} = booth(t)
    const {a: out, b: into} = engine.decks
    hint({type: "fade", enabled: true, from_ms: 48000, to_ms: mode === "replacement" ? null : 0,
      reason: mode === "saved" ? null : "Queda de energia"})
    if (mode === "cued") engine.cueTo("b", 1500)
    const ramp = t.mock.method(into.gain.gain, "linearRampToValueAtTime")
    const start = engine.ctx.currentTime
    if (mode === "manual") assert.equal(engine.fireHint().ok, true)
    else a.at(48)
    await Promise.resolve()
    assert.equal(advances.length, 1)
    // A already fades through the crossfader. A second fade here squares its attenuation.
    assert.equal(out.gain.gain.value, mode === "suggestion" ? 1 : 0)
    const [target, end] = ramp.mock.calls.at(-1).arguments
    assert.equal(target, 1)
    assert.ok(Math.abs(end - start - (mode === "suggestion" ? 2.2 : 4.4)) < 1e-6)
  })
}

test("AUTO fits its crossfade to the section remaining after a prepared hot cue", async t => {
  const {engine, a, b, tick} = booth(t)
  engine.armHint({
    track: {id: "next", src: "next", duration_ms: 60_000, markers: [{type: "cue", source: "manual", role: "chorus", ms: 6000}]},
    transition: {type: "crossfade", from_ms: 48_000, to_ms: 0},
  })
  engine.cueTo("b", 4000)
  a.at(48)
  await Promise.resolve()
  assert.equal(b.currentTime, 4)
  tick(1900)
  assert.equal(a.paused, false)
  tick(400)
  assert.equal(a.paused, true)
  assert.equal(b.paused, false)
})

for (const [side, speed, seconds] of [["a", 1.2, 4.7], ["b", 1.2, 5], ["a", .8, 7.2], ["b", .8, 7.5]]) {
  test(`automatic crossfade fits the listening time on ${side} at ${speed}x`, async t => {
    const {engine, a, b, tick} = booth(t)
    const markers = side === "a" ? [] : [{type: "cue", source: "manual", role: "chorus", ms: 8000}]
    const fire = side === "a" ? 54 : 48
    engine.armHint({
      track: {id: "next", src: "next", duration_ms: 60000, markers},
      transition: {type: "crossfade", from_ms: fire * 1000, to_ms: 2000},
    })
    engine.setRate(side, speed)
    const ramps = t.mock.method(Param.prototype, "linearRampToValueAtTime")
    a.at(fire)
    await Promise.resolve()
    assert.equal(b.currentTime, 2)
    const ends = ramps.mock.calls.map(call => call.arguments[1] - engine.ctx.currentTime)
    assert.ok(ends.filter(end => Math.abs(end - seconds) < 1e-6).length >= 2, String(ends))
    tick(seconds * 1000 + 100)
    assert.equal(a.paused, false)
    tick(200)
    assert.equal(a.paused, true)
    assert.equal(b.paused, false)
  })
}

test("an old novelty cue or ordinary hot cue leaves the full automatic crossfade available", async t => {
  const {engine, a, tick} = booth(t)
  engine.armHint({
    track: {id: "next", src: "next", duration_ms: 60_000, markers: [
      {type: "cue", source: "auto", ms: 6000},
      {type: "cue", source: "manual", ms: 8000},
    ]},
    transition: {type: "crossfade", from_ms: 48_000, to_ms: 4000},
  })
  a.at(48)
  await Promise.resolve()
  tick(7000)
  assert.equal(a.paused, false)
  tick(1400)
  assert.equal(a.paused, true)
})

for (const playing of [false, true]) {
  test(`a hot cue moves the scratch pattern and its ${playing ? "playing" : "paused"} release point`, async t => {
    const {engine, b, tick} = await scratchBooth(t, "pad-record")
    engine.loadDeck("b", {id: "pad-record", src: "pad-record"}, {autoplay: playing})
    engine.cueTo("b", 1250)
    assert.equal(engine.startAutoScratch("b", "baby").ok, true)
    engine.cueTo("b", 4000)
    assert.equal(engine.scratchPosSec("b"), 4)
    tick(50)
    assert.ok(Math.abs(engine.scratchPosSec("b") - 4) < 0.2)
    engine.stopAutoScratch("b")
    assert.equal(b.currentTime, 4)
    assert.equal(b.paused, !playing)
  })
}

function preparePassage(rig, kind = "blend") {
  const {engine, hint} = rig
  hint({type: "echo", from_ms: 42_000, to_ms: 0})
  const pair = {from: "a", to: "b", fromLoad: engine.decks.a.loadToken, toLoad: engine.decks.b.loadToken}
  const audio = {duration: 60, sampleRate: engine.ctx.sampleRate, length: 60 * engine.ctx.sampleRate}
  return engine.armPassage(pair, {outgoing: audio, incoming: audio, outStart: 45, lead: 3, inStart: 2.5, blend: 2, fullBlend: true}, kind)
}

test("the saved Punch waits for the confirmed cue and survives a later knob adjustment", async t => {
  const restored = []
  const rig = booth(t, {punchApplied: ({level}) => restored.push(level)})
  const {engine, a} = rig
  preparePassage(rig)
  const {plan, pair} = engine.passage()
  engine.setPunch(.7)
  const mix = {out: engine.deckMix("a"), into: engine.deckMix("b"), punch: engine.punchLevel()}
  assert.ok(engine.armPassage(pair, {...plan, mix}, "cut").ok)
  engine.setPunch(.15)
  assert.equal(engine.passage().plan.mix.punch, .7)
  assert.ok(engine.confirmPassage().ok)
  assert.equal(engine.punchLevel(), .15)
  a.at(48)
  await Promise.resolve()
  assert.deepEqual(restored, [.7])
  assert.equal(engine.punchLevel(), .7)
})

test("arming reserves the pair without touching either transport, even at the AUTO boundary", t => {
  const rig = booth(t)
  const {a, b, engine, advances} = rig
  const initial = engine.snapshot()
  assert.equal(preparePassage(rig).ok, true)
  a.at(43)
  assert.equal(engine.snapshot().xfadePos, initial.xfadePos)
  assert.equal(engine.snapshot().auto, true)
  assert.equal(b.currentTime, 0)
  assert.equal(b.plays, 0)
  assert.deepEqual(advances, [])
  assert.equal(engine.fireHint().ok, false)
  assert.equal(engine.fireManual("cut").ok, false)
  a.at(49)
  assert.equal(engine.confirmPassage().ok, false)
  assert.equal(a.currentTime, 49)
  assert.equal(b.plays, 0)
  a.end()
  assert.equal(b.plays, 0)
  assert.deepEqual(rig.ends.map(e => e.trackId), ["one"])
})

test("Auto still makes the change of record that the DJ confirmed and a later touch withdrew", async t => {
  const rig = booth(t), {engine, a, b, advances, ends} = rig
  preparePassage(rig)
  assert.ok(engine.confirmPassage().ok)
  a.at(40)
  engine.jogTurn("a", 1)
  a.at(49)
  assert.deepEqual(advances, [], "not at the rehearsed point, which has gone by")
  a.end()
  await Promise.resolve()
  assert.deepEqual(advances.map(e => e.toTrackId), ["two"])
  assert.equal(b.plays, 1)
  assert.deepEqual(ends, [])
})

test("the incoming cue stays at its first sample when recalling the controls takes time", async t => {
  let engine
  const rig = booth(t, {mixApplied() { engine.ctx.currentTime += .012 }})
  engine = rig.engine
  const starts = []
  const create = engine.ctx.createBufferSource.bind(engine.ctx)
  t.mock.method(engine.ctx, "createBufferSource", () => {
    const source = create()
    source.start = (at, offset) => starts.push({at, offset})
    return source
  })
  const ramps = []
  t.mock.method(Param.prototype, "linearRampToValueAtTime", function(value, when) {
    ramps.push({value, when, scheduled: engine.ctx.currentTime})
    this.value = value
  })
  preparePassage(rig, "cut")
  const {plan, pair} = engine.passage()
  const into = {...engine.deckMix("b"), rate: 1.05, vinyl: true}
  assert.ok(engine.armPassage(pair, {...plan, mix: {out: engine.deckMix("a"), into}}, "cut").ok)
  let rate = 1
  Object.defineProperty(rig.b, "playbackRate", {get: () => rate, set(next) {
    if (rate !== next) {
      engine.ctx.currentTime += .035
      rig.a.currentTime += .035
    }
    rate = next
  }})
  engine.confirmPassage()
  rig.a.at(48)
  await Promise.resolve()
  const at = starts.find(s => s.offset === 2.5).at
  assert.equal(rig.advances[0].type, "cut")
  assert.equal(rig.advances[0].atMs, 48_000)
  const fadeEnds = ramps.filter(r => r.value === 0 || r.value === 1)
  assert.ok(fadeEnds.length >= 2)
  for (const ramp of fadeEnds.slice(-2)) {
    assert.equal(ramp.when, at + .008)
    assert.ok(ramp.scheduled <= at, "a past timestamp cannot play an attack the room already missed")
  }
})

test("an early confirmation absorbs preparation time without advancing either cue on air", async t => {
  const rig = booth(t), {engine, a, advances} = rig
  preparePassage(rig, "cut")
  const {plan, pair} = engine.passage()
  const mix = {out: {...engine.deckMix("a"), rate: 1.04, vinyl: true}, into: engine.deckMix("b")}
  const phases = [], starts = [], allocations = engine.ctx.createBufferSource.bind(engine.ctx)
  let phase = "arm"
  t.mock.method(engine.ctx, "createBufferSource", () => {
    phases.push(phase)
    const voice = allocations()
    engine.ctx.currentTime += .035
    a.currentTime += .035
    voice.start = (time, offset) => starts.push({time, offset})
    return voice
  })
  assert.ok(engine.armPassage(pair, {...plan, mix}, "cut").ok)
  assert.deepEqual(phases, [])
  a.at(40)
  phase = "confirm"
  assert.ok(engine.confirmPassage().ok)
  assert.deepEqual(starts, [])
  assert.equal(engine.decks.a.mediaGain.gain.value, 1)
  phase = "cue"
  a.at(48)
  await Promise.resolve()
  assert.deepEqual(phases, ["confirm", "confirm"])
  assert.equal(advances[0].atMs, 48_000)
  assert.deepEqual(starts.map(s => s.offset), [2.5, 48])
})

for (const revoke of ["discard", "rate", "reject", "stop"]) {
  test(`${revoke} disconnects both prepared heads without starting the canceled version`, async t => {
    const rig = booth(t), {engine, a, b, advances} = rig
    preparePassage(rig, "cut")
    const {plan, pair} = engine.passage()
    const mix = {out: {...engine.deckMix("a"), rate: 1.05, vinyl: true}, into: engine.deckMix("b")}
    const voices = [], make = engine.ctx.createBufferSource.bind(engine.ctx)
    t.mock.method(engine.ctx, "createBufferSource", () => {
      const voice = make()
      voice.start = () => { voice.played = true }
      voice.stop = () => { if (!voice.played) throw Error("an unused source cannot be stopped") }
      voice.disconnect = () => { voice.disconnected = true }
      voices.push(voice)
      return voice
    })
    assert.ok(engine.armPassage(pair, {...plan, mix}, "cut").ok)
    a.at(40)
    assert.ok(engine.confirmPassage().ok)
    assert.equal(voices.length, 2)
    if (revoke === "discard") engine.disarmPassage()
    if (revoke === "rate") engine.setRate("b", .96)
    if (revoke === "stop") engine.stopAll()
    if (revoke === "reject") {
      t.mock.method(b, "play", () => Promise.reject(Error("refused")))
      a.at(48)
      await Promise.resolve()
    }
    assert.ok(voices.every(voice => voice.disconnected && !voice.played))
    assert.deepEqual(advances, [])
    if (revoke !== "stop") assert.equal(a.paused, false)
  })
}

for (const [workMs, accepted] of [[35, true], [55, false]]) {
  test(`two record preparations of ${workMs} ms preserve the receiver's cue and the live playhead`, async t => {
    const rig = booth(t), {engine, a, advances} = rig
    preparePassage(rig)
    const {pair, plan} = engine.passage()
    const out = {...engine.deckMix("a"), rate: 1.06, vinyl: true}
    const into = {...engine.deckMix("b"), rate: .95, vinyl: true}
    assert.ok(engine.armPassage(pair, {...plan, mix: {out, into}}, "cut").ok)
    const starts = [], made = engine.ctx.createBufferSource.bind(engine.ctx)
    t.mock.method(engine.ctx, "createBufferSource", () => {
      const voice = made()
      engine.ctx.currentTime += workMs / 1000
      a.currentTime += workMs / 1000
      voice.start = (at, offset) => starts.push({at, offset})
      return voice
    })
    a.at(48)
    engine.confirmPassage()
    await Promise.resolve()
    assert.equal(advances.length, accepted ? 1 : 0)
    if (accepted) {
      assert.equal(starts.length, 2)
      assert.equal(starts[0].at, starts[1].at)
      assert.equal(starts[0].offset, 2.5)
      assert.ok(Math.abs(starts[1].offset - 48.07) < .000001)
    } else {
      assert.deepEqual(starts, [])
      assert.equal(engine.passage().phase, "failed")
      assert.equal(a.paused, false)
      assert.equal(engine.decks.a.mediaGain.gain.value, 1)
      assert.equal(engine.decks.a.entry, null)
    }
  })
}

test("the four-beat bass exchange moves neither live shelf until the saved cue is confirmed and accepted", async t => {
  const rig = booth(t), {a, b, engine, advances, tick} = rig
  const gate = Promise.withResolvers()
  t.mock.method(b, "play", () => { b.paused = false; return gate.promise })
  const shelves = [engine.decks.a.bass.gain, engine.decks.b.bass.gain]
  assert.equal(preparePassage(rig, "bass_swap").ok, true)
  assert.deepEqual(shelves.map(p => p.value), [0, 0])
  a.at(40)
  assert.equal(engine.confirmPassage().ok, true)
  a.at(48)
  assert.deepEqual(shelves.map(p => p.value), [0, 0])
  assert.deepEqual(advances, [])
  gate.resolve()
  await Promise.resolve()
  assert.deepEqual(advances.map(e => e.type), ["bass_swap"])
  assert.deepEqual(shelves.map(p => p.value), [-8, 0])
  assert.equal(engine.cancelTransition().ok, true)
  tick(3000)
  assert.deepEqual(shelves.map(p => p.value), [0, 0])
  assert.equal(engine.sessionDeck(), "a")
})

test("pausing and restarting during the bass handoff restores the full record", async t => {
  const rig = booth(t), {engine, a} = rig
  assert.equal(preparePassage(rig, "bass_swap").ok, true)
  assert.equal(engine.confirmPassage().ok, true)
  a.at(48)
  await Promise.resolve()
  const shelf = engine.decks.b.bass.gain
  shelf.value = -5 // the incoming shelf is in flight when the media session pauses
  engine.pauseAll()
  engine.playPause("b")
  assert.equal(shelf.value, 0)
})

for (const key of ["PLAY/PAUSE", "CUE"]) {
  test(`${key} on the first incoming beat restores the outgoing deck at its mixer settings`, async t => {
    const rig = booth(t), {engine, tick} = rig
    reserveDecoded(rig)
    const {pair, plan} = engine.passage(), out = engine.decks.a
    engine.setDeckLevel("a", 0)
    engine.setFilter("a", -.45)
    engine.setEchoSend("a", .6)
    const cutoff = out.lpf.frequency.value
    const mix = {out: engine.deckMix("a"), into: engine.deckMix("b")}
    assert.ok(engine.armPassage(pair, {...plan, mix}, "blend").ok)
    assert.ok(engine.confirmPassage().ok)
    engine.ctx.currentTime += .16
    tick(160)
    await Promise.resolve()
    engine.ctx.currentTime += .047
    if (key === "CUE") {
      engine.cueButton("b", true)
      engine.cueButton("b", false)
    } else engine.playPause("b")
    assert.equal(engine.sessionDeck(), "a")
    assert.equal(engine.decks.b.audible(), false)
    assert.equal(out.gain.gain.value, 0)
    assert.equal(out.lpf.frequency.value, cutoff)
    assert.equal(engine.deckMix("a").echo, .6)
  })
}

test("a shortened or already-colored passage cannot promise a four-beat bass exchange", t => {
  const rig = booth(t), {engine, a} = rig
  assert.equal(preparePassage(rig, "bass_swap").ok, true)
  const {pair, plan} = engine.passage()
  engine.disarmPassage()
  assert.equal(engine.armPassage(pair, {...plan, fullBlend: false}, "bass_swap").ok, false)
  engine.setEchoSend("a", .4)
  assert.equal(engine.canRecallBass(pair), false)
  assert.equal(engine.armPassage(pair, plan, "bass_swap").ok, false)
  assert.equal(a.paused, false)
  assert.equal(engine.armPassage(pair, plan, "cut").ok, true)
})

test("only confirmation lets the saved entry and overlap take the room at the outgoing point", async t => {
  const rig = booth(t)
  const {a, b, engine, advances} = rig
  preparePassage(rig)
  a.at(40)
  assert.equal(engine.confirmPassage().ok, true)
  assert.equal(engine.confirmPassage().ok, false)
  a.at(47.95)
  assert.equal(b.plays, 0)
  assert.equal(a.currentTime, 47.95)
  a.at(48)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  assert.equal(b.currentTime, 2.5)
  assert.equal(a.currentTime, 48)
  assert.deepEqual(advances.map(x => [x.deck, x.origin, x.type]), [["b", "rehearsal", "blend"]])
  rig.tick(1950)
  assert.equal(a.paused, false)
  rig.tick(100)
  assert.equal(a.paused, true)
  assert.equal(b.paused, false)
  assert.equal(engine.snapshot().auto, true)
})

for (const finish of ["manual", "ended", "auto"]) {
  test(`a new LOAD cannot inherit the armed pair's AUTO cue before ${finish}`, async t => {
    const rig = booth(t), {a, b, engine, hint, advances} = rig
    preparePassage(rig, "cut")
    if (finish !== "ended") assert.ok(engine.confirmPassage().ok)
    const next = {id: "third", src: "third"}
    assert.ok(engine.loadDeck("b", next))
    b.ready()
    hint({type: "echo", from_ms: 42000, to_ms: null}, next.id)
    assert.equal(engine.passage(), null)
    assert.equal(engine.snapshot().auto, true)
    a.at(41)
    a.at(42.01)
    await Promise.resolve()
    assert.deepEqual(advances, [])
    assert.equal(b.plays, 0)
    assert.equal(engine.firePointMs(), null)
    if (finish === "ended") a.end()
    else if (finish === "manual") assert.ok(engine.fireHint().ok)
    else {
      engine.setAuto(false)
      engine.setAuto(true)
      assert.equal(engine.firePointMs(), 42000)
      a.at(42.1)
    }
    await Promise.resolve()
    assert.deepEqual(advances.map(event => event.toTrackId), [next.id])
  })
}

test("discard and replacement invalidate a confirmed passage with AUTO off", t => {
  const rig = booth(t)
  const {a, b, engine, advances} = rig
  engine.setAuto(false)
  for (const replace of [false, true]) {
    a.at(40)
    preparePassage(rig, "cut")
    assert.equal(engine.confirmPassage().ok, true)
    if (replace) engine.loadDeck("b", {id: "another", src: "another"})
    else engine.disarmPassage()
    a.at(48)
    rig.tick(1000)
    assert.equal(b.plays, 0)
    assert.equal(engine.passage(), null)
  }
  assert.deepEqual(advances, [])
})

test("late, rejected or cancelled starts leave the outgoing record playing and never take the room", async t => {
  const rig = booth(t)
  const {engine, a, b, advances, tick} = rig
  for (const action of ["late", "reject", "disarm"]) {
    let start, reject
    b.play = () => new Promise((yes, no) => { start = yes; reject = no })
    a.at(40)
    assert.ok(preparePassage(rig).ok)
    engine.confirmPassage()
    a.at(48)
    if (action === "disarm") engine.disarmPassage()
    if (action === "late") { a.at(49); tick(1000) }
    if (action === "reject") reject(new Error("media error"))
    else start()
    await Promise.resolve()
    tick(3000)
    assert.equal(a.paused, false, action)
    assert.equal(engine.snapshot().xfadePos, 0, action)
    assert.deepEqual(advances, [], action)
    engine.disarmPassage()
  }
})

test("a rehearsed cut works from B to A and ignores the transition-length knob", async t => {
  const {engine, a, b, advances, tick} = booth(t)
  engine.stopAll()
  engine.loadDeck("b", {id: "two", src: "two"}, {autoplay: true})
  engine.loadDeck("a", {id: "one", src: "one"})
  const pair = {from: "b", to: "a", fromLoad: engine.decks.b.loadToken, toLoad: engine.decks.a.loadToken}
  assert.ok(engine.armPassage(pair, {outgoing: {duration: 60}, incoming: {duration: 60}, outStart: 10, lead: 3, inStart: 1.25, blend: 2}, "cut").ok)
  engine.setTransitionLength(15)
  engine.confirmPassage()
  b.at(13)
  b.at(13)
  await Promise.resolve()
  assert.equal(a.currentTime, 1.25)
  tick(7)
  assert.equal(b.paused, false)
  tick(1)
  assert.equal(b.paused, true)
  assert.deepEqual(advances.map(e => [e.deck, e.type]), [["a", "cut"]])
})


test("live edits withdraw the confirmation without losing either saved deck mix", async t => {
  const rig = booth(t)
  const {engine, a, b, tick, advances} = rig
  preparePassage(rig)
  const {pair, plan} = engine.passage()
  const out = {...engine.deckMix("a"), vinyl: true, rate: 1.1, level: 0.6, tone: 0.4}
  const into = {...engine.deckMix("b"), vinyl: true, rate: 0.9, level: 0.25, filter: -0.5}
  assert.ok(engine.armPassage(pair, {...plan, mix: {out, into}}, "cut").ok)
  assert.equal(a.playbackRate, 1)
  assert.equal(engine.decks.b.gain.gain.value, 1)
  assert.ok(engine.confirmPassage().ok)
  engine.setDeckLevel("b", 0.8)
  assert.equal(engine.passage().phase, "armed")
  assert.equal(engine.passage().plan.mix.into.level, 0.25)
  tick(49_000)
  assert.equal(b.plays, 0)
  assert.ok(engine.confirmPassage().ok)
  a.at(48)
  await Promise.resolve()
  assert.equal(advances.length, 1)
  assert.equal(a.playbackRate, 1.1)
  assert.equal(b.playbackRate, 0.9)
  assert.equal(b.preservesPitch, false)
  assert.equal(engine.decks.a.toneBass.gain.value, -3.6)
  assert.equal(engine.decks.a.toneTrim.gain.value, 10 ** (-3.6 / 20))
  assert.equal(engine.decks.b.gain.gain.value, 0.25)
  assert.deepEqual(engine.deckMix("b"), into)
  engine.setTone("b", -1)
  assert.equal(engine.deckMix("b").tone, -1)
})

test("chaining a different vinyl pitch preserves the audible record's submillisecond position", async t => {
  const rig = booth(t), {a, engine, tick, advances} = rig
  preparePassage(rig, "cut")
  const first = engine.passage()
  assert.ok(engine.confirmPassage().ok)
  a.at(48)
  await Promise.resolve()
  tick(10)
  const from = engine.decks.b, to = engine.decks.a
  assert.ok(from.entry)
  const pair = {from: "b", to: "a", fromLoad: from.loadToken, toLoad: to.loadToken}
  const out = {...engine.deckMix("b"), rate: 1.06, vinyl: true}
  const plan = {...first.plan, exit: 3, mix: {out, into: engine.deckMix("a")}}
  assert.ok(engine.armPassage(pair, plan, "blend").ok)
  assert.ok(engine.confirmPassage().ok)
  engine.ctx.currentTime += .500375
  const heard = from.platterTime()
  assert.equal(heard, 3.000375)
  tick(501)
  await Promise.resolve()
  assert.equal(advances.length, 2)
  assert.equal(from.playbackRate, 1.06)
  assert.equal(from.platterTime(), heard)
})

test("a changed pitch withdraws confirmation and keeps the heard splice with its original reservation", t => {
  const rig = booth(t), {engine} = rig
  preparePassage(rig)
  const {pair, plan} = engine.passage()
  const heard = {rate: 1.05, prior: [24, 208]}
  t.mock.method(engine.rehearsal, "splices", draft => draft === plan ? heard : undefined)
  assert.ok(engine.armPassage(pair, plan, "blend").ok)
  assert.ok(engine.confirmPassage().ok)
  engine.setRate("b", .95)
  assert.equal(engine.passage().phase, "armed")
  assert.equal(engine.passage().splices, heard)
  assert.ok(engine.confirmPassage().ok)
  engine.disarmPassage()
  const revised = {...plan, exit: 31}
  assert.ok(engine.armPassage(pair, revised, "blend").ok)
  assert.equal(engine.passage().splices, undefined)
})


test("reopening a confirmed version only withdraws its authorization when the draft is edited", t => {
  const rig = booth(t)
  preparePassage(rig)
  const saved = rig.engine.passage()
  rig.engine.confirmPassage()
  assert.equal(saved.phase, "confirmed")
  rig.engine.editPassageMix()
  assert.equal(rig.engine.passage(), saved)
  assert.equal(saved.phase, "armed")
  assert.equal(saved.review, "draft")
  rig.a.at(48)
  rig.tick(3000)
  assert.equal(rig.b.plays, 0)
})

for (const id of ["a", "b"]) {
  test("a playing media deck jumps to the requested sample of the decoded track on " + id, async t => {
    const track = "cached-cue-" + id
    const {engine, advances} = await scratchBooth(t, [track], 2)
    engine.stopAll()
    engine.loadDeck(id, {id: track, src: track, duration_ms: 60_000, bpm: 120}, {autoplay: true})
    const deck = engine.decks[id], starts = []
    const create = engine.ctx.createBufferSource.bind(engine.ctx)
    t.mock.method(engine.ctx, "createBufferSource", () => {
      const voice = create()
      voice.start = (at, offset) => starts.push({at, offset})
      return voice
    })
    engine.cueTo(id, deck.positionMs())
    assert.deepEqual(starts, [], "recalling the current point leaves the playing voice alone")
    engine.cueTo(id, 4345)
    assert.ok(starts.some(({offset}) => Math.abs(offset - 4.345) < 1 / engine.ctx.sampleRate))
    deck.el.currentTime = 3.905
    engine.ctx.currentTime += .2
    assert.ok(Math.abs(deck.platterTime() - 4.545) < .001)
    assert.equal(engine.sessionDeck(), id)
    assert.deepEqual(advances, [])
    engine.pauseAll()
    assert.equal(deck.audible(), false)
    assert.equal(deck.entry, null)
    starts.length = 0
    engine.cueTo(id, 2200)
    assert.deepEqual(starts, [])
    assert.equal(deck.el.currentTime, 2.2)
  })
}

test("a live media cue still lands when the browser cannot prepare a decoded voice", async t => {
  const track = "native-seek-fallback"
  const {engine, a} = await scratchBooth(t, [track])
  engine.loadDeck("a", {id: track, src: track, duration_ms: 60_000}, {autoplay: true})
  t.mock.method(engine.ctx, "createBufferSource", () => { throw new Error("device unavailable") })
  engine.cueTo("a", 3400)
  const deck = engine.decks.a
  assert.equal(deck.entry, null)
  assert.equal(deck.mediaGain.gain.value, 1)
  assert.equal(a.currentTime, 3.4)
  assert.ok(deck.audible())
})

test("a loop and hot cues on the playing record reach their target before the native decoder delivers it", async t => {
  const rig = booth(t)
  const {engine, a, b, tick} = rig
  preparePassage(rig, "cut")
  engine.confirmPassage()
  a.at(48)
  await Promise.resolve()
  const deck = engine.decks.b
  engine.beatLoop("b", 2)
  for (let lap = 0; lap < 3; lap++) {
    engine.ctx.currentTime += lap === 0 ? 1 : .8
    tick(20)
    assert.ok(Math.abs(deck.positionMs() - 2500) <= 1000 * 256 / engine.ctx.sampleRate)
    assert.equal(deck.mediaGain.gain.value, 0)
    engine.ctx.currentTime += .2
    assert.equal(deck.positionMs(), 2700, "sound is not waiting for the native seek")
  }
  engine.cueTo("b", 2750)
  assert.ok(engine.loopState("b").on)
  engine.ctx.currentTime += .16
  assert.ok(deck.positionMs() > 2850 && deck.positionMs() <= 2910)
  engine.cueTo("b", 6500)
  assert.equal(engine.loopState("b").on, false)
  engine.ctx.currentTime += .16
  const heard = deck.positionMs()
  assert.ok(heard > 6600 && heard <= 6660)
  engine.pauseAll()
  assert.equal(deck.mediaGain.gain.value, 1)
  assert.equal(b.currentTime, heard / 1000)
  tick(2000)
  assert.deepEqual(rig.ends, [])
})

for (const action of ["pitch", "unavailable vinyl voice", "jog", "pause", "destroy"]) {
  test(action + " takes ownership from the rehearsed record at the audible position", async t => {
    const rig = booth(t)
    const {engine, a, b} = rig
    preparePassage(rig, "cut")
    engine.confirmPassage()
    a.at(48)
    await Promise.resolve()
    const deck = engine.decks.b
    assert.ok(deck.entry)
    engine.ctx.currentTime += 0.8
    assert.equal(b.currentTime, 2.5)
    const heard = deck.positionMs() / 1000
    if (action === "pitch") engine.setRate("b", 1.06)
    if (action === "unavailable vinyl voice") {
      t.mock.method(engine.ctx, "createBufferSource", () => { throw Error("voice unavailable") })
      engine.setVinylMode("b", true)
    }
    if (action === "jog") engine.jogTouch("b", true)
    if (action === "pause") engine.pauseAll()
    if (action === "destroy") engine.destroy()
    assert.equal(deck.entry, null)
    assert.equal(deck.mediaGain.gain.value, 1)
    assert.ok(Math.abs(b.currentTime - heard) < 0.001)
  })
}

test("a failed hot-cue voice resumes even when the muted media already reached EOF", async t => {
  const rig = booth(t)
  const {engine, a, b} = rig
  preparePassage(rig, "cut")
  engine.confirmPassage()
  a.at(48)
  await Promise.resolve()
  b.end()
  t.mock.method(engine.ctx, "createBufferSource", () => { throw Error("no voice available") })
  engine.cueTo("b", 7250)
  assert.equal(engine.decks.b.positionMs(), 7250)
  assert.equal(engine.decks.b.mediaGain.gain.value, 1)
  assert.equal(b.paused, false)
  assert.deepEqual(rig.ends, [])
})

test("a recorded loop at EOF repeats when the audio finishes before the next timer", async t => {
  const rig = booth(t)
  const {engine, a, b, ends} = rig
  const voices = []
  const makeSource = engine.ctx.createBufferSource.bind(engine.ctx)
  t.mock.method(engine.ctx, "createBufferSource", () => {
    const source = makeSource()
    voices.push(source)
    return source
  })
  preparePassage(rig, "cut")
  engine.confirmPassage()
  a.at(48)
  await Promise.resolve()
  const deck = engine.decks.b
  engine.cueTo("b", 59_000)
  engine.beatLoop("b", 2)
  engine.ctx.currentTime += 1
  b.end()
  const finished = voices.at(-1).onended
  finished()
  assert.equal(deck.positionMs(), 59_000)
  assert.equal(deck.mediaGain.gain.value, 0)
  assert.equal(b.paused, false)
  engine.ctx.currentTime += .15
  assert.equal(deck.positionMs(), 59_150)
  finished()
  assert.deepEqual(ends, [])
  engine.stopAll()
  assert.equal(b.paused, true)
})

test("the rehearsed record owns its natural end, even if the native ended event arrives twice", async t => {
  const rig = booth(t)
  const {engine, a, b, ends, tick} = rig
  const create = engine.ctx.createBufferSource.bind(engine.ctx)
  let incoming
  t.mock.method(engine.ctx, "createBufferSource", () => (incoming = create()))
  preparePassage(rig, "cut")
  engine.confirmPassage()
  a.at(48)
  await Promise.resolve()
  tick(20)
  b.end()
  assert.deepEqual(ends, [])
  assert.equal(waveformLabel(engine, "b"), "Tocando")
  incoming.onended()
  assert.equal(waveformLabel(engine, "b"), "Fim")
  b.end()
  assert.deepEqual(ends.map(event => event.trackId), ["two"])
})

test("the next AUTO window follows the audible recording when the muted media clock stalls", async t => {
  const rig = booth(t)
  const {engine, a, b, tick, hint, advances} = rig
  preparePassage(rig, "cut")
  engine.confirmPassage()
  a.at(48)
  await Promise.resolve()
  tick(20)
  hint({type: "cut", from_ms: 32_000, to_ms: 0}, "three")
  b.seeking = true
  engine.ctx.currentTime += 30
  tick(250)
  await Promise.resolve()
  assert.deepEqual(advances.map(x => x.toTrackId), ["two", "three"])
})

for (const action of ["crossfader", "touch outgoing", "touch incoming", "nudge outgoing", "seek incoming", "cue incoming", "cue outgoing"]) {
  test(action + " withdraws an old confirmation and keeps the recorded choice", async t => {
    // Drive this scenario with media events. A prior eight-second scratch fixture
    // for "one" cannot represent this sixty-second outgoing record.
    const rig = booth(t, {}, "native-confirmation-" + action)
    const {engine, a, b, tick, advances} = rig
    engine.setAuto(false)
    preparePassage(rig)
    const saved = engine.passage()
    assert.ok(engine.confirmPassage().ok)
    a.at(40)
    if (action === "crossfader") engine.setCrossfader(0.5)
    if (action.startsWith("touch")) {
      const deck = action.endsWith("incoming") ? "b" : "a"
      engine.jogTouch(deck, true)
      engine.jogTouch(deck, false)
    }
    if (action === "nudge outgoing") engine.jogTurn("a", 1)
    if (action === "seek incoming") engine.jogTurn("b", 1)
    if (action.startsWith("cue")) {
      const deck = action.endsWith("incoming") ? "b" : "a"
      engine.cueButton(deck, true)
      engine.cueButton(deck, false)
      if (deck === "a") engine.playPause(deck)
    }
    assert.equal(engine.passage(), saved)
    assert.equal(saved.phase, "armed")
    a.at(48)
    tick(100)
    await Promise.resolve()
    assert.deepEqual(advances, [])
    assert.equal(b.paused, true)
    assert.ok(engine.confirmPassage().ok)
    await Promise.resolve()
    assert.equal(advances.length, 1)
    assert.equal(b.currentTime, 2.5)
  })
}

for (const id of ["a", "b"]) {
  test(`PLAY on armed deck ${id} keeps the live fader, filter and echo`, t => {
    const rig = booth(t), {engine} = rig
    preparePassage(rig)
    const saved = engine.passage(), deck = engine.decks[id]
    engine.setDeckLevel(id, 0)
    engine.setFilter(id, -.5)
    engine.setEchoSend(id, .6)
    const cutoff = deck.lpf.frequency.value
    if (deck.audible()) engine.playPause(id)
    engine.playPause(id)
    assert.equal(engine.passage(), saved)
    assert.equal(deck.gain.gain.value, 0)
    assert.equal(deck.lpf.frequency.value, cutoff)
    assert.equal(engine.deckMix(id).echo, .6)
  })
}

test("one MIDI step of fader or pitch chatter keeps the confirmation until movement accumulates", async t => {
  const rig = booth(t)
  const {engine, a, advances} = rig
  preparePassage(rig)
  engine.confirmPassage()
  for (const step of [1, 0, 1]) {
    engine.setCrossfader(step / 127, 1 / 127)
    engine.setRate("b", 1 + step * .4 / 126, .4 / 126)
    assert.equal(engine.passage().phase, "confirmed")
  }
  engine.setCrossfader(2 / 127, 1 / 127)
  assert.equal(engine.passage().phase, "armed")
  engine.confirmPassage()
  engine.setRate("b", 1 + 2 * .4 / 126, .4 / 126)
  assert.equal(engine.passage().phase, "armed")
  a.at(48)
  await Promise.resolve()
  assert.deepEqual(advances, [])
})

test("a repeated MIDI position during decoder startup cannot unmute or cancel the saved entry", async t => {
  const rig = booth(t)
  const {engine, a, b, advances} = rig
  let started
  b.play = () => new Promise(done => { started = done })
  preparePassage(rig)
  engine.confirmPassage()
  a.at(48)
  for (const step of [0, 1, 0]) engine.setCrossfader(step / 127, 1 / 127)
  assert.equal(engine.passage().phase, "starting")
  started()
  await Promise.resolve()
  assert.equal(advances.length, 1)
})

test("the next playing notification cannot undo a manual takeover during decoder startup", async t => {
  const rig = booth(t)
  const {engine, a, b, advances} = rig
  let started
  b.play = () => new Promise(done => { started = done })
  preparePassage(rig)
  engine.confirmPassage()
  a.at(48)
  engine.setCrossfader(0.4)
  started()
  await Promise.resolve()
  assert.equal(engine.passage().phase, "armed")
  assert.deepEqual(advances, [])
  assert.equal(engine.snapshot().xfadePos, 0.4)
})

test("a stopped record reads its new place even while WebKit holds back the seek", async t => {
  const {engine, a} = booth(t)
  const at = () => engine.snapshot().a.posMs
  a.at(12)
  engine.playPause("a")
  assert.equal(at(), 12_000)
  a.readyState = 2 // what a seek on a paused element can leave behind, with no canplay to follow
  engine.cueTo("a", 30_000)
  assert.equal(at(), 30_000, "the marker the DJ clicked")
  engine.cueTo("a", 500)
  assert.equal(at(), 500)

  a.ready()
  assert.equal(a.currentTime, .5)
  assert.equal(at(), 500, "and the same once the media follows")
})

test("CUE past the rehearsed exit leaves the record paused at its cue and the saved passage missed", async t => {
  const rig = booth(t)
  const {engine, a, b, tick, advances} = rig
  preparePassage(rig)
  const saved = engine.passage()
  engine.decks.a.cueMs = 49_000
  assert.ok(engine.confirmPassage().ok)
  a.at(40)
  engine.cueButton("a", true)
  assert.equal(engine.confirmPassage().ok, false)
  engine.cueButton("a", false)
  tick(20_000)
  await Promise.resolve()
  assert.equal(a.paused, true)
  assert.equal(a.currentTime, 49)
  assert.equal(engine.passage(), saved)
  assert.equal(saved.phase, "missed")
  assert.equal(saved.plan.inStart, 2.5)
  assert.equal(engine.confirmPassage().ok, false)
  assert.equal(b.plays, 0)
  assert.deepEqual(advances, [])
})

test("the screen still accepts precise crossfader and pitch changes within one MIDI step", t => {
  const rig = booth(t)
  const {engine} = rig
  preparePassage(rig)
  assert.ok(engine.confirmPassage().ok)
  engine.setCrossfader(0.002)
  assert.equal(engine.snapshot().xfadePos, 0.002)
  assert.equal(engine.passage().phase, "armed")
  assert.ok(engine.confirmPassage().ok)
  engine.setRate("b", 1.001)
  assert.equal(engine.deckMix("b").rate, 1.001)
  assert.equal(engine.passage().phase, "armed")
})

test("confirmation schedules the saved blend at the same gain heard on headphones", async t => {
  const {a, b, engine, hint} = booth(t)
  hint({type: "echo", from_ms: 42_000, to_ms: 0})
  const pair = {from: "a", to: "b", fromLoad: engine.decks.a.loadToken, toLoad: engine.decks.b.loadToken}
  const curve = {correlation: 0, outPeak: .2, inPeak: .25}
  const plan = {outgoing: {duration: 60}, incoming: {duration: 60}, outStart: 45, lead: 3, inStart: 2.5, blend: 2, blendCurve: curve}
  assert.equal(engine.armPassage(pair, plan, "blend").ok, true)
  engine.editPassageMix()
  assert.equal(engine.passage().plan.blendCurve, curve)
  assert.equal(engine.confirmPassage().ok, true)
  const ramps = [], midpoint = engine.ctx.currentTime + 1
  t.mock.method(Param.prototype, "linearRampToValueAtTime", function(value, time) { ramps.push([value, time]); this.value = value })
  a.at(48)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  const middle = ramps.filter(([gain, time]) => time === midpoint && Math.abs(gain - Math.SQRT1_2) < 1e-6)
  assert.equal(middle.length, 2)
})

for (const id of ["a", "b"]) {
  test(`manual echo on deck ${id} leaves room for its repeats without moving the fader`, t => {
    const {engine} = booth(t)
    const deck = engine.decks[id]
    engine.setDeckLevel(id, .7)
    engine.setEchoSend(id, 1)
    assert.equal(deck.echoSend.gain.value, .9)
    assert.ok(Math.abs(deck.channel.gain.value * (1 + .9 / (1 - .6)) - 1) < 1e-6)
    assert.equal(deck.gain.gain.value, .7)
    const delay = deck.delay
    const recover = t.mock.method(deck.channel.gain, "linearRampToValueAtTime")
    engine.setEchoSend(id, 0)
    assert.ok(recover.mock.calls[0].arguments[1] > engine.ctx.currentTime + delay.delayTime.value)
    assert.equal(deck.delay, delay, "closing the send lets the buffered repeats ring")
    assert.equal(deck.channel.gain.value, 1)
    assert.equal(deck.gain.gain.value, .7)
  })
}

test("opening a fresh send leaves the dry attack audible before its first repeat", t => {
  const {engine} = booth(t)
  const deck = engine.decks.a, now = engine.ctx.currentTime
  const moves = t.mock.method(deck.channel.gain, "setTargetAtTime")
  engine.setEchoSend("a", 1)
  const start = moves.mock.calls[0].arguments[1]
  assert.ok(start > now && start < now + deck.delay.delayTime.value)
  engine.setEchoSend("a", .8)
  engine.setEchoSend("a", 1)
  assert.equal(moves.mock.calls.at(-1).arguments[1], now, "repeats in flight need immediate headroom")
})

test("closing a short echo throw keeps headroom for the first repeat still in the delay", t => {
  const {engine} = booth(t), deck = engine.decks.a
  const changes = t.mock.method(deck.channel.gain, "setTargetAtTime")
  const recovery = t.mock.method(deck.channel.gain, "linearRampToValueAtTime")
  engine.setEchoSend("a", 1)
  const [reserved, start] = changes.mock.calls[0].arguments
  engine.ctx.currentTime = start / 2
  deck.channel.gain.value = 1 // The scheduled attenuation has not started on the audio clock.
  engine.setEchoSend("a", 0)
  const [level, at] = changes.mock.calls.at(-1).arguments
  assert.ok(level <= 1 / (1 + .9) && level >= reserved)
  assert.equal(at, start)
  const [restored, end] = recovery.mock.calls.at(-1).arguments
  assert.equal(restored, 1)
  assert.ok(end > deck.delay.delayTime.value)

  engine.ctx.currentTime = Math.max(end, deck.echoTailUntil) + 1
  engine.setEchoSend("a", .5)
  assert.ok(changes.mock.calls.at(-1).arguments[1] > engine.ctx.currentTime, "a fresh throw keeps its dry attack")
})

test("reloading before an echo's first tap retires the old recording", t => {
  const {engine} = booth(t), deck = engine.decks.b
  engine.loadDeck("b", {id: "old", src: "old"})
  engine.setEchoSend("b", 1)
  const oldDelay = deck.delay
  deck.channel.gain.value = 1
  assert.ok(engine.loadDeck("b", {id: "new", src: "new"}))
  assert.notEqual(deck.delay, oldDelay)
  assert.equal(deck.echoSend.gain.value, 0)
})

test("reloading after a loud manual echo retires its repeats before restoring deck level", t => {
  const {engine} = booth(t)
  const deck = engine.decks.a
  engine.setEchoSend("a", 1)
  const ringing = deck.delay
  engine.stopAll()
  assert.equal(engine.loadDeck("a", {id: "next", src: "next"}), true)
  assert.notEqual(deck.delay, ringing)
  assert.equal(deck.channel.gain.value, 1)
  assert.equal(deck.echoSend.gain.value, 0)
})

for (const id of ["a", "b"]) {
  test(`tilting the tone on deck ${id} preserves headroom and its fader level`, t => {
    const {engine} = booth(t)
    const deck = engine.decks[id]
    engine.setDeckLevel(id, .7)
    for (const value of [-1, .5, 1, -.5, 0]) {
      engine.setTone(id, value)
      const tilt = value * 9
      assert.equal(deck.toneBass.gain.value, -tilt)
      assert.equal(deck.toneTreble.gain.value, tilt)
      assert.equal(deck.toneTrim.gain.value, 10 ** (-Math.abs(tilt) / 20))
      assert.equal(deck.gain.gain.value, .7)
    }
    engine.setTone(id, -1)
    engine.stopAll()
    assert.equal(engine.loadDeck(id, {id: "next", src: "next"}), true)
    assert.equal(deck.toneTrim.gain.value, 1)
  })
}

test("Punch compensates its drive after compression independently of the master", t => {
  const compressor = new AudioNodeStub(), edges = []
  t.mock.method(Context.prototype, "createDynamicsCompressor", () => compressor)
  t.mock.method(AudioNodeStub.prototype, "connect", function(to) { edges.push([this, to]) })
  const {engine} = booth(t)
  const drive = edges.find(([, to]) => to === compressor)[0].gain
  const output = edges.find(([from]) => from === compressor)[1].gain
  for (const value of [.5, 1, .25, 0]) {
    engine.setMasterLevel(.7)
    engine.setPunch(value)
    assert.equal(drive.value, 1 + 1.2 * value)
    assert.equal(compressor.threshold.value, -24 * value)
    assert.ok(Math.abs(drive.value * output.value - 1) < 1e-6)
    engine.setMasterLevel(.4)
    assert.ok(Math.abs(drive.value * output.value - 1) < 1e-6)
  }
})

test("a manual echo after arming keeps the heard blend saved until the tail clears", t => {
  const rig = booth(t)
  const {engine} = rig
  preparePassage(rig)
  const {pair, plan} = engine.passage()
  const heard = {...plan, blendCurve: {correlation: 0, outPeak: .2, inPeak: .25}}
  assert.equal(engine.armPassage(pair, heard, "blend").ok, true)
  assert.equal(engine.confirmPassage().ok, true)
  engine.setEchoSend("a", .5)
  assert.equal(engine.passage().phase, "armed")
  assert.equal(engine.passage().plan, heard)
  assert.equal(engine.confirmPassage().ok, false)
  engine.setEchoSend("a", 0)
  assert.equal(engine.confirmPassage().ok, false)
  engine.ctx.currentTime += 15
  assert.equal(engine.confirmPassage().ok, true)
})

function spinningDeck(t, to, vinyl) {
  const {engine} = booth(t)
  const from = to === "a" ? "b" : "a"
  engine.stopAll()
  engine.loadDeck(from, {id: "reference", src: "reference", bpm: 112.5}, {autoplay: true})
  engine.loadDeck(to, {id: "receiver", src: "receiver", bpm: 120})
  engine.setVinylMode(to, vinyl)
  const deck = engine.decks[to]
  deck.play(2750)
  const sr = engine.ctx.sampleRate
  engine.ctx.createBuffer = (channels, length) => {
    const data = Array.from({length: channels}, () => new Float32Array(length))
    return {numberOfChannels: channels, sampleRate: sr, length, duration: length / sr, getChannelData: i => data[i]}
  }
  deck.playDecoded(engine.ctx.createBuffer(2, 6 * sr), 2.75)
  engine.ctx.currentTime += .2
  return {engine, deck}
}

for (const [to, vinyl] of [["a", true], ["b", false]]) {
  test(`SYNC changes a playing decoded deck in place with vinyl=${vinyl}`, t => {
    const {engine, deck} = spinningDeck(t, to, vinyl)
    const before = deck.platterTime(), recording = deck.entry
    assert.ok(engine.sync(to))
    assert.equal(deck.entry, recording)
    assert.equal(deck.platterTime(), before)
    assert.equal(deck.mediaGain.gain.value, 0)
    engine.ctx.currentTime += .1
    assert.equal(deck.playbackRate, .9375)
    assert.ok(Math.abs(deck.platterTime() - before - .09375) <= .00201)
    assert.equal(deck.el.currentTime, 2.75)
    assert.equal(deck.el.playbackRate, .9375)
  })
}

for (const [id, vinyl] of [["a", false], ["b", true]]) {
  test(`the pitch fader tracks fast movements on a decoded deck with vinyl=${vinyl}`, t => {
    const {engine, deck} = spinningDeck(t, id, vinyl)
    const first = deck.platterTime(), step = .4 / 126
    const recording = deck.entry
    for (const count of [2, 6, 9, 3, -3, -7]) {
      const head = deck.platterTime()
      engine.setRate(id, 1 + count * step, step)
      assert.equal(deck.entry, recording)
      assert.equal(deck.platterTime(), head)
      engine.ctx.currentTime += .008
    }
    engine.ctx.currentTime += .1
    assert.ok(deck.platterTime() > first + .14)
    assert.equal(deck.el.currentTime, 2.75)
    assert.equal(deck.playbackRate, 1 - 7 * step)
    assert.equal(deck.el.playbackRate, deck.playbackRate)
    assert.equal(deck.el.preservesPitch, !vinyl)
  })
}

for (const [id, control] of [["a", "pitch"], ["b", "sync"]]) {
  test(`a playing native record keeps advancing when its first ${control} gesture stalls the media`, async t => {
    const track = "live-native-" + control
    const {engine, advances} = await scratchBooth(t, track, 2)
    engine.stopAll()
    engine.loadDeck(id, {id: track, src: track, bpm: 120}, {autoplay: true})
    const deck = engine.decks[id]
    engine.ctx.createBuffer = (n, length, sampleRate) => {
      const channels = Array.from({length: n}, () => new Float32Array(length))
      return {numberOfChannels: n, length, sampleRate, duration: length / sampleRate, getChannelData: i => channels[i]}
    }
    deck.el.at(2.132)
    engine.setVinylMode(id, true)
    engine.setVinylMode(id, false)
    assert.equal(deck.entry, null, "a pitch-mode toggle at unity keeps the healthy media voice")
    const rate = 1 + 13 * .4 / 126
    if (control === "pitch") engine.setRate(id, rate)
    else {
      engine.loadDeck("a", {id: "tempo-reference", src: "tempo-reference", bpm: 120 * rate})
      assert.ok(engine.sync(id))
    }
    engine.ctx.currentTime += .2
    assert.ok(Math.abs(deck.platterTime() - (2.132 + .2 * rate)) < .001)
    assert.equal(deck.el.currentTime, 2.132, "the native backup is still frozen")
    assert.equal(deck.mediaGain.gain.value, 0)
    engine.setVinylMode(id, true)
    engine.setVinylMode(id, false)
    engine.setRate(id, 1)
    engine.ctx.currentTime += .25
    assert.ok(Math.abs(deck.platterTime() - (2.382 + .2 * rate)) < .004)
    assert.equal(deck.audible(), true)
    assert.deepEqual(advances, [])
    engine.pauseAll()
    assert.equal(deck.audible(), false)
  })
}

test("the jog edge bends a cached native record without stalling or changing its permanent pitch", async t => {
  const id = "live-native-edge"
  const {engine, a, tick} = await scratchBooth(t, id)
  engine.stopAll()
  engine.loadDeck("a", {id, src: id, bpm: 120}, {autoplay: true})
  engine.setVinylMode("a", true)
  a.at(3)
  for (const turn of [2, 3, 2, -2, -3, -2]) {
    engine.jogTurn("a", turn)
    engine.ctx.currentTime += .022
    tick(22)
  }
  assert.ok(engine.decks.a.platterTime() > 3.125)
  const deck = engine.decks.a
  assert.equal(deck.baseRate, 1)
  assert.equal(a.playbackRate, 1, "the media backup keeps the permanent pitch")
  tick(4000)
  engine.ctx.currentTime += .3
  assert.ok(deck.platterTime() > 3.4)
  assert.equal(deck.playbackRate, 1)
  assert.equal(a.currentTime, 3)
})

function decodingDeck(t, id, track) {
  const {engine, tick} = booth(t)
  engine.stopAll()
  engine.loadDeck(id, {id: track, src: track, bpm: 120}, {autoplay: true})
  const deck = engine.decks[id]
  deck.el.at(1.7)
  const response = Promise.withResolvers()
  t.mock.method(globalThis, "fetch", () => response.promise)
  const sr = engine.ctx.sampleRate
  engine.ctx.createBuffer = (channels, length) => {
    const data = Array.from({length: channels}, () => new Float32Array(length))
    return {length, sampleRate: sr, duration: length / sr, numberOfChannels: channels, getChannelData: i => data[i]}
  }
  const wave = loadPeaks(track, track, {decodeAudioData: () => engine.ctx.createBuffer(2, 8 * sr)})
  async function finish(ok = true) {
    response.resolve({ok, status: ok ? 200 : 404, arrayBuffer: async () => new ArrayBuffer(1)})
    if (ok) await wave
    else await assert.rejects(wave)
  }
  return {engine, deck, tick, finish}
}

for (const [id, lastRate] of [["a", 1], ["b", 1.03]]) {
  test(`a late waveform preserves the audible media and the last pitch of deck ${id}`, async t => {
    const {engine, deck, finish} = decodingDeck(t, id, "busy-first-" + id)
    engine.setRate(id, 1.041)
    assert.equal(deck.pitchPending, true, "the fader changed before the sound")
    assert.equal(deck.el.playbackRate, 1, "changing native rate before decoding can stall WebKit")
    assert.equal(deck.mediaGain.gain.value, 1)
    engine.setVinylMode(id, true)
    assert.equal(deck.el.preservesPitch, true, "also keep the running native pitch mode")
    engine.setVinylMode(id, false)
    engine.setRate(id, lastRate)
    assert.equal(deck.pitchPending, lastRate !== 1, "returning the fader clears the note immediately")
    deck.el.at(2.53)
    await finish()
    assert.equal(deck.playbackRate, lastRate)
    assert.equal(deck.pitchPending, false)
    assert.equal(Boolean(deck.entry), lastRate !== 1, "returning to neutral keeps the uninterrupted media")
    if (lastRate !== 1) {
      engine.ctx.currentTime += .2
      assert.ok(Math.abs(deck.platterTime() - (2.53 + .2 * lastRate)) < .001)
    }
  })
}

test("switching pitch mode on an already pitched native deck waits for its stereo recording", async t => {
  const {engine, deck, finish} = decodingDeck(t, "b", "busy-pitch-mode")
  engine.pauseAll()
  engine.setRate("b", 1.04)
  engine.playPause("b")
  deck.el.at(2.73)
  engine.setVinylMode("b", true)
  assert.equal(deck.el.preservesPitch, true)
  await finish()
  assert.ok(deck.entry, "changing native pitch mode at speed can also interrupt playback")
  assert.equal(deck.playbackRate, 1.04)
  assert.equal(deck.el.preservesPitch, false)
})

for (const failedBeforeGesture of [false, true]) {
  test(`the native song keeps its speed after a waveform error (failed before pitch: ${failedBeforeGesture})`, async t => {
    const {engine, deck, finish} = decodingDeck(t, "a", "unavailable-" + failedBeforeGesture)
    if (failedBeforeGesture) await finish(false)
    engine.setRate("a", .95)
    engine.setVinylMode("a", true)
    engine.setRate("a", 1.024)
    if (!failedBeforeGesture) await finish(false)
    assert.equal(deck.el.playbackRate, 1)
    assert.equal(deck.el.preservesPitch, true)
    assert.ok(deck.pitchPending && deck.pitchOnResume)
    assert.equal(deck.entry, null)
    assert.equal(deck.audible(), true)
    engine.setRate("a", 1)
    assert.equal(deck.pitchPending, false)
    engine.setRate("a", 1.02)
    engine.playPause("a")
    assert.equal(deck.audible(), false)
    assert.equal(deck.pitchPending, false)
    engine.playPause("a")
    assert.equal(deck.el.playbackRate, 1.02)
    assert.equal(deck.el.preservesPitch, false)
    assert.equal(deck.audible(), true)
  })
}

for (const action of ["pause", "stop", "replace", "scratch"]) {
  test(`a late waveform cannot retake a deck after ${action}`, async t => {
    const {engine, deck, finish} = decodingDeck(t, "a", "busy-cancel-" + action)
    engine.setRate("a", 1.04)
    if (action === "scratch") engine.jogTouch("a", true)
    else if (action === "stop") engine.stopAll()
    else engine.pauseAll()
    if (action === "replace") engine.loadDeck("a", {id: "replacement", src: "replacement"}, {autoplay: true})
    const plays = deck.el.plays
    await finish(action !== "replace") // replacing the track aborts its fetch
    assert.equal(deck.entry, null)
    assert.equal(deck.el.plays, plays)
    assert.equal(deck.audible(), action === "replace")
    if (action === "pause") {
      assert.equal(deck.el.playbackRate, 1.04, "the next explicit play keeps the pitch fader")
      engine.playPause("a")
      assert.equal(deck.playbackRate, 1.04)
    }
    if (action === "replace") assert.equal(deck.el.playbackRate, 1)
  })
}

test("disarming a receiver wins over its late waveform and outstanding native play", async t => {
  const track = "busy-disarmed"
  const {engine, deck, finish} = decodingDeck(t, "a", track)
  engine.pauseAll()
  engine.loadDeck("b", {id: "on-air", src: "on-air", bpm: 120}, {autoplay: true})
  engine.armHint({track: {id: track, src: track, bpm: 120}, transition: {type: "cut", from_ms: 48000, to_ms: 1500}})
  const opening = Promise.withResolvers()
  t.mock.method(deck.el, "play", () => { deck.el.paused = false; return opening.promise })
  assert.equal(engine.fireHint().ok, true)
  engine.setRate("a", 1.04)
  assert.equal(deck.el.playbackRate, 1)
  engine.clearHint()
  await finish()
  opening.resolve()
  await Promise.resolve()
  assert.equal(deck.entry, null)
  assert.equal(deck.el.paused, true)
  assert.equal(engine.sessionDeck(), "b")
})

test("a late waveform takes the current loop head with its boundaries intact", async t => {
  const {engine, deck, finish} = decodingDeck(t, "a", "busy-loop")
  engine.beatLoop("a", 2)
  const loop = engine.loopState("a")
  engine.setRate("a", 1.04)
  deck.el.at(2.23)
  await finish()
  assert.ok(deck.entry)
  assert.equal(deck.positionMs(), 2230)
  assert.deepEqual(engine.loopState("a"), loop)
})

test("SYNC supersedes a queued pitch while an expired jog bend leaves no retune", async t => {
  const {engine, deck, tick, finish} = decodingDeck(t, "b", "busy-sync-jog")
  engine.jogTurn("b", 5)
  assert.equal(deck.playbackRate, 1)
  tick(4000)
  engine.setRate("b", .98)
  engine.loadDeck("a", {id: "sync-reference", src: "sync-reference", bpm: 126})
  assert.ok(engine.sync("b"))
  assert.equal(deck.el.playbackRate, 1)
  deck.el.at(2.8)
  await finish()
  assert.equal(deck.playbackRate, 1.05)
  assert.equal(deck.positionMs(), 2800)
})

test("a released jog bend during decoding keeps the neutral native source", async t => {
  const {engine, deck, tick, finish} = decodingDeck(t, "a", "busy-transient-jog")
  engine.jogTurn("a", 5)
  tick(4000)
  await finish()
  assert.equal(deck.entry, null)
  assert.equal(deck.playbackRate, 1)
  assert.equal(deck.mediaGain.gain.value, 1)
})

test("an uncached record or refused tempo voice leaves the native deck playing at the requested speed", async t => {
  const track = "refused-native-tempo"
  const {engine, a} = await scratchBooth(t, track)
  const allocate = t.mock.method(engine.ctx, "createBufferSource", () => { throw Error("no audio voice") })
  for (const id of ["uncached-native-tempo", track]) {
    engine.stopAll()
    engine.loadDeck("a", {id, src: id, bpm: 120}, {autoplay: true})
    a.at(3.125)
    engine.setVinylMode("a", true)
    engine.setRate("a", 1.04)
    assert.equal(engine.decks.a.entry, null)
    assert.equal(engine.decks.a.mediaGain.gain.value, 1)
    assert.equal(a.playbackRate, 1.04)
    assert.equal(a.currentTime, 3.125)
    assert.equal(a.paused, false)
    a.at(3.541)
    assert.equal(engine.decks.a.positionMs(), 3541)
  }
  assert.equal(allocate.mock.callCount(), 1)
})

test("a refused pitch buffer returns the current position and new speed to the native player", t => {
  const {engine, deck} = spinningDeck(t, "a", false)
  const heard = deck.platterTime()
  engine.ctx.createBuffer = () => { throw Error("tempo buffer refused") }
  engine.setRate("a", .95)
  assert.equal(deck.entry, null)
  assert.equal(deck.el.currentTime, heard)
  assert.equal(deck.el.playbackRate, .95)
  assert.equal(deck.mediaGain.gain.value, 1)
})

test("pausing during a pitch-locked speed change keeps the chosen tempo for the next PLAY", t => {
  const {engine, deck} = spinningDeck(t, "b", false)
  engine.setRate("b", 1.08)
  engine.playPause("b")
  engine.playPause("b")
  assert.equal(deck.baseRate, 1.08)
  assert.equal(deck.el.playbackRate, 1.08)
})

test("repeated SYNC does not restart a native decoder at the current pitch and tempo", t => {
  const {engine, b, hint} = booth(t)
  hint(null)
  engine.setVinylMode("b", false)
  for (const [key, expected] of [["playbackRate", 1], ["preservesPitch", true]]) {
    Object.defineProperty(b, key, {configurable: true, get: () => expected,
      set: () => assert.fail("unchanged native control was written: " + key)})
  }
  assert.ok(engine.sync("b"))
})

test("SYNC keeps the rehearsed recording when the effective tempo already matches", async t => {
  const rig = booth(t)
  const {engine, a, b, tick} = rig
  preparePassage(rig, "cut")
  engine.confirmPassage()
  a.at(48)
  await Promise.resolve()
  tick(12)
  const deck = engine.decks.b
  deck.bpm = engine.decks.a.bpm = 120
  const recorded = deck.entry
  assert.ok(recorded)
  engine.ctx.currentTime += 1
  assert.ok(engine.sync("b"))
  assert.equal(deck.entry, recorded)
  assert.equal(deck.mediaGain.gain.value, 0)
  assert.equal(b.currentTime, 2.5)
  assert.equal(deck.positionMs(), 3500)

  engine.decks.a.bpm = 126
  engine.ctx.createBuffer = t.mock.fn(() => { throw Error("tempo buffer refused") })
  assert.ok(engine.sync("b"))
  assert.ok(engine.ctx.createBuffer.mock.callCount() > 0)
  assert.equal(deck.entry, null)
  assert.equal(deck.mediaGain.gain.value, 1)
  assert.equal(b.currentTime, 3.5)
  assert.equal(b.playbackRate, 1.05)
})

test("jog bending lets a native decoder resume before changing its rate again", t => {
  const {engine, a, tick} = booth(t)
  engine.setAuto(false)
  a.at(8)
  engine.jogTurn("a", 4)
  const initial = a.playbackRate
  assert.ok(initial > 1)
  // A slow media backend starts reconfiguring on every new value, even if it
  // has yet to deliver the audio from the first turn.
  for (let i = 0; i < 8; i++) {
    engine.ctx.currentTime += .025
    engine.jogTurn("a", 3)
    assert.equal(a.playbackRate, initial)
  }
  a.at(8.24)
  engine.ctx.currentTime += .025
  engine.jogTurn("a", 3)
  assert.ok(a.playbackRate > initial)
  tick(4000)
  assert.equal(a.playbackRate, 1)
})

test("a decoder that keeps pace follows every change of jog direction", t => {
  const {engine, a} = booth(t)
  engine.setAuto(false)
  a.at(8)
  for (const direction of [1, 1, -1, -1, 1, -1]) {
    const previous = a.playbackRate
    engine.ctx.currentTime += .025
    a.at(a.currentTime + .025 * previous)
    engine.jogTurn("a", direction)
    assert.equal(Math.sign(a.playbackRate - previous), direction)
  }
})

test("STOP and a new load cannot inherit a throttled jog or its last native rate", t => {
  const {engine, a, tick} = booth(t)
  a.at(5)
  engine.jogTurn("a", 6)
  engine.ctx.currentTime += .04
  engine.jogTurn("a", 6)
  engine.stopAll()
  tick(4000)
  engine.loadDeck("a", {id: "replacement", src: "replacement"}, {autoplay: true})
  assert.equal(a.playbackRate, 1)
  engine.jogTurn("a", -2)
  assert.ok(a.playbackRate < 1)
  engine.jogTouch("a", true)
  engine.jogTouch("a", false)
  assert.equal(a.playbackRate, 1)
})

for (const from of ["a", "b"]) {
  test("nudging a rehearsed record from " + from + " keeps the audible playhead across a seek and releases it on STOP", async t => {
    const rig = booth(t)
    const {engine} = rig
    const to = from === "a" ? "b" : "a"
    engine.stopAll()
    engine.setAuto(false)
    engine.loadDeck(from, {id: "out", src: "out"}, {autoplay: true})
    engine.loadDeck(to, {id: "into", src: "into"})
    const sr = engine.ctx.sampleRate
    engine.ctx.createBuffer = (channels, length) => {
      const data = Array.from({length: channels}, () => new Float32Array(length))
      return {numberOfChannels: channels, sampleRate: sr, length, duration: length / sr, getChannelData: n => data[n]}
    }
    const audio = engine.ctx.createBuffer(2, 60 * sr)
    const pair = {from, to, fromLoad: engine.decks[from].loadToken, toLoad: engine.decks[to].loadToken}
    const plan = {outgoing: audio, incoming: audio, outStart: 1, lead: 1, inStart: 3, blend: 1}
    assert.ok(engine.armPassage(pair, plan, "cut").ok)
    assert.ok(engine.confirmPassage().ok)
    rig[from].at(2)
    await Promise.resolve()
    const deck = engine.decks[to], recording = deck.entry
    assert.ok(recording)
    const before = deck.positionMs()
    engine.jogTurn(to, 8)
    assert.equal(deck.entry, recording)
    assert.equal(deck.mediaGain.gain.value, 0)
    assert.equal(deck.positionMs(), before)
    engine.ctx.currentTime += .1
    assert.ok(deck.positionMs() > before + 100)
    assert.ok(deck.playbackRate > 1)
    assert.equal(rig[to].playbackRate, 1, "the native backup keeps running at its steady tempo")
    const held = deck.positionMs()
    engine.jogTurn(to, -12)
    assert.equal(deck.positionMs(), held)
    assert.equal(rig[to].currentTime, 3)
    engine.cueTo(to, 8200)
    assert.equal(deck.entry, recording)
    assert.equal(deck.positionMs(), 8200)
    assert.equal(rig[to].currentTime, 8.2)
    engine.stopAll()
    rig.tick(3000)
    assert.equal(rig[to].paused, true)
    assert.equal(rig[to].playbackRate, 1)
  })
}

test("the PA meter releases its listener when the last playing deck pauses and opens fresh on resume", async t => {
  const meters = []
  globalThis.AudioWorkletNode = class extends AudioNodeStub {
    constructor(_ctx, name) {
      super()
      this.commands = []
      this.port = {postMessage: value => this.commands.push(value), close() {}}
      if (name === "beatgrid-passage-meter") meters.push(this)
    }
  }
  t.after(() => { delete globalThis.AudioWorkletNode })
  const {engine, a} = booth(t, {programScore() {}})
  a.dispatchEvent(new Event("playing"))
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(meters.length, 1)
  engine.playPause("a")
  a.dispatchEvent(new Event("pause"))
  assert.deepEqual(meters[0].commands, ["stop"])
  engine.playPause("a")
  a.dispatchEvent(new Event("playing"))
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(meters.length, 2)
  engine.setRoomOutputAvailable(false)
  assert.deepEqual(meters[1].commands, ["stop"], "disconnect excludes the missing room from the grade")
  a.dispatchEvent(new Event("playing"))
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(meters.length, 2, "a decoder waking up cannot reopen a missing PA")
  engine.setRoomOutputAvailable(true)
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(meters.length, 3)
})

test("the PA meter remembers a slow record's longest echo-out from end to end", async t => {
  const meters = []
  globalThis.AudioWorkletNode = class extends AudioNodeStub {
    constructor(_ctx, name, options) {
      super()
      this.history = options?.processorOptions?.historySeconds
      this.requests = []
      this.port = {postMessage: value => this.requests.push(value), close() {}}
      if (name === "beatgrid-passage-meter") meters.push(this)
    }
  }
  t.after(() => { delete globalThis.AudioWorkletNode })
  const {engine, a} = booth(t, {programScore() {}})
  engine.setAuto(false)
  const clock = engine.ctx.currentTime
  t.after(() => { engine.ctx.currentTime = clock })
  engine.ctx.currentTime = 10
  engine.decks.a.bpm = 60
  engine.loadDeck("b", {id: "two", src: "two", duration_ms: 60_000, bpm: 60})
  a.dispatchEvent(new Event("playing"))
  await new Promise(resolve => setImmediate(resolve))
  engine.setTransitionLength(20)
  assert.equal(engine.fireManual("echo").ok, true)
  await new Promise(resolve => setImmediate(resolve))
  const {start, end} = meters[0].requests.find(request => request?.end)
  assert.ok(end - start < meters[0].history, `a ${(end - start).toFixed(1)} s window in ${meters[0].history} s of memory`)
})

for (const type of ["cut", "crossfade", "fade", "echo", "bass_swap", "filter", "lowpass"]) {
  test(`the public reading identifies the actual ${type} only once the receiver accepts playback`, async t => {
    const readings = []
    const {engine, play, advances} = pendingCut(t, "a", {programScore: value => readings.push(value)}, type)
    assert.deepEqual(readings, [])
    play.resolve()
    await Promise.resolve()
    assert.equal(advances.at(-1)?.type, type)
    assert.deepEqual(readings.map(({data, kind, mode, names}) => [data, kind, mode, names.fromDeck, names.toDeck]),
      [[null, type === "crossfade" ? "blend" : type, "auto", "a", "b"]])
    assert.equal(engine.sessionDeck(), "b")
  })
}

test("a missing room holds a saved confirmation and never launches it past the cue", async t => {
  const rig = booth(t), {engine, a, b, advances} = rig
  const {ctx} = engine
  restoreOutputStub(t, ctx)
  ctx.sinkId = "pa"
  ctx.setSinkId = async id => { ctx.sinkId = id }
  ctx.resume = async () => { ctx.state = "running" }
  const room = watchRoomOutput(ctx, engine.setRoomOutputAvailable)
  room.observe([{deviceId: "pa"}, {deviceId: "other"}])
  assert.equal(preparePassage(rig, "cut").ok, true)
  assert.equal(engine.confirmPassage().ok, true)
  const saved = engine.passage()
  ctx.state = "suspended"
  room.observe([{deviceId: "other"}])
  a.at(48)
  rig.tick(500)
  assert.equal(engine.passage(), saved)
  assert.equal(b.plays, 0)
  a.at(49)
  const request = room.choice()
  await engine.setOutputDevice("other")
  assert.equal(await room.selected("other", request), true)
  assert.equal(engine.passage().phase, "missed")
  assert.equal(engine.passage().plan, saved.plan)
  assert.deepEqual(advances, [])
})

test("a restored room before the cue keeps the armed take and launches only after confirmation", async t => {
  const rig = booth(t), {engine, a, b, advances} = rig
  assert.equal(preparePassage(rig, "cut").ok, true)
  engine.setRoomOutputAvailable(false)
  assert.equal(engine.confirmPassage().ok, false)
  engine.setRoomOutputAvailable(true)
  assert.equal(engine.passage().phase, "armed")
  assert.equal(engine.confirmPassage().ok, true)
  engine.setRoomOutputAvailable(false)
  a.at(42)
  engine.setRoomOutputAvailable(true)
  assert.equal(engine.passage().phase, "confirmed")
  a.at(48)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  assert.deepEqual(advances.map(e => e.origin), ["rehearsal"])
})

test("a late driver callback from the lost room cannot fail the new attempt at the same beat", async t => {
  const rig = booth(t), {engine, a, b, advances} = rig, attempts = []
  b.play = () => new Promise(resolve => attempts.push(resolve))
  preparePassage(rig, "cut")
  engine.confirmPassage()
  a.at(48)
  engine.setRoomOutputAvailable(false)
  engine.setRoomOutputAvailable(true)
  assert.equal(attempts.length, 2)
  attempts[0]()
  await Promise.resolve()
  assert.equal(engine.passage().phase, "starting")
  attempts[1]()
  await Promise.resolve()
  assert.deepEqual(advances.map(e => e.origin), ["rehearsal"])
})

test("the record ending during a room outage keeps the missed take available for review", t => {
  const rig = booth(t), {engine, a, advances} = rig
  preparePassage(rig, "cut")
  engine.confirmPassage()
  const take = engine.passage()
  engine.setRoomOutputAvailable(false)
  a.end()
  assert.equal(engine.passage(), take)
  assert.equal(take.phase, "missed")
  engine.setRoomOutputAvailable(true)
  assert.deepEqual(advances, [])
})

for (const [type, from] of [["brake", "a"], ["scratch_cut", "b"]]) {
  for (const primed of [false, true]) {
    test(`losing the PA cancels a ${primed ? "primed" : "pending"} ${type} without landing its private cue`, async t => {
      const {engine, to, advances, gate, start, tick} = await preparedDrop(t, type, from, primed)
      assert.deepEqual(advances, [], "the incoming cue is still private before the PA disappears")
      engine.setRoomOutputAvailable(false)
      gate.resolve()
      await Promise.resolve()
      tick(5000)
      assert.equal(engine.sessionDeck(), from)
      assert.equal(to.paused, true)
      assert.equal(start.includes(2.75), false, "the receiving cue never starts")
      assert.deepEqual(advances, [])
      engine.setRoomOutputAvailable(true)
      tick(5000)
      assert.deepEqual(advances, [])
    })
  }
}

test("ordinary AUTO waits for the chosen room and skips a transition window crossed during the outage", async t => {
  const {engine, a, b, hint, advances, ends} = booth(t)
  hint({type: "crossfade", from_ms: 48_000, to_ms: 1250})
  a.at(47)
  engine.setRoomOutputAvailable(false)
  a.at(48)
  await Promise.resolve()
  assert.equal(b.plays, 0)
  engine.setRoomOutputAvailable(true)
  a.at(48.1)
  assert.equal(b.plays, 0, "a window already crossed must not surprise the room")
  a.end()
  await Promise.resolve()
  assert.deepEqual(advances.map(e => [e.toTrackId, e.type]), [["two", "cut"]])
  assert.deepEqual(ends, [])
})

test("an expired breather holds the same next cue through canplay and manual retries until the room returns", async t => {
  const {engine, a, b, hint, breath, advances, ends, tick} = booth(t)
  hint(breath)
  a.end()
  tick(500)
  engine.setRoomOutputAvailable(false)
  tick(5000)
  b.ready()
  assert.equal(engine.fireHint().ok, false)
  assert.equal(b.plays, 0)
  assert.equal(engine.sessionDeck(), "a")
  engine.setRoomOutputAvailable(true)
  b.ready()
  engine.setRoomOutputAvailable(true)
  await Promise.resolve()
  assert.deepEqual(advances.map(e => [e.toTrackId, e.type]), [["two", "echo"]])
  assert.equal(b.plays, 1)
  assert.equal(b.currentTime, 0.5)
  assert.deepEqual(ends, [])
})

for (const auto of [false, true]) {
  test(`the room holds a native EOF and its queue owner with AUTO ${auto} until reselection`, async t => {
    const {engine, a, b, hint, ends, advances} = booth(t)
    hint(null)
    engine.setAuto(auto)
    engine.setRoomOutputAvailable(false)
    a.end()
    b.ready()
    await Promise.resolve()
    assert.deepEqual([ends.length, advances.length, b.plays], [0, 0, 0])
    assert.equal(engine.sessionDeck(), "a")
    engine.setRoomOutputAvailable(true)
    engine.setRoomOutputAvailable(true)
    b.ready()
    await Promise.resolve()
    assert.deepEqual(ends.map(e => e.trackId), auto ? [] : ["one"])
    assert.deepEqual(advances.map(e => e.toTrackId), auto ? ["two"] : [])
  })
}

test("a suspended missing room cannot be woken by transport, CUE or a failed sink change", async t => {
  const {engine, b, hint, advances} = booth(t)
  hint(null)
  const ctx = engine.ctx
  ctx.state = "suspended"
  const wake = t.mock.fn(async () => { ctx.state = "running" })
  ctx.resume = wake
  ctx.sinkId = "lost"
  engine.setRoomOutputAvailable(false)
  engine.resume()
  assert.equal(engine.fireHint().ok, false)
  assert.equal(engine.fireManual("cut").ok, false)
  engine.playPause("b")
  assert.equal(b.plays, 0)
  assert.equal(engine.togglePfl("b"), true)
  engine.cueButton("b", true)
  engine.cueButton("b", false)
  assert.equal(b.paused, true)
  assert.equal(engine.loadDeck("b", {id: "retry", src: "retry"}, {autoplay: true}), false)
  assert.equal(engine.decks.b.trackId, "two")
  ctx.state = "running"
  ctx.setSinkId = async () => { ctx.state = "suspended"; throw Error("busy") }
  await assert.rejects(engine.setOutputDevice("other"))
  assert.equal(wake.mock.callCount(), 0)
  engine.stopAll()
  engine.setRoomOutputAvailable(true)
  assert.deepEqual(advances, [])
  assert.equal(engine.sessionDeck(), null)
})

test("choosing a room retries the pending EOF cut once, even when no new canplay arrives", async t => {
  const {engine, a, b, hint, advances} = booth(t)
  const gate = Promise.withResolvers()
  const play = t.mock.method(b, "play", () => { b.paused = false; return Promise.resolve() })
  play.mock.mockImplementationOnce(() => { b.paused = false; return gate.promise })
  hint(null)
  a.end()
  engine.setRoomOutputAvailable(false)
  gate.resolve()
  await Promise.resolve()
  assert.deepEqual(advances, [])
  engine.setRoomOutputAvailable(true)
  await Promise.resolve()
  assert.equal(play.mock.callCount(), 2)
  assert.deepEqual(advances.map(e => e.toTrackId), ["two"])
})

test("changing channel count while a running room is missing keeps the new device disconnected", t => {
  const wired = new Set()
  let destination
  t.mock.method(AudioNodeStub.prototype, "connect", function(node) {
    if (node === destination) wired.add(this)
  })
  t.mock.method(AudioNodeStub.prototype, "disconnect", function(node) {
    if (node === destination || node === undefined) wired.delete(this)
  })
  const {engine} = booth(t)
  destination = engine.ctx.destination
  destination.maxChannelCount = 4
  engine.ctx.dispatchEvent(new Event("sinkchange"))
  assert.equal(wired.size, 1)
  engine.setRoomOutputAvailable(false)
  assert.equal(wired.size, 0)
  destination.maxChannelCount = 2
  engine.ctx.dispatchEvent(new Event("sinkchange"))
  engine.setMasterLevel(0.8)
  engine.togglePfl("b")
  assert.equal(wired.size, 0)
  assert.deepEqual(engine.pflState(), {a: false, b: true})
  engine.setRoomOutputAvailable(true)
  assert.equal(wired.size, 1)
})

test("restoring the room before a breather expires keeps its remaining time", async t => {
  const {engine, a, b, hint, breath, advances, tick} = booth(t)
  hint(breath)
  a.end()
  tick(500)
  engine.setRoomOutputAvailable(false)
  tick(500)
  engine.setRoomOutputAvailable(true)
  tick(1499)
  assert.equal(b.plays, 0)
  tick(1)
  await Promise.resolve()
  assert.deepEqual(advances.map(e => e.toTrackId), ["two"])
})

for (const stop of [true, false]) {
  test(`an unheard expired breather follows the latest queue edit and honors STOP=${stop}`, async t => {
    const {engine, a, b, hint, breath, advances, ends, tick} = booth(t)
    hint(breath)
    a.end()
    engine.setRoomOutputAvailable(false)
    tick(3000)
    hint({...breath, to_ms: 875}, "new")
    b.ready()
    if (stop) engine.stopAll()
    engine.setRoomOutputAvailable(true)
    await Promise.resolve()
    assert.equal(b.plays, stop ? 0 : 1)
    assert.deepEqual(advances.map(e => e.toTrackId), stop ? [] : ["new"])
    if (!stop) assert.equal(b.currentTime, 0.875)
    assert.deepEqual(ends, [])
  })
}

test("jog strokes retain the input timestamps when several controller events arrive together", async t => {
  const {engine, commands} = await scratchBooth(t, "queued-hand")
  engine.stopAll()
  for (const deck of ["a", "b"]) {
    assert.ok(engine.loadDeck(deck, {id: "queued-hand", src: "queued-hand"}))
    engine.jogTouch(deck, true, 100)
    for (const stamp of [110, 120, 130]) engine.jogTurn(deck, 1, stamp)
    assert.deepEqual(commands.filter(m => m.type === "scrub").slice(-4).map(m => m.t), [100, 110, 120, 130])
    engine.jogTouch(deck, false, 140)
  }
})

function reserveDecoded(rig, exit = 48, outgoing) {
  const {engine} = rig
  preparePassage(rig, "cut")
  engine.setAuto(false)
  const {pair, plan} = engine.passage()
  engine.cueTo("b", 7000)
  engine.decks.a.playDecoded(plan.outgoing, 47.8, engine.deckMix("a"))
  const mix = {out: outgoing ?? engine.deckMix("a"), into: engine.deckMix("b")}
  assert.ok(engine.armPassage(pair, {...plan, exit, mix}, "cut").ok)
  return plan
}

for (const id of ["a", "b"]) {
  test(`PAUSE and PLAY on deck ${id} resume the rehearsed record while its media backup buffers`, async t => {
    const track = "pause-rehearsal-" + id, other = id === "a" ? "b" : "a"
    const {engine, tick, advances} = await scratchBooth(t, track, 2)
    engine.stopAll()
    engine.loadDeck(id, {id: track, src: track}, {autoplay: true})
    engine.loadDeck(other, {id: "next", src: "next"})
    const from = engine.decks[id], to = engine.decks[other], record = getDeckAudio(track)
    from.playDecoded(record, 3.8)
    const pair = {from: id, to: other, fromLoad: from.loadToken, toLoad: to.loadToken}
    const mix = {out: engine.deckMix(id), into: engine.deckMix(other)}
    const plan = {outgoing: record, incoming: record, outStart: 3, lead: 1, exit: 4, inStart: 1, blend: 1, mix}
    assert.ok(engine.armPassage(pair, plan, "blend").ok)
    assert.ok(engine.confirmPassage().ok)
    engine.ctx.currentTime += .16
    tick(160)
    await Promise.resolve()
    const heard = from.platterTime()
    from.el.currentTime = heard - .015
    from.el.readyState = 2
    engine.playPause(id)
    engine.ctx.currentTime += .12
    assert.equal(engine.passage().phase, "armed")
    assert.ok(Math.abs(from.platterTime() - heard) < .001)
    assert.equal(from.ready(), false, "native media still lacks future data")
    assert.equal(waveformLabel(engine, id), "Pronto", "PLAY can resume from the decoded record")
    engine.playPause(id)
    assert.ok(from.audible())
    assert.equal(waveformLabel(engine, id), "Tocando")
    assert.ok(engine.confirmPassage().ok)
    await Promise.resolve()
    engine.ctx.currentTime += .05
    tick(50)
    await Promise.resolve()
    assert.equal(advances.length, 1)
    assert.equal(engine.sessionDeck(), other)
  })
}

test("a restarted outgoing record rejoins the incoming voice on the rehearsed audio clock", async t => {
  const track = "resumed-clock"
  const rig = await scratchBooth(t, track, 2), {engine, tick} = rig
  engine.stopAll()
  engine.loadDeck("a", {id: track, src: track}, {autoplay: true})
  reserveDecoded(rig)
  const from = engine.decks.a, {pair, plan} = engine.passage()
  const record = getDeckAudio(track)
  from.playDecoded(record, 3.8)
  assert.ok(engine.armPassage(pair, {...plan, outgoing: record, exit: 4}, "blend").ok)
  from.cueMs = 3500
  engine.cueButton("a", true)
  engine.cueButton("a", false)
  engine.playPause("a")
  const starts = [], make = engine.ctx.createBufferSource.bind(engine.ctx)
  t.mock.method(engine.ctx, "createBufferSource", () => {
    const node = make()
    node.start = (when, offset) => starts.push({buffer: node.buffer, when, offset})
    return node
  })
  assert.ok(engine.confirmPassage().ok)
  engine.ctx.currentTime += .46
  tick(460)
  await Promise.resolve()
  const outgoing = starts.find(v => v.buffer === record), incoming = starts.find(v => v.buffer === plan.incoming)
  assert.ok(outgoing && incoming)
  assert.equal(outgoing.when, incoming.when)
  assert.equal(outgoing.offset, 4)
  assert.equal(incoming.offset, plan.inStart)
})

test("a delayed queue reply after PLAY and PAUSE cannot replace the reserved receiver", async t => {
  const rig = booth(t), {engine, tick, advances} = rig
  reserveDecoded(rig)
  const saved = engine.passage(), receiver = engine.decks.b
  engine.playPause("b")
  engine.playPause("b")
  assert.equal(engine.sessionDeck(), "a")
  assert.equal(engine.armHint({source_track_id: "two", track: {id: "third", src: "third"}}), null)
  assert.equal(receiver.trackId, "two")
  assert.equal(receiver.platterTime(), 7)
  assert.equal(engine.passage(), saved)
  assert.equal(engine.armHint({source_track_id: "one", track: {id: "two", src: "two"}}), "b")
  assert.ok(engine.confirmPassage().ok)
  engine.ctx.currentTime += .16
  tick(160)
  await Promise.resolve()
  engine.ctx.currentTime += .05
  tick(50)
  assert.deepEqual(advances.map(e => e.toTrackId), ["two"])
})

function reservePitchLockedRecord(rig, head) {
  const {engine} = rig
  reserveDecoded(rig)
  const {pair, plan} = engine.passage(), sr = engine.ctx.sampleRate
  engine.ctx.createBuffer = (channels, length) => {
    const data = Array.from({length: channels}, () => new Float32Array(length))
    return {numberOfChannels: channels, length, sampleRate: sr, duration: length / sr, getChannelData: i => data[i]}
  }
  const audio = engine.ctx.createBuffer(1, 60 * sr)
  const from = engine.decks.a
  from.playDecoded(audio, head, engine.deckMix("a"))
  const mix = {out: engine.deckMix("a"), into: engine.deckMix("b")}
  assert.ok(engine.armPassage(pair, {...plan, outgoing: audio, mix}, "blend").ok)
  return plan
}

test("an immediate confirmation at neutral pitch recalls the straight record before a pending nudge grain", async t => {
  const rig = booth(t), {engine, tick} = rig
  reservePitchLockedRecord(rig, 47.95)
  const from = engine.decks.a
  engine.jogTurn("a", 8)
  assert.equal(from.playbackRate, 1)
  assert.ok(engine.confirmPassage().ok)
  await Promise.resolve()
  assert.equal(engine.passage().phase, "starting")
  engine.ctx.currentTime += .08
  tick(80)
  assert.equal(engine.sessionDeck(), "b")
  assert.equal(from.playbackRate, 1)
})

test("a pitch change in the render queue schedules the rehearsed cue at its record position", async t => {
  const rig = booth(t), {engine, tick} = rig
  const plan = reservePitchLockedRecord(rig, 47.8)
  const from = engine.decks.a, sr = engine.ctx.sampleRate
  engine.setRate("a", 1.2)
  assert.ok(engine.confirmPassage().ok)
  const first = 256 / sr, cue = first + (.2 - first) / 1.2
  const now = engine.ctx.currentTime
  engine.ctx.currentTime = now + cue - .04
  tick(Math.round((cue - .04) * 1000))
  await Promise.resolve()
  assert.equal(engine.passage().phase, "starting")
  assert.ok(Math.abs(from.platterTime(now + cue) - 48) < 1 / sr)
  engine.ctx.currentTime = now + cue + .002
  tick(45)
  assert.equal(engine.sessionDeck(), "b")
  assert.ok(Math.abs(engine.decks.b.platterTime() - (plan.inStart + .002)) < 1 / sr)
})

test("a confirmed decoded record schedules the other deck on the fractional cue before a busy callback", async t => {
  const rig = booth(t), {engine, b, advances, tick} = rig
  const now = engine.ctx.currentTime
  const plan = reserveDecoded(rig, 48.000007)
  const starts = [], make = engine.ctx.createBufferSource.bind(engine.ctx)
  t.mock.method(engine.ctx, "createBufferSource", () => {
    const voice = make()
    voice.start = (when, offset) => starts.push({when, offset})
    return voice
  })
  assert.ok(engine.confirmPassage().ok)
  engine.ctx.currentTime = now + .16
  tick(160)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  assert.deepEqual(advances, [])
  assert.equal(engine.sessionDeck(), "a")
  assert.equal(starts.length, 1)
  assert.ok(Math.abs(starts[0].when - now - .200007) < 1e-9)
  assert.equal(starts[0].offset, plan.inStart)
  engine.ctx.currentTime = now + .23
  tick(70)
  assert.deepEqual(advances.map(e => e.atMs), [48000])
  assert.equal(engine.sessionDeck(), "b")
})

for (const cancel of [false, true]) {
  test(`reconfirmed deck echoes stay private until the cue and ${cancel ? "can be withdrawn" : "land on time"}`, async t => {
    const rig = booth(t), {engine, tick, advances} = rig
    reserveDecoded(rig)
    const {plan, pair} = engine.passage(), now = engine.ctx.currentTime
    engine.setEchoSend("a", .55)
    engine.setEchoSend("b", .7)
    const mix = {out: engine.deckMix("a"), into: engine.deckMix("b")}
    assert.ok(engine.armPassage(pair, {...plan, mix}, "blend").ok)
    assert.ok(engine.confirmPassage().ok)
    engine.setEchoSend("a", .2)
    engine.setEchoSend("b", .15)
    assert.equal(engine.passage().phase, "armed")
    assert.equal(engine.passage().plan.mix, mix)
    assert.ok(engine.confirmPassage().ok)
    engine.ctx.currentTime = now + .16
    tick(160)
    await Promise.resolve()
    assert.equal(engine.passage().phase, "starting")
    assert.equal(engine.deckMix("a").echo, .2)
    assert.equal(engine.deckMix("b").echo, .15)
    if (cancel) engine.disarmPassage()
    engine.ctx.currentTime = now + .238
    tick(78)
    assert.deepEqual(advances.map(e => e.atMs), cancel ? [] : [48000])
    for (const [id, amount] of [["a", cancel ? .2 : .55], ["b", cancel ? .15 : .7]]) {
      const deck = engine.decks[id]
      assert.equal(engine.deckMix(id).echo, amount)
      assert.equal(deck.echoSend.gain.value, amount * .9)
      assert.ok(Math.abs(deck.channel.gain.value - 1 / (1 + amount * .9 / .4)) < 1e-8)
      engine.setEchoSend(id, .3)
      assert.equal(deck.echoSend.gain.value, .3 * .9)
    }
  })
}

test("an edited outgoing EQ feeds the saved echo in private before the rehearsed cue", async t => {
  const rig = booth(t), {engine, tick} = rig
  reserveDecoded(rig)
  const {plan, pair} = engine.passage(), deck = engine.decks.a, liveDelay = deck.delay
  engine.setEchoSend("a", .55)
  engine.setTone("a", -.3)
  engine.setFilter("a", -.17)
  const mix = {out: engine.deckMix("a"), into: engine.deckMix("b")}
  const savedCutoff = deck.lpf.frequency.value
  const filters = []
  t.mock.method(engine.ctx, "createBiquadFilter", () => {
    const filter = new AudioNodeStub()
    filters.push(filter)
    return filter
  })
  assert.ok(engine.armPassage(pair, {...plan, mix}, "blend").ok)
  engine.setTone("a", .58)
  engine.setFilter("a", .5)
  assert.ok(engine.confirmPassage().ok)
  assert.ok(filters.some(f => f.type === "highshelf" && Math.abs(f.gain.value + 2.7) < 1e-8))
  assert.ok(filters.some(f => f.type === "lowpass" && f.frequency.value === savedCutoff))
  assert.equal(deck.delay, liveDelay)
  assert.ok(Math.abs(deck.toneTreble.gain.value - 5.22) < 1e-8)
  const now = engine.ctx.currentTime
  engine.ctx.currentTime = now + .16
  tick(160)
  await Promise.resolve()
  engine.ctx.currentTime = now + .24
  tick(80)
  assert.notEqual(deck.delay, liveDelay)
  assert.equal(engine.deckMix("a").tone, -.3)
  assert.equal(deck.echoSend.gain.value, .55 * .9)
})

for (const disarm of [false, true]) {
  test(`the echo armed before a last-beat edit ${disarm ? "is discarded on disarm" : "survives reconfirmation with restored knobs"}`, async t => {
    const rig = booth(t), {engine, tick, advances} = rig
    reserveDecoded(rig)
    const {plan, pair} = engine.passage(), deck = engine.decks.a, live = deck.delay
    engine.setEchoSend("a", .55)
    const mix = {out: engine.deckMix("a"), into: engine.deckMix("b")}
    // Web Audio reports the current fader position until its scheduled ramp starts.
    t.mock.method(Param.prototype, "linearRampToValueAtTime", function(value, when) {
      if (when <= engine.ctx.currentTime) this.value = value
    })
    const delays = []
    t.mock.method(engine.ctx, "createDelay", () => {
      const node = new AudioNodeStub()
      delays.push(node)
      return node
    })
    engine.prepareRehearsalEcho("a", mix.out)
    engine.prepareRehearsalEcho("a", {...mix.out, level: .8})
    engine.ctx.currentTime += 2
    assert.ok(engine.armPassage(pair, {...plan, exit: 50, mix}, "blend").ok)
    engine.prepareRehearsalEcho() // Closing the dialog after arming transfers the delay.
    assert.equal(delays.length, 1)
    const pending = delays[0], disconnected = t.mock.method(pending, "disconnect")
    const now = engine.ctx.currentTime
    engine.setTone("a", .5)
    assert.ok(engine.confirmPassage().ok)
    engine.ctx.currentTime = now + .16
    tick(160)
    await Promise.resolve()
    assert.equal(engine.passage().phase, "starting")
    engine.setTone("a", mix.out.tone)
    assert.equal(engine.passage().phase, "armed")
    assert.equal(deck.delay, live)
    assert.equal(disconnected.mock.callCount(), 0)
    if (disarm) engine.disarmPassage()
    else assert.ok(engine.confirmPassage().ok)
    await Promise.resolve()
    engine.ctx.currentTime = now + .24
    tick(80)
    assert.equal(deck.delay, disarm ? live : pending)
    assert.equal(disconnected.mock.callCount(), disarm ? 1 : 0)
    assert.equal(advances.length, disarm ? 0 : 1)
  })
}

for (const path of ["decoded", "native", "disarm"]) {
  test(`the incoming record gets an empty echo at its rehearsed cue: ${path}`, async t => {
    const rig = booth(t), {engine, a, tick} = rig
    if (path === "native") preparePassage(rig)
    else reserveDecoded(rig)
    const {pair, plan} = engine.passage(), to = engine.decks.b
    engine.setEchoSend("b", .7)
    const mix = {out: engine.deckMix("a"), into: engine.deckMix("b")}
    const parked = to.delay, now = engine.ctx.currentTime
    assert.ok(engine.armPassage(pair, {...plan, mix}, "cut").ok)
    assert.ok(engine.confirmPassage().ok)
    if (path === "native") {
      a.at(48)
    } else {
      engine.ctx.currentTime = now + .16
      tick(160)
    }
    await Promise.resolve()
    if (path !== "native") {
      assert.equal(to.delay, parked)
      if (path === "disarm") engine.disarmPassage()
      engine.ctx.currentTime = now + .21
      tick(50)
    }
    if (path === "disarm") {
      assert.equal(to.delay, parked)
      assert.equal(engine.sessionDeck(), "a")
    } else {
      assert.notEqual(to.delay, parked)
      assert.equal(to.echoSend.gain.value, .7 * .9)
      assert.equal(engine.sessionDeck(), "b")
    }
  })
}

for (const [gesture, late] of [["hot cue", false], ["loop wrap", false], ["hot cue", true], ["loop wrap", true]]) {
  test(`the saved echo follows the rehearsed record after an outgoing ${gesture} with ${late ? "a late" : "an on-time"} clock check`, async t => {
    const rig = booth(t), {engine, tick} = rig, from = engine.decks.a
    reserveDecoded(rig)
    const {pair, plan} = engine.passage()
    engine.setEchoSend("a", .55)
    const mix = {out: engine.deckMix("a"), into: engine.deckMix("b")}
    from.playDecoded(plan.outgoing, 47.4, mix.out)
    assert.ok(engine.armPassage(pair, {...plan, mix}, "blend").ok)
    assert.ok(engine.confirmPassage().ok)
    const tail = {}, starts = []
    engine.rehearsal.echoTail = () => tail
    const make = engine.ctx.createBufferSource.bind(engine.ctx)
    t.mock.method(engine.ctx, "createBufferSource", () => {
      const voice = make()
      voice.start = (when, offset) => { if (voice.buffer === tail) starts.push({when, offset}) }
      return voice
    })
    if (gesture === "hot cue") {
      engine.cueTo("a", 47_750)
    } else {
      engine.beatLoop("a", 1)
      engine.ctx.currentTime += .55
      tick(550)
      assert.ok(from.platterTime() < 47.5)
      engine.beatLoop("a", 1)
    }
    const cue = from.cueClock(48)
    assert.ok(engine.confirmPassage().ok)
    const wait = cue + (late ? .02 : -.04) - engine.ctx.currentTime
    engine.ctx.currentTime += wait
    tick(Math.ceil(wait * 1000))
    await Promise.resolve()
    assert.equal(engine.passage()?.phase, late ? undefined : "starting")
    assert.equal(starts.length, 1)
    assert.ok(Math.abs(starts[0].when - Math.max(cue, engine.ctx.currentTime)) < 1e-8)
    assert.ok(Math.abs(starts[0].offset - (late ? .02 : 0)) < 1e-8)
  })
}

test("reconfirming after an outgoing scratch recalls the echo heard before grabbing the record", async t => {
  const track = "scratched-echo"
  const rig = await scratchBooth(t, track, 2, {}, ({engine}) => {
    engine.stopAll()
    engine.loadDeck("a", {id: track, src: track, bpm: 120}, {autoplay: true})
  })
  const {engine, tick} = rig, from = engine.decks.a
  reserveDecoded(rig)
  const {pair, plan} = engine.passage()
  engine.setEchoSend("a", .55)
  const mix = {out: engine.deckMix("a"), into: engine.deckMix("b")}
  const audio = getDeckAudio(from.trackId)
  from.playDecoded(audio, 3.8, mix.out)
  assert.ok(engine.armPassage(pair, {...plan, outgoing: audio, exit: 4, mix}, "blend").ok)
  assert.ok(engine.confirmPassage().ok)
  const tail = {}, start = t.mock.fn()
  engine.rehearsal.echoTail = () => tail
  const make = engine.ctx.createBufferSource.bind(engine.ctx)
  t.mock.method(engine.ctx, "createBufferSource", () => {
    const voice = make()
    voice.start = when => { if (voice.buffer === tail) start(when) }
    return voice
  })
  engine.jogTouch("a", true)
  engine.jogTurn("a", -3)
  engine.jogTouch("a", false)
  assert.equal(engine.passage().phase, "armed")
  const cue = from.cueClock(4)
  assert.ok(engine.confirmPassage().ok)
  assert.equal(start.mock.callCount(), 0)
  const wait = cue - .04 - engine.ctx.currentTime
  engine.ctx.currentTime += wait
  tick(Math.ceil(wait * 1000))
  await Promise.resolve()
  assert.equal(engine.passage().phase, "starting")
  assert.equal(start.mock.callCount(), 1)
  assert.ok(Math.abs(start.mock.calls[0].arguments[0] - cue) < 1e-8)
})

test("a live tempo edit recalls the heard echo tail only on the cue and cancellation silences it", async t => {
  const rig = booth(t), {engine, tick} = rig
  engine.setVinylMode("a", true)
  reserveDecoded(rig)
  const {pair, plan} = engine.passage()
  engine.setEchoSend("a", .55)
  const mix = {out: engine.deckMix("a"), into: engine.deckMix("b")}
  const tail = {}, starts = [], stops = []
  engine.rehearsal.echoTail = () => tail
  const make = engine.ctx.createBufferSource.bind(engine.ctx)
  t.mock.method(engine.ctx, "createBufferSource", () => {
    const voice = make()
    voice.start = when => { if (voice.buffer === tail) starts.push(when) }
    voice.stop = () => { if (voice.buffer === tail) stops.push(true) }
    return voice
  })
  assert.ok(engine.armPassage(pair, {...plan, mix}, "blend").ok)
  engine.setRate("a", 1.05)
  assert.ok(engine.confirmPassage().ok)
  assert.deepEqual(starts, [])
  const now = engine.ctx.currentTime
  engine.ctx.currentTime = now + .15
  tick(150)
  await Promise.resolve()
  assert.equal(engine.passage().phase, "starting")
  assert.equal(starts.length, 1)
  assert.ok(Math.abs(starts[0] - now - .2 / 1.05) < 1e-8)
  engine.disarmPassage()
  assert.ok(stops.length > 0)
  assert.equal(engine.sessionDeck(), "a")
})

test("arming with less than one echo repeat keeps the ringing deck when its knobs are restored", async t => {
  const rig = booth(t), {engine, tick} = rig
  reserveDecoded(rig)
  const {plan, pair} = engine.passage(), live = engine.decks.a.delay
  engine.setEchoSend("a", .55)
  const mix = {out: engine.deckMix("a"), into: engine.deckMix("b")}
  assert.ok(engine.armPassage(pair, {...plan, mix}, "blend").ok)
  engine.setTone("a", .5)
  engine.setTone("a", mix.out.tone)
  assert.ok(engine.confirmPassage().ok)
  engine.ctx.currentTime += .16
  tick(160)
  await Promise.resolve()
  engine.ctx.currentTime += .08
  tick(80)
  assert.equal(engine.sessionDeck(), "b")
  assert.equal(engine.decks.a.delay, live)
})

for (const cancel of [false, true]) {
  test(`reconfirmed Punch ${cancel ? "can be withdrawn" : "lands on the audio cue"} after a live edit`, async t => {
    const levels = [], compressors = []
    t.mock.method(Context.prototype, "createDynamicsCompressor", () => {
      const node = new AudioNodeStub()
      compressors.push(node)
      return node
    })
    const rig = booth(t, {punchApplied: ({level}) => levels.push(level)})
    const {engine, tick, advances} = rig
    reserveDecoded(rig)
    const {plan, pair} = engine.passage(), now = engine.ctx.currentTime
    engine.setPunch(.75)
    const mix = {out: engine.deckMix("a"), into: engine.deckMix("b"), punch: engine.punchLevel()}
    assert.ok(engine.armPassage(pair, {...plan, mix}, "blend").ok)
    assert.ok(engine.confirmPassage().ok)
    engine.setPunch(.18)
    assert.equal(engine.passage().phase, "armed")
    assert.equal(engine.passage().plan.mix, mix)
    const live = compressors.find(node => node.threshold.value === -24 * .18)
    assert.ok(live)
    assert.ok(engine.confirmPassage().ok)
    engine.ctx.currentTime = now + .16
    tick(160)
    await Promise.resolve()
    assert.equal(engine.passage().phase, "starting")
    assert.equal(engine.punchLevel(), .18)
    assert.equal(live.threshold.value, -24 * .18)
    assert.deepEqual(levels, [])
    const staged = compressors.find(node => node.threshold.value === -24 * .75)
    assert.ok(staged)
    if (cancel) engine.disarmPassage()
    engine.ctx.currentTime = now + .238
    tick(78)
    assert.deepEqual(advances.map(e => e.atMs), cancel ? [] : [48000])
    assert.deepEqual(levels, cancel ? [] : [.75])
    assert.equal(engine.punchLevel(), cancel ? .18 : .75)
    engine.setPunch(.33)
    assert.equal((cancel ? live : staged).threshold.value, -24 * .33)
  })
}

for (const [control, setter] of Object.entries({
  echo: "setEchoSend", punch: "setPunch", tone: "setTone", filter: "setFilter", level: "setDeckLevel"
})) {
  for (const value of [.18, .37]) {
    test(`${control} input after the cue but before the panel refresh keeps the DJ's ${value} on the panel and in the room`, async t => {
      let panel
      const rig = booth(t, {
        punchApplied: ({level}) => { if (control === "punch") panel = level },
        mixApplied: ({deck, mix}) => { if (control !== "punch" && deck === "b") panel = mix[control] }
      })
      const {engine, tick} = rig
      reserveDecoded(rig)
      const {plan, pair} = engine.passage(), now = engine.ctx.currentTime
      const turn = amount => {
        panel = amount
        if (control === "punch") engine.setPunch(amount)
        else engine[setter]("b", amount)
      }
      turn(.75)
      const mix = {out: engine.deckMix("a"), into: engine.deckMix("b"), punch: engine.punchLevel()}
      assert.ok(engine.armPassage(pair, {...plan, mix}, "blend").ok)
      turn(.18)
      assert.ok(engine.confirmPassage().ok)
      engine.ctx.currentTime = now + .16
      tick(160)
      await Promise.resolve()
      assert.equal(engine.passage().phase, "starting")
      engine.ctx.currentTime = now + .21
      turn(value)
      tick(70)
      assert.equal(engine.sessionDeck(), "b")
      assert.equal(control === "punch" ? engine.punchLevel() : engine.deckMix("b")[control], value)
      assert.equal(panel, value)
    })
  }
}

for (const cancel of [false, true]) {
  test(`edited deck EQ and levels are ${cancel ? "withdrawn before" : "applied on"} the rehearsed audio cue`, async t => {
    const rig = booth(t), {engine, tick, advances} = rig
    reserveDecoded(rig)
    const {plan, pair} = engine.passage(), now = engine.ctx.currentTime
    const liveA = engine.deckMix("a"), liveB = engine.deckMix("b")
    const mix = {out: {...liveA, tone: -.3, level: .83}, into: {...liveB, filter: .12, tone: -.18, level: .64}}
    const params = [engine.decks.a.gain.gain, engine.decks.a.toneBass.gain,
      engine.decks.b.hpf.frequency, engine.decks.b.toneTreble.gain, engine.decks.b.gain.gain]
    const events = new Map(params.map(p => [p, []]))
    for (const [p, queue] of events) {
      for (const method of ["setValueAtTime", "setTargetAtTime"]) {
        t.mock.method(p, method, (value, at) => queue.push({value, at}))
      }
      t.mock.method(p, "cancelScheduledValues", at => {
        for (let i = queue.length - 1; i >= 0; i--) if (queue[i].at >= at) queue.splice(i, 1)
      })
    }
    assert.ok(engine.armPassage(pair, {...plan, mix}, "cut").ok)
    assert.ok(engine.confirmPassage().ok)
    engine.ctx.currentTime = now + .16
    tick(160)
    await Promise.resolve()
    assert.deepEqual(engine.deckMix("a"), liveA)
    assert.deepEqual(engine.deckMix("b"), liveB)
    // A controller can repeat its current position while the audio cue is queued.
    for (const [id, live] of [["a", liveA], ["b", liveB]]) {
      engine.setDeckLevel(id, live.level)
      engine.setTone(id, live.tone)
      engine.setFilter(id, live.filter)
    }
    const expected = [.83, 2.7, 10 * 400 ** .12, -.18 * 9, .64]
    for (const [i, param] of params.entries()) {
      const scheduled = events.get(param).at(-1)
      assert.ok(scheduled && Math.abs(scheduled.at - (now + .2)) < 1e-8)
      assert.ok(Math.abs(scheduled.value - expected[i]) < 1e-8)
    }
    if (cancel) engine.disarmPassage()
    engine.ctx.currentTime = now + .235
    tick(75)
    if (cancel) {
      assert.ok([...events.values()].every(queue => queue.length === 0))
      assert.deepEqual(advances, [])
      assert.deepEqual(engine.deckMix("b"), liveB)
    } else {
      assert.deepEqual(advances.map(e => e.atMs), [48000])
      assert.deepEqual(engine.deckMix("b"), mix.into)
    }
  })
}

for (const confirmed of [false, true]) {
  test(`LOAD on the reserved record preserves its cue and ${confirmed ? "scheduled" : "armed"} transition`, async t => {
    const rig = booth(t), {engine, tick, advances} = rig
    reserveDecoded(rig)
    const saved = engine.passage(), receiver = engine.decks.b
    const start = engine.ctx.currentTime
    if (confirmed) {
      assert.ok(engine.confirmPassage().ok)
      engine.ctx.currentTime = start + .16
      tick(160)
      await Promise.resolve()
    }
    assert.equal(engine.loadDeck("b", {id: "two", src: "two"}), "unchanged")
    assert.equal(receiver.loadToken, saved.pair.toLoad)
    assert.equal(receiver.platterTime(), 7)
    assert.equal(engine.passage(), saved)
    if (!confirmed) {
      assert.ok(engine.confirmPassage().ok)
      engine.ctx.currentTime = start + .16
      tick(160)
      await Promise.resolve()
    }
    engine.ctx.currentTime = start + .21
    tick(50)
    assert.deepEqual(advances.map(e => e.toTrackId), ["two"])
  })
}

for (const action of ["disarm", "pause", "pitch", "load", "output", "reject"]) {
  test(`an accepted or pending decoded cue remains revocable before the beat: ${action}`, async t => {
    const rig = booth(t), {engine, a, b, advances, tick} = rig
    const now = engine.ctx.currentTime
    reserveDecoded(rig)
    const gate = Promise.withResolvers()
    if (action === "reject") t.mock.method(b, "play", () => { b.paused = false; return gate.promise })
    engine.confirmPassage()
    engine.ctx.currentTime = now + .16
    tick(160)
    await Promise.resolve()
    assert.equal(engine.decks.b.platterTime(), 7)
    if (action === "disarm") engine.disarmPassage()
    if (action === "pause") engine.playPause("a")
    if (action === "pitch") engine.setRate("a", 1.015)
    if (action === "load") assert.ok(engine.loadDeck("b", {id: "fresh-queued", src: "new"}, {atMs: 9000}))
    if (action === "output") engine.setRoomOutputAvailable(false)
    if (action === "reject") gate.reject(Error("refused"))
    await Promise.resolve()
    engine.ctx.currentTime = now + .35
    tick(190)
    assert.deepEqual(advances, [])
    assert.equal(b.paused, true)
    if (action !== "load") assert.equal(engine.decks.b.platterTime(), 7)
    else {
      b.dispatchEvent(new Event("canplay"))
      assert.equal(engine.decks.b.dropCue, null)
      assert.equal(engine.decks.b.platterTime(), 9)
    }
    assert.equal(a.paused, action === "pause")
  })
}

test("a future pitch change can be withdrawn without scheduling a stop on the live source", async t => {
  const rig = booth(t), {engine, tick, advances, b} = rig
  const voices = [], make = engine.ctx.createBufferSource.bind(engine.ctx)
  t.mock.method(engine.ctx, "createBufferSource", () => {
    const node = make(), stops = [], starts = []
    node.start = (...args) => starts.push(args)
    node.stop = (...args) => stops.push(args)
    voices.push({stops, starts})
    return node
  })
  const now = engine.ctx.currentTime, from = engine.decks.a
  reserveDecoded(rig, 48, {...engine.deckMix("a"), vinyl: true, rate: 1.05})
  assert.ok(engine.confirmPassage().ok)
  engine.ctx.currentTime = now + .16
  tick(160)
  await Promise.resolve()
  assert.equal(voices.filter(v => v.starts.length).length, 3)
  assert.deepEqual(voices[0].stops, [])
  assert.equal(from.playbackRate, 1)
  engine.disarmPassage()
  assert.deepEqual(voices[0].stops, [])
  assert.equal(b.paused, true)
  assert.deepEqual(advances, [])
  assert.ok(from.audible())
})

for (const expired of [false, true]) {
  test(`after a reconfirmed jog, a delayed PLAY ${expired ? "leaves an expired entry silent" : "joins the rehearsed beat"}`, async t => {
    const rig = booth(t), {engine, b, tick, advances} = rig
    reserveDecoded(rig)
    const {pair, plan} = engine.passage()
    const mix = {...plan.mix, into: {...plan.mix.into, rate: 1.04, vinyl: true}}
    const inStart = expired ? plan.incoming.duration - .01 : plan.inStart
    assert.ok(engine.armPassage(pair, {...plan, inStart, mix}, "blend").ok)
    assert.ok(engine.confirmPassage().ok)
    t.mock.method(Param.prototype, "linearRampToValueAtTime", function(value, when) {
      if (when <= engine.ctx.currentTime) this.value = value
    })
    const now = engine.ctx.currentTime, ready = Promise.withResolvers()
    engine.ctx.currentTime = now + .16
    tick(160)
    await Promise.resolve()
    engine.jogTurn("b", -2)
    t.mock.method(b, "play", () => { b.paused = false; return ready.promise })
    assert.ok(engine.confirmPassage().ok)
    assert.equal(engine.passage().phase, "starting")
    engine.ctx.currentTime = now + .218
    ready.resolve()
    await Promise.resolve()
    engine.ctx.currentTime = now + .219
    tick(70)
    if (expired) {
      assert.equal(b.paused, true)
      assert.equal(engine.sessionDeck(), "a")
      assert.deepEqual(advances, [])
    } else {
      assert.equal(engine.sessionDeck(), "b")
      assert.ok(Math.abs(engine.decks.b.platterTime() - (inStart + .019 * mix.into.rate)) < 1 / engine.ctx.sampleRate)
    }
  })
}

test("taking the incoming scratch pad before a rehearsed cut withdraws its scheduled handoff", async t => {
  const rig = await scratchBooth(t, "two", 2)
  const {engine, tick, advances} = rig
  reserveDecoded(rig)
  assert.ok(engine.confirmPassage().ok)
  engine.ctx.currentTime += .16
  tick(160)
  await Promise.resolve()
  assert.equal(engine.passage().phase, "starting")
  assert.ok(engine.startAutoScratch("b", "baby").ok)
  assert.equal(engine.passage().phase, "armed")
  engine.ctx.currentTime += .09
  tick(90)
  assert.deepEqual(advances, [])
  assert.equal(engine.sessionDeck(), "a")
  assert.equal(engine.passage().phase, "missed")
  assert.equal(engine.decks.b.audible(), false)
  engine.stopAutoScratch("b")
  assert.equal(engine.decks.b.platterTime(), 7)
})

for (const id of ["a", "b"]) {
  test(`a loop pad on deck ${id} withdraws a queued rehearsal until the DJ confirms again`, async t => {
    const rig = booth(t), {engine, tick, advances} = rig
    reserveDecoded(rig)
    const saved = engine.passage()
    assert.ok(engine.confirmPassage().ok)
    engine.ctx.currentTime += .16
    tick(160)
    await Promise.resolve()
    assert.equal(engine.passage().phase, "starting")
    engine.beatLoop(id, 2)
    assert.equal(engine.passage(), saved)
    assert.equal(saved.phase, "armed")
    assert.equal(engine.loopState(id).on, true)
    engine.ctx.currentTime += .09
    tick(90)
    assert.deepEqual(advances, [])
    assert.equal(engine.decks.b.el.paused, true)
  })
}

test("a loop pad on the first incoming beat captures the playing record and stays active", async t => {
  const rig = booth(t), {engine, tick} = rig
  const plan = reserveDecoded(rig)
  assert.ok(engine.confirmPassage().ok)
  engine.ctx.currentTime += .16
  tick(160)
  await Promise.resolve()
  engine.ctx.currentTime += .046
  engine.beatLoop("b", 1)
  tick(50)
  assert.equal(engine.sessionDeck(), "b")
  assert.equal(engine.loopState("b").startMs, Math.round((plan.inStart + .006) * 1000))
  assert.equal(engine.loopState("b").on, true)
})

for (const landed of [false, true]) {
  test(`a hot cue at the parked position ${landed ? "seeks the playing deck after the audio beat" : "leaves the queued entrance on the rehearsed beat"}`, async t => {
    const rig = booth(t), {engine, tick} = rig
    const plan = reserveDecoded(rig), now = engine.ctx.currentTime
    assert.ok(engine.confirmPassage().ok)
    engine.ctx.currentTime = now + .16
    tick(160)
    await Promise.resolve()
    assert.equal(engine.passage().phase, "starting")
    assert.equal(engine.decks.b.platterTime(), 7)
    if (landed) engine.ctx.currentTime = now + .205
    engine.cueTo("b", 7000)
    if (!landed) assert.equal(engine.passage().phase, "starting")
    engine.ctx.currentTime = now + .25
    tick(90)
    assert.equal(engine.sessionDeck(), "b")
    const expected = landed ? 7 + .045 - 256 / engine.ctx.sampleRate : plan.inStart + .05
    assert.ok(Math.abs(engine.decks.b.platterTime() - expected) < 1 / engine.ctx.sampleRate)
  })
}

test("turning the incoming jog at the audio cue bends the playing record from its rehearsed head", async t => {
  const rig = booth(t), {engine, tick, advances} = rig
  reserveDecoded(rig)
  const {pair, plan} = engine.passage()
  assert.ok(engine.armPassage(pair, {...plan, mix: {...plan.mix, into: {...plan.mix.into, vinyl: true}}}, "cut").ok)
  assert.ok(engine.confirmPassage().ok)
  const now = engine.ctx.currentTime
  engine.ctx.currentTime = now + .16
  tick(160)
  await Promise.resolve()
  assert.equal(engine.passage().phase, "starting")
  assert.equal(engine.decks.b.platterTime(), 7)

  // The first sample reached the room, but the panel timer has not run yet.
  engine.ctx.currentTime = now + .205
  engine.jogTurn("b", 8)
  const head = engine.decks.b.platterTime()
  assert.ok(Math.abs(head - (plan.inStart + .005)) < 1 / engine.ctx.sampleRate, String(head))
  assert.ok(engine.decks.b.playbackRate > 1)
  assert.equal(advances.length, 1)
})

for (const gesture of ["pitch", "sync"]) {
  test(`repeating ${gesture} before the cue leaves the queued incoming record at its rehearsed rate`, async t => {
    const rig = booth(t), {engine, tick} = rig
    reserveDecoded(rig)
    const {pair, plan} = engine.passage()
    engine.decks.a.bpm = 110.4
    engine.decks.b.bpm = 120
    const mix = {out: engine.deckMix("a"), into: {...engine.deckMix("b"), rate: 1.04, vinyl: true}}
    assert.ok(engine.armPassage(pair, {...plan, mix}, "blend").ok)
    engine.setRate("b", .92)
    assert.ok(engine.confirmPassage().ok)
    engine.ctx.currentTime += .16
    tick(160)
    await Promise.resolve()
    if (gesture === "pitch") engine.setRate("b", .92)
    else assert.ok(engine.sync("b"))
    assert.equal(engine.passage().phase, "starting")
    engine.ctx.currentTime += .06
    tick(60)
    assert.equal(engine.decks.b.playbackRate, 1.04)
  })

  test(`${gesture} at the audio cue uses the recalled tempo before the panel updates`, async t => {
    const rig = booth(t), {engine, tick} = rig
    reserveDecoded(rig)
    const {pair, plan} = engine.passage()
    engine.decks.a.bpm = engine.decks.b.bpm = 120
    const mix = {out: {...engine.deckMix("a"), rate: 1.04, vinyl: true}, into: {...engine.deckMix("b"), rate: .97, vinyl: true}}
    assert.ok(engine.armPassage(pair, {...plan, mix}, "blend").ok)
    engine.setRate("b", .92)
    assert.ok(engine.confirmPassage().ok)
    const now = engine.ctx.currentTime
    engine.ctx.currentTime = now + .16
    tick(160)
    await Promise.resolve()
    assert.equal(engine.passage().phase, "starting")
    engine.ctx.currentTime = now + .205
    if (gesture === "pitch") engine.setRate("b", .92)
    else assert.ok(engine.sync("b"))
    tick(50)
    const expected = gesture === "pitch" ? .92 : 1.04
    assert.equal(engine.sessionDeck(), "b")
    assert.equal(engine.deckMix("b").rate, expected)
    assert.equal(engine.decks.b.el.playbackRate, expected)
  })
}

test("rescue sees the actual room handoff even before the delayed confirmation callback runs", async t => {
  const rig = booth(t), {engine, tick, advances} = rig
  reserveDecoded(rig)
  const now = engine.ctx.currentTime
  engine.confirmPassage()
  engine.ctx.currentTime = now + .16
  tick(160)
  await Promise.resolve()
  engine.ctx.currentTime = now + .214
  assert.ok(engine.cancelTransition().ok)
  assert.equal(advances.length, 1)
  assert.equal(engine.sessionDeck(), "a")
  tick(100)
  assert.equal(advances.length, 1)
})

test("returning the PA before the beat schedules the cue once after an abandoned PLAY", async t => {
  const rig = booth(t), {engine, tick, b, advances} = rig
  reserveDecoded(rig)
  const now = engine.ctx.currentTime, blocked = Promise.withResolvers()
  t.mock.method(b, "play", () => { b.paused = false; return blocked.promise }, {times: 1})
  engine.confirmPassage()
  engine.ctx.currentTime = now + .15
  tick(150)
  engine.setRoomOutputAvailable(false)
  blocked.resolve()
  await Promise.resolve()
  assert.equal(b.paused, true)
  engine.ctx.currentTime = now + .18
  engine.setRoomOutputAvailable(true)
  await Promise.resolve()
  assert.deepEqual(advances, [])
  assert.equal(b.paused, false)
  engine.ctx.currentTime = now + .23
  tick(80)
  assert.deepEqual(advances.map(e => e.toTrackId), ["two"])
})

test("an incoming PCM near its end owns the beat even if its end callback runs before the room timer", async t => {
  const rig = booth(t), {engine, tick, advances} = rig
  reserveDecoded(rig)
  const {plan, pair} = engine.passage()
  const lastFrames = 0.006
  assert.ok(engine.armPassage(pair, {...plan, inStart: plan.incoming.duration - lastFrames, blend: lastFrames}, "cut").ok)
  const voices = [], make = engine.ctx.createBufferSource.bind(engine.ctx)
  t.mock.method(engine.ctx, "createBufferSource", () => {
    const node = make()
    voices.push(node)
    return node
  })
  const now = engine.ctx.currentTime
  engine.confirmPassage()
  engine.ctx.currentTime = now + .16
  tick(160)
  await Promise.resolve()
  engine.ctx.currentTime = now + .23
  voices[0].onended()
  assert.deepEqual(advances.map(e => e.toTrackId), ["two"])
  tick(150)
  assert.equal(advances.length, 1)
})

test("a fresh queue hint that lands after the audio beat cannot reset the incoming deck", async t => {
  const rig = booth(t), {engine, tick, advances, hint} = rig
  reserveDecoded(rig)
  const now = engine.ctx.currentTime
  engine.confirmPassage()
  engine.ctx.currentTime = now + .16
  tick(160)
  await Promise.resolve()
  engine.ctx.currentTime = now + .214
  assert.equal(hint({type: "cut"}, "third"), false) // the previous deck still owns its tail
  assert.deepEqual(advances.map(e => e.toTrackId), ["two"])
  assert.equal(engine.decks.b.trackId, "two")
  tick(100)
  assert.equal(hint({type: "cut"}, "third"), "a")
})

for (const id of ["a", "b"]) {
  test(`releasing the jog on deck ${id} resumes the audible record at the position under the hand`, async t => {
    const track = "jog-resume-" + id
    const {engine, commands} = await scratchBooth(t, track, 2)
    engine.stopAll()
    engine.loadDeck(id, {id: track, src: "music"}, {autoplay: true})
    const deck = engine.decks[id]
    engine.setVinylMode(id, true)
    engine.setRate(id, 1.06)
    deck.playDecoded(getDeckAudio(track), 2, engine.deckMix(id))
    engine.ctx.currentTime += .5
    const before = deck.platterTime()
    assert.equal(deck.el.currentTime, 0)
    engine.jogTouch(id, true, 100)
    assert.ok(Math.abs(engine.scratchPosSec(id) - before) < .001)
    engine.jogTurn(id, 5, 112)
    engine.jogTurn(id, -9, 124)
    const underHand = engine.scratchPosSec(id)
    let entryGain, voiceStart
    const create = engine.ctx.createBufferSource.bind(engine.ctx)
    t.mock.method(engine.ctx, "createBufferSource", () => {
      const source = create()
      source.connect = output => {
        entryGain = output.gain
        t.mock.method(entryGain, "setValueAtTime")
        t.mock.method(entryGain, "linearRampToValueAtTime")
      }
      source.start = (when, offset) => { voiceStart = {when, offset} }
      return source
    })
    engine.jogTouch(id, false, 136)
    const now = engine.ctx.currentTime
    assert.deepEqual(voiceStart, {when: now, offset: underHand})
    assert.deepEqual(entryGain.setValueAtTime.mock.calls.map(call => call.arguments), [[0, now]])
    assert.deepEqual(entryGain.linearRampToValueAtTime.mock.calls.map(call => call.arguments), [[1, now + .004]])
    assert.equal(commands.at(-1).type, "stop")
    assert.ok(Math.abs(deck.platterTime() - underHand) < .001)
    engine.ctx.currentTime += .25
    assert.ok(Math.abs(deck.platterTime() - underHand - .25 * 1.06) < .001)
    assert.equal(deck.mediaGain.gain.value, 0)
  })
}

test("the released platter can play while its native backup buffers, and a late canplay follows its current head", async t => {
  const id = "jog-buffering"
  const {engine, b} = await scratchBooth(t, id)
  engine.loadDeck("b", {id, src: "music"}, {autoplay: true})
  const deck = engine.decks.b
  deck.playDecoded(getDeckAudio(id), 2)
  engine.jogTouch("b", true)
  engine.jogTurn("b", 3)
  const head = engine.scratchPosSec("b")
  b.readyState = 2
  engine.jogTouch("b", false)
  engine.ctx.currentTime += .5
  assert.ok(Math.abs(deck.platterTime() - head - .5) < .001)
  b.ready()
  assert.ok(Math.abs(b.currentTime - head - .5) < .001)
  assert.equal(deck.mediaGain.gain.value, 0)

  engine.jogTouch("b", true)
  b.readyState = 2
  engine.jogTouch("b", false)
  engine.stopAll()
  const plays = b.plays
  b.ready()
  assert.equal(b.plays, plays)
  assert.equal(deck.entry, null)
})

test("a jogged native player stays native and an unavailable return voice falls back to it", async t => {
  const id = "jog-native-backup"
  const {engine, b} = await scratchBooth(t, id)
  engine.loadDeck("b", {id, src: "music"}, {autoplay: true})
  const deck = engine.decks.b
  for (const wasDecoded of [false, true]) {
    if (wasDecoded) {
      deck.playDecoded(getDeckAudio(id), 2)
      t.mock.method(engine.ctx, "createBufferSource", () => { throw new Error("voice unavailable") })
    }
    engine.jogTouch("b", true)
    engine.jogTurn("b", 7)
    const head = engine.scratchPosSec("b")
    engine.jogTouch("b", false)
    assert.equal(deck.entry, null)
    assert.equal(b.paused, false)
    assert.equal(b.currentTime, head)
  }
})

for (const id of ["a", "b"]) {
  test(`CUE on deck ${id} returns, auditions and latches the same audible recording`, async t => {
    const track = "audition-" + id
    const {engine} = await scratchBooth(t, track, 2)
    engine.stopAll()
    engine.loadDeck(id, {id: track, src: track, markers: [{type: "intro", ms: 1250}]}, {autoplay: true})
    const deck = engine.decks[id]
    deck.playDecoded(getDeckAudio(track), 3)
    engine.ctx.currentTime += .5
    engine.cueButton(id, true)
    engine.cueButton(id, false)
    assert.equal(deck.audible(), false)
    assert.equal(deck.platterTime(), 1.25)

    for (const latch of [false, true]) {
      engine.cueButton(id, true)
      engine.ctx.currentTime += .4
      assert.ok(Math.abs(deck.platterTime() - 1.65) < .001)
      if (latch) engine.playPause(id)
      engine.cueButton(id, false)
      engine.ctx.currentTime += .25
      const expected = latch ? 1.9 : 1.25
      assert.ok(Math.abs(deck.platterTime() - expected) < .001)
      assert.equal(deck.audible(), latch)
    }
  })
}

test("a direct PLAY after returning the recording to CUE starts at the marker, even before native canplay", async t => {
  const track = "cue-then-play"
  const {engine, b} = await scratchBooth(t, track, 2)
  engine.loadDeck("b", {id: track, src: track}, {autoplay: true})
  const deck = engine.decks.b
  deck.playDecoded(getDeckAudio(track), 1.5)
  b.readyState = 2
  engine.cueButton("b", true)
  engine.cueButton("b", false)
  engine.playPause("b")
  engine.ctx.currentTime += .5
  assert.equal(deck.platterTime(), .5)
  engine.stopAll()
  const plays = b.plays
  b.ready()
  assert.equal(b.plays, plays)
  assert.equal(deck.entry, null)
})

test("a replacement track keeps its own CUE transport and a missed recording allocation can still audition", async t => {
  const track = "cue-previous-record", next = "cue-replacement"
  const {engine, b} = await scratchBooth(t, [track, next])
  engine.loadDeck("b", {id: track, src: track}, {autoplay: true})
  const deck = engine.decks.b
  deck.playDecoded(getDeckAudio(track), 1)
  engine.cueButton("b", true)
  engine.cueButton("b", false)

  const refused = t.mock.method(engine.ctx, "createBufferSource", () => { throw new Error("voice unavailable") })
  engine.cueButton("b", true)
  assert.equal(deck.entry, null)
  assert.equal(b.paused, false)
  assert.equal(refused.mock.callCount(), 1)
  engine.cueButton("b", false)
  refused.mock.restore()

  deck.playDecoded(getDeckAudio(track), 1)
  engine.cueButton("b", true)
  engine.cueButton("b", false)
  assert.equal(engine.loadDeck("b", {id: next, src: next}), true)
  assert.equal(deck.resumeFromRecording, false)
  assert.equal(deck.entry, null)
  const preview = t.mock.method(deck, "playDecoded")
  engine.cueButton("b", true)
  assert.equal(preview.mock.calls[0].arguments[0], getDeckAudio(next))
  assert.equal(preview.mock.calls[0].arguments[1], 0)
  assert.equal(b.paused, false)
  assert.equal(deck.mediaGain.gain.value, 0)
})

for (const id of ["a", "b"]) {
  test(`the scratch pad returns deck ${id} to its recording even when its backup was paused`, async t => {
    const track = "pad-owner-" + id
    const {engine} = await scratchBooth(t, track, 2)
    engine.stopAll()
    engine.loadDeck(id, {id: track, src: track}, {autoplay: true})
    const deck = engine.decks[id]
    deck.playDecoded(getDeckAudio(track), 1.2)
    deck.el.pause()
    engine.ctx.currentTime += .45
    const center = deck.platterTime()
    assert.deepEqual(engine.startAutoScratch(id, "baby"), {ok: true})
    assert.equal(engine.scratchPosSec(id), center)
    engine.ctx.currentTime += .3
    engine.stopAutoScratch(id)
    engine.ctx.currentTime += .25
    assert.ok(Math.abs(deck.platterTime() - center - .25) < .001)
    assert.equal(deck.mediaGain.gain.value, 0)
  })
}

for (const missing of ["processor", "samples"]) {
  test(`a pad waiting for its ${missing} leaves the current recording playing`, async t => {
    const cached = "pad-arriving-" + missing
    const {engine} = await scratchBooth(t, cached, 2, {}, () => {
      if (missing === "processor") delete globalThis.AudioWorkletNode
    })
    const id = missing === "samples" ? "waiting-waveform" : cached
    engine.loadDeck("b", {id, src: id}, {autoplay: true})
    const deck = engine.decks.b
    deck.playDecoded(getDeckAudio(cached), 1)
    deck.el.pause()
    const voice = deck.entry
    assert.deepEqual(engine.startAutoScratch("b", "baby"), {ok: false, reason: "not_ready"})
    assert.equal(deck.entry, voice)
    engine.ctx.currentTime += .7
    assert.ok(Math.abs(deck.platterTime() - 1.7) < .001)
  })
}

test("leaving a booth ends only its own headphone stream on the shared audio context", t => {
  const {engine} = booth(t)
  const [oldPhones] = engine.cueStream().getTracks()
  const [otherOutput] = engine.ctx.createMediaStreamDestination().stream.getTracks()
  const next = createEngine({deckElA: new Media(), deckElB: new Media()})
  t.after(() => next.destroy())
  const [newPhones] = next.cueStream().getTracks()
  assert.equal(next.ctx, engine.ctx)

  engine.destroy()
  assert.equal(oldPhones.readyState, "ended")
  assert.equal(newPhones.readyState, "live")
  assert.equal(otherOutput.readyState, "live")
})

test("scratch ports belong only to a mounted booth, even if its module arrives late", async t => {
  const nodes = []
  globalThis.AudioWorkletNode = class extends AudioNodeStub {
    constructor(ctx, name) {
      super()
      if (name === "scratch-processor") nodes.push(this)
    }
    port = {close: () => { this.closed = true }, postMessage() {}}
    disconnect() { this.disconnected = true }
  }
  t.after(() => { delete globalThis.AudioWorkletNode })
  const {engine} = booth(t)
  engine.destroy()
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(nodes.length, 0)

  const next = createEngine({deckElA: new Media(), deckElB: new Media()})
  t.after(() => next.destroy())
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(nodes.length, 2)
  next.destroy()
  assert.ok(nodes.every(n => n.closed && n.disconnected))
})

test("the booth transports both decks with no scratch worklet on the device", async t => {
  const {engine: probe} = booth(t)
  const ctx = probe.ctx, defaultWorklet = ctx.audioWorklet
  probe.destroy()
  ctx.audioWorklet = undefined
  t.after(() => { ctx.audioWorklet = defaultWorklet })
  const a = new Media(), b = new Media()
  const engine = createEngine({deckElA: a, deckElB: b})
  t.after(() => engine.destroy())
  await new Promise(resolve => setImmediate(resolve))
  engine.loadDeck("a", {id: "room", src: "room"}, {autoplay: true})
  engine.loadDeck("b", {id: "phones", src: "phones"})
  engine.setCrossfader(0)
  engine.togglePfl("b")
  engine.cueButton("b", true)
  assert.equal(a.paused, false)
  assert.equal(b.paused, false)
  assert.equal(engine.scratchReady("b"), false)
  engine.cueButton("b", false)
  assert.equal(b.paused, true)
  assert.equal(a.paused, false)
})

for (const id of ["a", "b"]) {
  test(`pausing the recording on deck ${id} says the deck is free when its media had stopped before it`, async t => {
    const track = "stopped-media-" + id, freed = []
    const {engine} = await scratchBooth(t, track, 2, {deckFreed: e => freed.push(e.deck)})
    engine.stopAll()
    engine.loadDeck(id, {id: track, src: track}, {autoplay: true})
    const {el} = engine.decks[id]
    engine.decks[id].playDecoded(getDeckAudio(track), 2)
    el.pause()
    el.dispatchEvent(new Event("pause"))
    assert.equal(engine.snapshot()[id].playing, true, "the recording goes on")
    freed.length = 0
    engine.playPause(id)
    assert.equal(engine.snapshot()[id].playing, false)
    t.mock.timers.tick(1)
    assert.deepEqual(freed, [id], "the server believes the room is playing until it hears this")
  })
}

for (const id of ["a", "b"]) {
  test(`the recording on deck ${id} survives an error on its muted media, seeks and ends once`, async t => {
    const track = "media-backup-" + id, errors = [], voices = []
    const {engine, ends} = await scratchBooth(t, track, 2, {deckError: e => errors.push(e)})
    engine.stopAll()
    engine.loadDeck(id, {id: track, src: track}, {autoplay: true})
    const deck = engine.decks[id], media = deck.el
    const create = engine.ctx.createBufferSource.bind(engine.ctx)
    t.mock.method(engine.ctx, "createBufferSource", () => {
      const node = create()
      voices.push(node)
      return node
    })
    deck.playDecoded(getDeckAudio(track), 2)
    media.pause()
    media.duration = NaN
    media.readyState = 0
    assert.equal(waveformLabel(engine, id), "Tocando", "buffering backup")
    media.error = {code: 3}
    media.dispatchEvent(new Event("error"))
    assert.deepEqual(errors, [])
    assert.equal(waveformLabel(engine, id), "Tocando", "failed backup")
    assert.equal(engine.snapshot()[id].playing, true)
    assert.equal(engine.snapshot()[id].durMs, 8000)
    assert.equal(engine.loadDeck(id, {id: "other", src: "other"}), false)

    engine.cueTo(id, 4000)
    engine.ctx.currentTime += .5
    assert.ok(deck.platterTime() > 4.4 && deck.platterTime() <= 4.5)
    const eof = voices.at(-1).onended
    engine.ctx.currentTime += 4
    eof()
    assert.equal(media.currentTime, 8)
    assert.equal(waveformLabel(engine, id), "Fim")
    media.dispatchEvent(new Event("ended"))
    assert.deepEqual(ends.map(e => e.trackId), [track])
    assert.deepEqual(errors, [])
    media.error = null
    media.ready()
    assert.equal(engine.loadDeck(id, {id: "replacement", src: "replacement"}), true)
    eof() // a late callback from the former track cannot relabel its replacement
    assert.equal(waveformLabel(engine, id), "Pronto")
    assert.ok(engine.eject(id))
    assert.equal(waveformLabel(engine, id), "Vazio")
  })
}

for (const [id, atMs] of [["a", 0], ["b", 740]]) {
  test(`loading deck ${id} after a failed backup resets WebKit's next start position`, t => {
    const {engine} = booth(t)
    engine.stopAll()
    const d = engine.decks[id], media = d.el
    media.error = {code: 4}
    media.currentTime = 188.6
    t.mock.method(media, "load", () => {
      media.error = null
      media.readyState = 0
    })
    assert.ok(engine.loadDeck(id, {id: "replacement", src: "/replacement"}, {atMs}))
    media.ready()
    assert.equal(media.currentTime, atMs / 1000)
    assert.equal(d.audible(), false)
    assert.equal(waveformLabel(engine, id), "Pronto")
  })
}

test("the deck reports a real failure if it loses the recording as well as the media backup", async t => {
  const track = "both-paths-failed", errors = []
  const {engine, b} = await scratchBooth(t, track, 2, {deckError: e => errors.push(e)})
  engine.loadDeck("b", {id: track, src: track}, {autoplay: true})
  engine.decks.a.pause() // nothing else is left to give the room back to
  const deck = engine.decks.b
  deck.playDecoded(getDeckAudio(track), 1)
  b.error = {code: 3}
  b.pause()
  b.dispatchEvent(new Event("error"))
  assert.deepEqual(errors, [])
  t.mock.method(engine.ctx, "createBufferSource", () => { throw Error("device refused the next voice") })
  engine.cueTo("b", 3000)
  assert.equal(deck.entry, null)
  assert.equal(waveformLabel(engine, "b"), "Erro de áudio")
  assert.deepEqual(errors, [{trackId: track, deck: "b", wasPlaying: true}])
})

test("the DJ can pause and resume the recording when the backup has lost its metadata", async t => {
  const track = "paused-with-failed-backup", errors = []
  const {engine, b} = await scratchBooth(t, track, 2, {deckError: e => errors.push(e)})
  engine.loadDeck("b", {id: track, src: track}, {autoplay: true})
  const deck = engine.decks.b
  deck.playDecoded(getDeckAudio(track), 2)
  b.error = {code: 3}
  b.readyState = 0
  b.duration = NaN
  b.pause()
  b.dispatchEvent(new Event("error"))
  engine.ctx.currentTime += .25
  engine.playPause("b")
  assert.equal(deck.audible(), false)
  assert.equal(waveformLabel(engine, "b"), "Pronto")
  engine.playPause("b")
  engine.ctx.currentTime += .25
  assert.ok(Math.abs(deck.platterTime() - 2.5) < .001)
  assert.deepEqual(errors, [])
  assert.equal(waveformLabel(engine, "b"), "Tocando")
})

for (const loss of ["waiting", "error"]) {
  test(`a record whose stream dies mid-song goes on from its decoded copy: ${loss}`, async t => {
    const errors = []
    const {engine, a, hint, advances} = await scratchBooth(t, "one", 2, {deckError: e => errors.push(e)})
    const create = engine.ctx.createBufferSource.bind(engine.ctx)
    let voice
    t.mock.method(engine.ctx, "createBufferSource", () => (voice = create()))
    hint(null)
    const head = a.currentTime
    if (loss === "error") a.error = {code: 2}
    a.dispatchEvent(new Event(loss))
    assert.ok(voice, "the copy took over")
    assert.equal(engine.audibleDeck(), "a")
    assert.ok(Math.abs(engine.decks.a.positionMs() / 1000 - head) < 0.05, "from where it stopped")
    engine.ctx.currentTime += 1
    assert.ok(engine.decks.a.positionMs() / 1000 > head + 0.9, "and it moves")
    voice.onended()
    await Promise.resolve()
    assert.deepEqual(errors, [])
    assert.deepEqual(advances.map(e => e.toTrackId), ["two"], "AUTO still leaves it at its end")
  })
}

test("a record whose file fails before its first sound is refused, not left behind the fader", async t => {
  const errors = []
  const {engine, b, hint, a} = await scratchBooth(t, ["one", "two"], 2, {deckError: e => errors.push(e)})
  let refuse
  b.play = () => { b.paused = false; return new Promise((_, reject) => { refuse = reject }) }
  hint({type: "cut", from_ms: 48_000})
  a.at(48)
  assert.ok(refuse, "the entry is waiting for its first frame")
  b.error = {code: 2}
  b.dispatchEvent(new Event("error"))
  refuse(new Error("network"))
  await Promise.resolve()
  assert.deepEqual(errors, [{deck: "b", trackId: "two", wasPlaying: false}])
  assert.equal(engine.decks.b.audible(), false)
  assert.equal(engine.audibleDeck(), "a")
})

test("a record still loading takes the new address of its audio", t => {
  const {engine, b, hint} = booth(t)
  hint(null)
  b.readyState = 0
  const next = {track: {id: "two", src: "blob:two", duration_ms: 60_000}, transition: null}
  assert.equal(engine.armHint(next), "b")
  assert.equal(b.src, "blob:two")
  b.readyState = 3
  engine.armHint({...next, track: {...next.track, src: "/audio/two"}})
  assert.equal(b.src, "blob:two", "a record that is ready is not loaded again")
})

test("sequential AUTO still advances once at the end of a recording with a dead backup", async t => {
  const errors = []
  const {engine, a, hint, advances} = await scratchBooth(t, "one", 2, {deckError: e => errors.push(e)})
  const create = engine.ctx.createBufferSource.bind(engine.ctx)
  let voice
  t.mock.method(engine.ctx, "createBufferSource", () => (voice = create()))
  engine.decks.a.playDecoded(getDeckAudio("one"), 7)
  hint(null)
  a.pause()
  a.error = {code: 3}
  a.duration = NaN
  a.dispatchEvent(new Event("error"))
  assert.deepEqual(advances, [])
  engine.ctx.currentTime += 1
  voice.onended()
  await Promise.resolve()
  a.dispatchEvent(new Event("ended"))
  assert.deepEqual(errors, [])
  assert.deepEqual(advances.map(e => e.toTrackId), ["two"])
})

test("a record that ends with a dead backup still rests and hands over to the next", async t => {
  const {engine, a, hint, advances, tick} = await scratchBooth(t, "one", 2)
  const create = engine.ctx.createBufferSource.bind(engine.ctx)
  let voice
  t.mock.method(engine.ctx, "createBufferSource", () => (voice = create()))
  engine.decks.a.playDecoded(getDeckAudio("one"), 7)
  hint({type: "cut", finish_at_end: true, ending_gap_ms: 500, to_ms: 0})
  a.pause()
  a.error = {code: 2}
  a.duration = NaN
  a.dispatchEvent(new Event("error"))
  engine.ctx.currentTime += 1
  voice.onended()
  assert.deepEqual(advances, [], "the rest between records is kept")
  tick(600)
  await Promise.resolve()
  assert.deepEqual(advances.map(e => e.toTrackId), ["two"])
})

for (const id of ["a", "b"]) {
  test(`holding CUE on idle deck ${id} auditions its cached record through a failed media player`, async t => {
    const track = "idle-cue-" + id, other = id === "a" ? "b" : "a"
    const errors = [], {engine, advances} = await scratchBooth(t, track, 2, {deckError: e => errors.push(e)})
    engine.stopAll()
    engine.loadDeck(other, {id: "room", src: "room"}, {autoplay: true})
    engine.setCrossfader(other === "a" ? 0 : 1)
    engine.loadDeck(id, {id: track, src: track}, {atMs: 1250})
    engine.togglePfl(id)
    const target = engine.decks[id], media = target.el
    const nativePlays = media.plays
    media.readyState = 0
    engine.cueTo(id, 1250)
    media.error = {code: 3}
    media.dispatchEvent(new Event("error"))
    engine.cueButton(id, true)
    assert.equal(target.cueState, "preview")
    assert.equal(waveformLabel(engine, id), "Pré-escuta")
    assert.equal(target.seeking(), false)
    engine.ctx.currentTime += .5
    assert.ok(Math.abs(target.platterTime() - 1.75) < .001)
    assert.equal(engine.snapshot().activeDeck, other)
    assert.equal(engine.decks[other].audible(), true)
    assert.equal(media.plays, nativePlays)
    engine.cueButton(id, false)
    assert.equal(target.audible(), false)
    assert.equal(waveformLabel(engine, id), "Pronto")
    assert.equal(target.platterTime(), 1.25)

    engine.cueButton(id, true)
    engine.playPause(id)
    engine.cueButton(id, false)
    assert.equal(target.audible(), true)
    assert.equal(target.seeking(), false)
    engine.cueTo(id, 3250)
    engine.ctx.currentTime += .25
    const heard = target.platterTime()
    assert.ok(heard > 3.25 && heard <= 3.5)
    engine.ctx.currentTime += .25
    assert.ok(Math.abs(target.platterTime() - heard - .25) < .001)
    engine.stopAll()
    media.error = null
    assert.equal(engine.loadDeck(id, {id: "replacement", src: "replacement"}, {atMs: 400}), true)
    media.ready()
    engine.cueButton(id, true)
    assert.equal(media.currentTime, .4)
    assert.equal(media.paused, false)
    assert.equal(target.entry, null)
    engine.cueButton(id, false)
    assert.equal(media.paused, true)
    assert.deepEqual(errors, [{trackId: track, deck: id, wasPlaying: false}])
    assert.deepEqual(advances, [])
  })
}

test("CUE cannot start a preview on failed media without a playable recording", t => {
  const errors = [], {engine, b} = booth(t, {deckError: e => errors.push(e)})
  engine.loadDeck("b", {id: "missing-cue", src: "missing-cue"})
  b.error = {code: 4}
  b.readyState = 0
  b.dispatchEvent(new Event("error"))
  engine.cueButton("b", true)
  assert.notEqual(engine.decks.b.cueState, "preview")
  assert.equal(engine.decks.b.playPending, false)
  assert.equal(engine.decks.b.audible(), false)
  assert.equal(waveformLabel(engine, "b"), "Erro de áudio")
  engine.cueButton("b", false)
  assert.deepEqual(errors, [{trackId: "missing-cue", deck: "b", wasPlaying: false}])
})

test("a failed CUE voice can be released and retried on the same cached record", async t => {
  const id = "retry-idle-cue", errors = []
  const {engine, b} = await scratchBooth(t, id, 2, {deckError: e => errors.push(e)})
  engine.loadDeck("b", {id, src: id})
  b.error = {code: 3}
  b.readyState = 0
  b.dispatchEvent(new Event("error"))
  const create = t.mock.method(engine.ctx, "createBufferSource", () => { throw Error("voice refused") })
  engine.cueButton("b", true)
  assert.equal(engine.decks.b.playPending, false)
  assert.equal(engine.decks.b.audible(), false)
  engine.cueButton("b", false)
  create.mock.restore()
  engine.cueButton("b", true)
  assert.equal(engine.decks.b.audible(), true)
  assert.equal(engine.snapshot().activeDeck, "a")
  engine.cueButton("b", false)
  assert.deepEqual(errors, [{trackId: id, deck: "b", wasPlaying: false}])
})

test("a room over clears on unplug, pause and stop without returning on a stale device packet", async t => {
  const notices = [], taps = []
  class Tap extends AudioNodeStub {
    port = {postMessage() {}, close() {}}
    constructor(ctx, name, options) {
      super()
      if (options.processorOptions?.monitorPeak) taps.push(this)
    }
  }
  const previous = globalThis.AudioWorkletNode
  globalThis.AudioWorkletNode = Tap
  t.after(() => { if (previous) globalThis.AudioWorkletNode = previous; else delete globalThis.AudioWorkletNode })
  const {a, engine} = booth(t, {programPeak: peak => notices.push(peak)})
  engine.ctx.state = "running"
  a.dispatchEvent(new Event("playing"))
  await new Promise(resolve => setImmediate(resolve))
  const oldRoom = taps[0].port.onmessage
  const over = {data: {peakDbtp: 1.7}}
  oldRoom(over)
  engine.setRoomOutputAvailable(false)
  oldRoom(over)
  engine.setRoomOutputAvailable(true)
  await new Promise(resolve => setImmediate(resolve))
  taps[1].port.onmessage(over)
  engine.pauseAll()
  engine.playPause("a")
  a.dispatchEvent(new Event("playing"))
  await new Promise(resolve => setImmediate(resolve))
  taps[2].port.onmessage(over)
  engine.stopAll()
  assert.deepEqual(notices, [1.7, null, 1.7, null, 1.7, null])
})

test("a rehearsed bass exchange recalls both manual echoes only at the confirmed cue", async t => {
  const rig = booth(t), {engine, a, advances} = rig
  preparePassage(rig)
  const {pair, plan} = engine.passage()
  engine.setEchoSend("a", .4)
  engine.setEchoSend("b", .7)
  const mix = {out: engine.deckMix("a"), into: engine.deckMix("b")}
  assert.equal(mix.out.echo, .4)
  assert.equal(mix.into.echoDelay, engine.decks.b.delay.delayTime.value)
  assert.equal(engine.canMeasureBlend(pair, mix), false)
  assert.ok(engine.armPassage(pair, {...plan, mix}, "bass_swap").ok)
  engine.setEchoSend("a", .2)
  assert.ok(engine.confirmPassage().ok)
  assert.equal(engine.deckMix("a").echo, .2)
  assert.equal(mix.out.echo, .4)
  a.at(48)
  await Promise.resolve()
  assert.equal(advances.at(-1)?.type, "bass_swap")
  assert.equal(engine.deckMix("a").echo, .4)
  assert.equal(engine.deckMix("b").echo, .7)
  assert.equal(engine.decks.a.echoSend.gain.value, .4 * .9)
})

test("a trio's recorded ending owns the last beat and starts the next cue exactly once", async t => {
  const {engine, a, b, hint, advances} = booth(t)
  hint({type: "cut", from_ms: 57_000, to_ms: 7_500, finish_at_end: true})
  assert.equal(engine.firePointMs(), 60_000)
  for (const seconds of [57, 58.5, 59.99, 60]) a.at(seconds)
  assert.equal(b.plays, 0)
  a.end()
  await Promise.resolve()
  a.end()
  assert.equal(b.plays, 1)
  assert.equal(b.currentTime, 7.5)
  assert.equal(advances.length, 1)
})

test("AUTO starts the next phrase between media updates at the playing record's rate", async t => {
  const {engine, a, b, hint, advances, tick} = booth(t)
  hint({type: "cut", from_ms: 48_000, to_ms: 7500}, "two", "show")
  a.playbackRate = 1.25
  a.at(47.75)
  tick(200) // buffering kept the head at 47.75
  assert.equal(b.plays, 0)
  a.at(47.875)
  a.currentTime = 48 // playback continues without another timeupdate
  tick(100)
  await Promise.resolve()
  assert.deepEqual(advances.map(event => [event.origin, event.atMs]), [["window", 48_000]])
  assert.equal(advances[0].setId, "show")
  assert.equal(b.currentTime, 7.5)
  a.at(48.25)
  assert.equal(b.plays, 1)
})

test("the snapshot tells the booth when the next boundary is a breather", t => {
  const {engine, hint, breath} = booth(t)
  assert.equal(engine.snapshot().breatherNext, false)
  hint(breath)
  assert.equal(engine.snapshot().breatherNext, true)
  hint({type: "crossfade", from_ms: 50_000, to_ms: 0})
  assert.equal(engine.snapshot().breatherNext, false)
})

test("a machine with no audio output (0 channels) still mounts the booth", async t => {
  // A fresh module: the shared AudioContext of the other tests must not leak in.
  const {createEngine: freshEngine} = await import("../../assets/js/dj/engine.js?no-output")
  class Destination {
    maxChannelCount = 0
    channelCountMode = "max"
    channelInterpretation = "speakers"
    get channelCount() { return 2 }
    set channelCount(value) { throw new DOMException(`Channel count exceeds maximum limit (${value})`, "IndexSizeError") }
    connect() {}
    disconnect() {}
  }
  const previous = globalThis.window
  t.after(() => { globalThis.window = previous })
  globalThis.window = {AudioContext: class extends Context { destination = new Destination() }}
  globalThis.requestAnimationFrame ??= () => 1
  globalThis.cancelAnimationFrame ??= () => {}
  const engine = freshEngine({deckElA: new Media(), deckElB: new Media()})
  engine.destroy()
})

test("a natural ending leaves half a second after the real media end without an early fade", async t => {
  const {engine, a, b, hint, advances, tick} = booth(t)
  hint({type: "cut", from_ms: 56_000, finish_at_end: true, ending_gap_ms: 500, to_ms: 1250})
  a.at(59.99)
  assert.equal(b.plays, 0)
  assert.equal(engine.decks.a.dry.gain.value, 1)
  a.end()
  tick(499)
  assert.equal(b.plays, 0)
  tick(1)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  assert.equal(b.currentTime, 1.25)
  assert.equal(advances.length, 1)
})

test("the natural pause credits silence already recorded in both channels", async t => {
  const id = "right-channel-natural-ending"
  const {a, b, hint, tick} = booth(t, {}, id)
  const samples = Array.from({length: 2}, () => new Float32Array(60 * 8000))
  samples[1][samples[1].length - 1 - 2000] = 0.25 // 250 ms of quiet after the last right-channel note
  t.mock.method(globalThis, "fetch", async () => new Response(new ArrayBuffer(0)))
  await loadPeaks(id, id, {decodeAudioData: async () => ({
    length: samples[0].length, sampleRate: 8000, duration: 60, numberOfChannels: 2,
    getChannelData: ch => samples[ch]
  })})
  hint({type: "cut", finish_at_end: true, ending_gap_ms: 500})
  a.end()
  tick(249)
  assert.equal(b.plays, 0)
  tick(1)
  await Promise.resolve()
  assert.equal(b.plays, 1)
})

test("turning AUTO off during the natural rest releases the ended record without starting the next", t => {
  const {engine, a, b, hint, ends, tick} = booth(t)
  hint({type: "cut", finish_at_end: true, ending_gap_ms: 500})
  a.end()
  tick(200)
  engine.setAuto(false)
  tick(500)
  assert.equal(b.plays, 0)
  assert.equal(ends.length, 1)
})

async function paddedRecording(t, id, {duration = 60, channels = 2, lastSound = 30, release = .0002} = {}) {
  const rig = booth(t, {}, id)
  const rate = 8000
  const samples = Array.from({length: channels}, () => new Float32Array(duration * rate))
  samples[0].fill(.2, 0, 12 * rate)
  // A final syllable and its decay only on the last channel, after a long internal rest.
  samples[channels - 1].fill(.0004, (lastSound - 2) * rate, (lastSound - 1) * rate)
  samples[channels - 1].fill(release, (lastSound - 1) * rate, lastSound * rate)
  t.mock.method(globalThis, "fetch", async () => new Response(new ArrayBuffer(0)))
  await loadPeaks(id, id, {decodeAudioData: async () => ({
    length: samples[0].length, sampleRate: rate, duration, numberOfChannels: channels,
    getChannelData: ch => samples[ch]
  })})
  return rig
}

test("AUTO plays the right-channel coda and leaves half a second before skipping terminal padding", async t => {
  const id = "late-quiet-coda"
  const {engine, a, b, hint, advances} = await paddedRecording(t, id)
  hint({type: "cut", finish_at_end: true, ending_gap_ms: 500, to_ms: 1250}, "two", "set")
  a.at(20)
  a.at(29.9)
  a.at(30.499)
  assert.equal(b.plays, 0)
  a.at(30.5)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  assert.equal(b.currentTime, 1.25)
  assert.equal(engine.firePointMs(), null)
  assert.deepEqual(advances.map(({fromTrackId, atMs}) => [fromTrackId, atMs]), [[id, 30_500]])
})


test("an outgoing record routed only to CUE cannot cut the other deck on its silent tail", async t => {
  const {engine, a, b, hint} = await paddedRecording(t, "cue-only-padded-ending")
  hint({type: "cut", finish_at_end: true, ending_gap_ms: 500})
  engine.togglePfl("a")
  engine.setCrossfader(1)
  a.at(29)
  a.at(31)
  await Promise.resolve()
  assert.equal(b.plays, 0)
  assert.equal(engine.firePointMs(), 60_000)
})

test("terminal padding keeps a wall-clock breath at an edited rate and waits for the receiver", async t => {
  const {engine, a, b, hint, advances} = await paddedRecording(t, "rate-padded-record")
  hint({type: "cut", finish_at_end: true, ending_gap_ms: 500})
  a.playbackRate = 1.25
  assert.equal(engine.firePointMs(), 30_625)
  b.readyState = 1
  a.at(30.625)
  assert.equal(b.plays, 0)
  b.ready()
  a.at(37)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  a.end()
  assert.equal(advances.length, 1)
})

test("brief breaths, unmatched durations and unmeasured channels keep the physical ending", async t => {
  for (const [id, settings] of [
    ["recorded-breath", {lastSound: 59}],
    ["different-length", {duration: 59}],
    ["surround-coda", {channels: 3}]
  ]) {
    await t.test(id, async t => {
      const {engine, a, b, hint} = await paddedRecording(t, id, settings)
      hint({type: "cut", finish_at_end: true, ending_gap_ms: 500})
      assert.equal(engine.firePointMs(), 60_000)
      a.at(59.75)
      assert.equal(b.plays, 0)
    })
  }
})

test("a long silent suffix respects manual timing, a ringing echo and an explicit room breather", async t => {
  const {engine, a, b, hint, breath} = await paddedRecording(t, "protected-padding")
  hint({type: "cut", finish_at_end: true, ending_gap_ms: 500})
  engine.setAuto(false)
  a.at(32)
  assert.equal(b.plays, 0)
  engine.setAuto(true)
  engine.setEchoSend("a", .6)
  a.at(34)
  assert.equal(b.plays, 0)
  assert.equal(engine.firePointMs(), 60_000)
  hint(breath)
  assert.equal(engine.firePointMs(), 56_000)
  a.at(40)
  assert.equal(b.plays, 0)
  hint({type: "cut", from_ms: 49_000, to_ms: 500})
  assert.equal(engine.firePointMs(), 49_000)
  a.at(49)
  await Promise.resolve()
  assert.equal(b.plays, 1)
})

test("a sounding booth effect keeps its own ending on a padded record", async t => {
  const {engine, a, b, hint, tick} = await paddedRecording(t, "padded-live-effect")
  hint({type: "cut", finish_at_end: true, ending_gap_ms: 500})
  a.at(27)
  const armed = engine.oneClickFx("a", "plateia", {
    lyrics: [{ms: 28_000, voice_end_ms: 31_000, gap_ms: 2000, label: "Frase marcada"}]
  })
  assert.equal(armed.ok, true)
  const start = armed.spot.startMs
  a.at((start - 100) / 1000)
  tick(start - 27_100)
  assert.equal(engine.decks.a.fx.state("plateia"), "on")
  a.at(30.5)
  assert.equal(b.plays, 0)
})

test("the decoded deck clock reaches the padded cut even while its muted media head is parked", async t => {
  const {engine, a, b, hint, tick, advances} = await paddedRecording(t, "decoded-padded-clock")
  const clock = engine.ctx.currentTime
  t.after(() => { engine.ctx.currentTime = clock })
  engine.playPause("a")
  engine.cueTo("a", 28_000)
  engine.playPause("a")
  hint({type: "cut", finish_at_end: true, ending_gap_ms: 500})
  engine.ctx.currentTime = clock + 2
  tick(100)
  assert.equal(b.plays, 0)
  engine.ctx.currentTime += .5
  tick(100)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  assert.equal(advances[0].atMs, 30_500)
  assert.ok(a.currentTime < 30.5)
})

test("PLAY on a prepared deck starts at sample zero and keeps FX on the audio clock when media stalls", async t => {
  const id = "warm-start-clock"
  const {engine, b} = await scratchBooth(t, id, 2)
  const deck = engine.decks.b, start = engine.ctx.currentTime
  t.after(() => { engine.ctx.currentTime = start })
  engine.loadDeck("b", {id, src: id, bpm: 120})
  engine.playPause("b")
  b.currentTime = .4
  engine.ctx.currentTime = start + .125
  assert.equal(deck.positionMs(), 125)
  assert.equal(deck.mediaGain.gain.value, 0, "native backup cannot double the opening")
  engine.ctx.currentTime = start + .625
  assert.equal(deck.positionMs(), 625)
  engine.playPause("b")
  assert.equal(deck.audible(), false)
  assert.equal(deck.positionMs(), 625)
  engine.playPause("b")
  engine.ctx.currentTime = start + .875
  assert.equal(deck.positionMs(), 875)
})

test("PLAY on a prepared deck keeps native audio if the first sample source is refused", async t => {
  const id = "warm-start-fallback"
  const {engine, b} = await scratchBooth(t, id, 2)
  engine.loadDeck("b", {id, src: id, bpm: 120})
  t.mock.method(engine.ctx, "createBufferSource", () => { throw new Error("allocation refused") })
  engine.playPause("b")
  b.currentTime = .3
  assert.equal(engine.decks.b.positionMs(), 300)
  assert.equal(engine.decks.b.mediaGain.gain.value, 1)
  assert.equal(b.paused, false)
})

test("a prepared CUE at zero follows the same clock before release or a PLAY latch", async t => {
  const id = "warm-zero-preview"
  const {engine} = await scratchBooth(t, id, 2)
  const deck = engine.decks.b, start = engine.ctx.currentTime
  t.after(() => { engine.ctx.currentTime = start })
  engine.loadDeck("b", {id, src: id, bpm: 120})
  engine.cueButton("b", true)
  engine.ctx.currentTime += .25
  assert.equal(deck.positionMs(), 250)
  engine.cueButton("b", false)
  assert.equal(deck.positionMs(), 0)
  assert.equal(deck.audible(), false)
  engine.cueButton("b", true)
  engine.ctx.currentTime += .125
  engine.playPause("b")
  engine.cueButton("b", false)
  engine.ctx.currentTime += .125
  assert.equal(deck.positionMs(), 250)
  assert.equal(deck.audible(), true)
})

test("manual PLAY at zero does not wait for or start a waveform download", t => {
  const {engine, b} = booth(t)
  const request = t.mock.method(globalThis, "fetch", () => new Promise(() => {}))
  engine.loadDeck("b", {id: "no-wave-yet", src: "cold"})
  engine.playPause("b")
  assert.equal(b.paused, false)
  assert.equal(request.mock.callCount(), 0)
})

test("cancelling a crossfade parks the decoded receiver without a stalled paused seek", async t => {
  const id = "park-cancelled-receiver"
  const {engine, a, b, hint} = await scratchBooth(t, id, 2)
  const clock = engine.ctx.currentTime
  t.after(() => { engine.ctx.currentTime = clock })
  hint(null, id)
  assert.ok(engine.fireManual("crossfade").ok)
  await Promise.resolve()
  const deck = engine.decks.b
  assert.ok(deck.entry)
  engine.ctx.currentTime += 3.25
  const heard = deck.platterTime()
  let native = heard + 0.006
  // WebKit may finish a paused seek with HAVE_CURRENT_DATA and no canplay.
  Object.defineProperty(b, "currentTime", {
    get() { return native },
    set(value) { native = value; if (b.paused) b.readyState = 2 },
  })
  assert.ok(engine.cancelTransition().ok)
  assert.ok(!a.paused && b.paused)
  assert.equal(deck.platterTime(), heard)
  hint(null, id)
  assert.equal(engine.snapshot().hintReady, true)
  assert.ok(engine.fireManual("crossfade").ok)
  await Promise.resolve()
  assert.equal(b.paused, false)
})

const naturalPair = {type: "cut", to_ms: 0, finish_at_end: true, ending_gap_ms: 500, pair_rest: true}

async function silentOpening(id, seconds, level = .2, pickup = 0) {
  const samples = [new Float32Array(480000), new Float32Array(480000)]
  samples[1].fill(level, Math.round(seconds * 8000))
  samples[0][400] = pickup
  await loadPeaks(id, id, {decodeAudioData: async () => ({
    length: samples[0].length, sampleRate: 8000, duration: 60, numberOfChannels: 2,
    getChannelData: ch => samples[ch]
  })})
}

async function fadingEnd(t, id, reprise = false) {
  const rig = booth(t, {}, id)
  const rate = 8000, left = new Float32Array(60 * rate), right = left.slice()
  left.fill(.25, 0, 50 * rate)
  left.fill(.09, 50 * rate, 55 * rate)
  left.fill(.024, 55 * rate, 58 * rate)
  left.fill(.009, 58 * rate)
  if (reprise) right.fill(.22, 59 * rate, 59.1 * rate)
  t.mock.method(globalThis, "fetch", async () => new Response(new ArrayBuffer(0)))
  await loadPeaks(id, id, {decodeAudioData: async () => ({
    length: left.length, sampleRate: rate, duration: 60, numberOfChannels: 2,
    getChannelData: ch => ch ? right : left
  })})
  await silentOpening(id + "-in", .4)
  return rig
}

const gentlePair = {...naturalPair, from_ms: 60_000, blend_tail: true}

test("a sustained recorded fade brings the next track in from zero over the last five seconds", async t => {
  const {engine, hint, a, b, advances} = await fadingEnd(t, "dissolve")
  hint(gentlePair, "dissolve-in")
  assert.equal(engine.firePointMs(), 55_000)
  a.at(54.99)
  assert.equal(b.plays, 0)
  a.at(55)
  await Promise.resolve()
  assert.equal(a.paused, false)
  assert.equal(b.currentTime, 0)
  assert.equal(b.plays, 1)
  a.end()
  assert.deepEqual(advances.map(e => [e.type, e.atMs]), [["crossfade", 55_000]])
})

test("a final response on the other channel protects the ending", async t => {
  const {engine, hint} = await fadingEnd(t, "response", true)
  hint(gentlePair, "response-in")
  assert.equal(engine.firePointMs(), 60_000)
})

test("a quiet ending alone cannot override a protected phrase, a mark or a room pause", async t => {
  const {engine, hint, a, b} = await fadingEnd(t, "protected-fade")
  for (const decision of [naturalPair, {...gentlePair, from_ms: 59_000}, {...gentlePair, pair_rest: false}, {...gentlePair, to_ms: 350},
                          {...gentlePair, breather: true}]) {
    hint(decision, "protected-fade-in")
    assert.equal(engine.firePointMs(), 60_000)
  }
  hint(gentlePair, "protected-fade-in")
  assert.equal(engine.firePointMs(), 55_000)
  a.at(58)
  assert.equal(b.plays, 0)
  hint(gentlePair, "unmeasured-in")
  assert.equal(engine.firePointMs(), 60_000)
})

for (const [head, skip] of [[.38, .3], [.72, .64]]) {
  test(`an automatic end cut keeps 80 ms before the first sound of a ${head}s digital lead-in`, async t => {
    const {a, b, hint, tick, advances} = await paddedRecording(t, "release-" + head, {lastSound: 60, release: .2})
    await silentOpening("pickup-" + head, head)
    hint(naturalPair, "pickup-" + head)
    a.at(59.999)
    assert.equal(b.plays, 0)
    a.end()
    tick(500)
    await Promise.resolve()
    assert.equal(b.currentTime, skip)
    assert.equal(advances.length, 1)
  })
}

test("even a sub-threshold sample on the other channel prevents an automatic opening seek", async t => {
  const {a, b, hint, tick} = await paddedRecording(t, "tiny-release", {lastSound: 60, release: .2})
  await silentOpening("tiny-pickup", .72, .2, .000001)
  hint(naturalPair, "tiny-pickup")
  a.end()
  tick(500)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  assert.equal(b.currentTime, 0)
})

for (const [name, transition, head, rate, expected] of [
  ["marked zero", {...naturalPair, pair_rest: false}, .72, 1, 0],
  ["explicit cue", {...naturalPair, to_ms: 220}, .72, 1, .22],
  ["unusually long intro", naturalPair, 4, 1, 0],
  ["faster receiver", naturalPair, .72, 1.25, .62],
]) {
  test(`automatic digital preroll respects ${name}`, async t => {
    const {a, b, hint, tick} = await paddedRecording(t, "release-" + name, {lastSound: 60, release: .2})
    await silentOpening("opening-" + name, head)
    hint(transition, "opening-" + name)
    b.playbackRate = rate
    a.end()
    tick(500)
    await Promise.resolve()
    assert.equal(b.plays, 1)
    assert.equal(b.currentTime, expected)
  })
}

test("a natural pair counts both silent edges once without skipping the quiet pickup", async t => {
  const {a, b, hint, tick, advances} = await paddedRecording(t, "dry-release", {lastSound: 60, release: .2})
  await silentOpening("soft-pickup", .4, .0002)
  hint(naturalPair, "soft-pickup")
  a.end()
  tick(99)
  assert.equal(b.plays, 0)
  tick(1)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  assert.equal(b.currentTime, .32) // 80 ms of digital silence still precede the quiet pickup
  assert.equal(advances.length, 1)
})

test("changing the receiver during the rest cannot borrow the previous opening's silence", async t => {
  const {a, b, hint, tick} = await paddedRecording(t, "replace-release", {lastSound: 60, release: .2})
  await silentOpening("old-pickup", .4)
  hint(naturalPair, "old-pickup")
  a.end()
  tick(50)
  hint(naturalPair, "new-pickup")
  tick(449)
  assert.equal(b.plays, 0)
  tick(1)
  await Promise.resolve()
  assert.equal(b.plays, 1)
})

test("the pair can use verified terminal padding at room speed but never a marked entry", async t => {
  const {a, b, hint, engine} = await paddedRecording(t, "short-padding", {lastSound: 58.4})
  await silentOpening("short-pickup", .4)
  hint(naturalPair, "short-pickup")
  b.playbackRate = .8
  assert.equal(engine.firePointMs(), 58400)
  hint({...naturalPair, pair_rest: false}, "short-pickup")
  assert.equal(engine.firePointMs(), 60000)
  hint({...naturalPair, to_ms: 1000}, "short-pickup")
  assert.equal(engine.firePointMs(), 60000)
  a.at(58.5)
  assert.equal(b.plays, 0)
})

test("a DJ cue during a shortened rest wins and a later AUTO cancellation stays final", async t => {
  const {a, b, hint, engine, tick} = await paddedRecording(t, "hand-release", {lastSound: 60, release: .2})
  await silentOpening("hand-pickup", .4)
  hint(naturalPair, "hand-pickup")
  a.end()
  engine.cueTo("b", 750)
  tick(100)
  assert.equal(b.plays, 0)
  engine.setAuto(false)
  tick(500)
  assert.equal(b.plays, 0)
})

test("a short breath and sound in one channel never qualify as terminal padding", async t => {
  const {engine, hint, a, b} = await paddedRecording(t, "one-second-release", {lastSound: 59})
  await silentOpening("immediate-pickup", 0)
  hint(naturalPair, "immediate-pickup")
  assert.equal(engine.firePointMs(), 60000)
  a.at(59.9)
  assert.equal(b.plays, 0)
})
test("a reviewed opening is absolute, including a rejected lead-in and a seek back to zero", t => {
  const {engine} = booth(t)
  const track = {id: "with-head", src: "b", duration_ms: 60000, opening: {start_ms: 4200},
    markers: [{ms: 1000, type: "intro", source: "auto"}]}
  const deck = engine.decks.b
  engine.armHint({track, transition: null})
  assert.equal(deck.platterTime(), 4.2)
  assert.equal(deck.cueMs, 4200)
  engine.armHint({track, transition: {type: "cut", to_ms: 7300}})
  assert.equal(deck.platterTime(), 7.3)
  engine.cueTo("b", 0)
  engine.armHint({track, transition: {type: "cut", to_ms: 7900}})
  assert.equal(deck.platterTime(), 0)
  engine.loadDeck("b", {...track, id: "rejected", opening: {start_ms: 0}})
  assert.equal(deck.cueMs, 0)
})

test("manual opening survives looping, tempo sync, CUE and analysis on another version", t => {
  const {engine, b} = booth(t)
  const track = {id: "prepared", src: "b", bpm: 120, duration_ms: 60000, opening: {start_ms: 4200}}
  engine.loadDeck("b", track)
  engine.setRate("b", 1.02)
  engine.sync("b")
  engine.beatLoop("b", 4)
  assert.equal(engine.loopState("b").startMs, 4200)
  engine.playPause("b")
  assert.equal(b.currentTime, 4.2)
  b.currentTime = 4.9
  engine.updateShowMarkers(track.id, [{ms: 8000, type: "intro"}])
  assert.equal(b.currentTime, 4.9)
  engine.cueButton("b", true)
  engine.cueButton("b", false)
  assert.equal(engine.decks.b.platterTime(), 4.2)
})

test("switching records before canplay discards the previous opening", t => {
  const {engine, b} = booth(t)
  b.readyState = 0
  const track = {id: "early", src: "early", duration_ms: 60000, opening: {start_ms: 5100}}
  engine.loadDeck("b", track)
  engine.loadDeck("b", {...track, id: "late", src: "late", opening: {start_ms: 950}})
  engine.playPause("b")
  b.readyState = 4
  b.dispatchEvent(new Event("canplay"))
  assert.equal(b.currentTime, .95)
})

test("Auto re-arms a previously scrubbed recording when the set wraps in WebKit", async t => {
  const {engine, a, b, hint, tick} = booth(t)
  engine.cueTo("a", 460)
  hint({type: "cut", from_ms: 48_000, to_ms: 6200})
  assert.ok(engine.fireHint().ok)
  await Promise.resolve()
  tick(1000)
  const deck = engine.decks.a
  assert.equal(a.paused, true)
  // Pausing a decoded recording can strand the native backup at HAVE_CURRENT_DATA.
  deck.resumeFromRecording = true
  a.readyState = 2
  const before = deck.loadToken
  const next = {track: {id: "one", src: "one", duration_ms: 60000, opening: {start_ms: 3600}}}
  engine.armHint(next)
  assert.equal(deck.platterTime(), 3.6)
  assert.equal(deck.loadToken, before + 1)
  engine.armHint(next)
  assert.equal(deck.loadToken, before + 1)
  assert.equal(engine.snapshot().hintReady, false)
  a.ready()
  b.end()
  await Promise.resolve()
  assert.equal(a.currentTime, 3.6)
  assert.equal(a.paused, false)
})

for (const type of ["echo", "fade", "cut"]) {
  test(`the ${type} breather keeps the full pause after the last note instead of 30 seconds of padding`, async t => {
    const {engine, a, b, hint, tick, breath, advances} = await paddedRecording(t, "trio-padding-" + type)
    hint({...breath, type, gap_ms: 3000})
    assert.equal(engine.firePointMs(), 30_000)
    a.at(20) // long internal break before the soft, right-only ending
    a.at(29.999)
    assert.equal(a.paused, false)
    assert.equal(engine.snapshot().breather, null)
    a.at(30)
    assert.equal(a.paused, true)
    assert.equal(engine.snapshot().breather.remainingMs, 3000)
    tick(2999)
    assert.equal(b.plays, 0)
    tick(1)
    await Promise.resolve()
    assert.equal(b.currentTime, .5)
    assert.equal(b.plays, 1)
    a.end()
    assert.equal(advances.length, 1)
  })
}

test("AUTO counts a dry recording's quiet suffix inside the trio pause only after real EOF", async t => {
  const {engine, a, b, hint, tick, breath, advances} =
    await paddedRecording(t, "short-trio-suffix", {lastSound: 58})
  hint({...breath, type: "cut", gap_ms: 3000})
  a.at(56)
  assert.equal(a.paused, false)
  assert.equal(engine.snapshot().breather, null)
  tick(4000)
  a.end()
  assert.equal(engine.snapshot().breather.remainingMs, 1000)
  tick(999)
  assert.equal(b.plays, 0)
  tick(1)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  assert.equal(advances.length, 1)
})

test("short trio padding never discounts a fade or a mismatched file", async t => {
  for (const [type, duration] of [["fade", 60], ["cut", 59]]) {
    await t.test(type, async t => {
      const {engine, a, hint, tick, breath} =
        await paddedRecording(t, "full-pause-" + type, {lastSound: 58, duration})
      hint({...breath, type, gap_ms: 3000})
      a.at(56)
      tick(4000)
      a.end()
      assert.equal(engine.snapshot().breather.remainingMs, 3000)
    })
  }
})

test("a dry trio cut never waits twice when recorded silence already covers the pause", async t => {
  const {engine, a, b, hint, tick, breath, advances} =
    await paddedRecording(t, "covered-pause", {lastSound: 56.5})
  hint({...breath, type: "cut", gap_ms: 3000})
  a.at(56)
  tick(4000)
  assert.equal(b.plays, 0)
  a.end()
  tick(0)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  assert.equal(advances.length, 1)
})

test("a late timeupdate credits only the portion actually observed before EOF", async t => {
  const {engine, a, hint, tick, breath} = await paddedRecording(t, "late-tail", {lastSound: 58})
  hint({...breath, type: "cut", gap_ms: 3000})
  a.at(56)
  tick(250)
  a.end()
  assert.equal(engine.snapshot().breather.remainingMs, 2750)
})

test("a postponed padded breather waits for a ready receiver and STOP cancels the pause", async t => {
  const {engine, a, b, hint, tick, breath} = await paddedRecording(t, "trio-postpone")
  hint(breath)
  assert.equal(engine.postponeFire(1000), 31_000)
  a.at(30)
  b.readyState = 1
  a.at(31)
  assert.equal(a.paused, false)
  b.ready()
  a.at(38)
  assert.equal(engine.snapshot().breather.remainingMs, breath.gap_ms)
  engine.stopAll()
  tick(5000)
  assert.equal(b.plays, 0)
})

test("ordinary recorded rests and mismatched durations do not move a breather", async t => {
  for (const [id, settings] of [["short", {lastSound: 58}], ["stale", {duration: 59}]]) {
    await t.test(id, async t => {
      const {engine, hint, breath} = await paddedRecording(t, "trio-" + id, settings)
      hint(breath)
      assert.equal(engine.firePointMs(), 56_000)
    })
  }
})

test("late analysis fills only the missing tempo without restarting either deck", t => {
  const {engine, a, b} = booth(t)
  engine.loadDeck("b", {id: "request", src: "request"})
  const {a: live, b: waiting} = engine.decks
  const before = [live.loadToken, waiting.loadToken, a.currentTime, b.currentTime, a.paused, b.paused]
  engine.supplyTempo("other", 111)
  assert.equal(waiting.bpm, null)
  engine.supplyTempo("request", 0)
  assert.equal(waiting.bpm, null)
  engine.supplyTempo("request", 96)
  engine.supplyTempo("request", 118)
  engine.supplyTempo("one", 98)
  assert.equal(waiting.bpm, 96)
  assert.equal(waiting.showTrack.bpm, 96)
  assert.equal(live.bpm, 120)
  assert.deepEqual([live.loadToken, waiting.loadToken, a.currentTime, b.currentTime, a.paused, b.paused], before)
})

function reviewedEntry(t) {
  const boothState = booth(t)
  const {engine} = boothState
  engine.setAuto(false)
  const track = {id: "next", recording_id: "rec", src: "next", duration_ms: 60_000, bpm: 120,
    beats: [39000, 39500, 40010, 40500], markers: [{type: "cue", role: "chorus", source: "manual", ms: 40010}]}
  const hint = {track, transition: {type: "cut", to_ms: 1600}, deck: "b"}
  engine.armHint(hint)
  const choose = (ms = 40010, id = "rec") => cueChorus(engine, hint, id, ms)
  return {...boothState, track, choose}
}

test("a manual chorus pickup on the idle deck survives Corte and never fires it on selection", t => {
  const {engine, a, b, choose, advances} = reviewedEntry(t)
  a.at(19)
  assert.equal(choose().ms, 39500)
  assert.equal(engine.decks.b.positionMs(), 39500)
  assert.equal(advances.length, 0)
  assert.equal(a.currentTime, 19)
  assert.equal(b.paused, true)
  assert.equal(choose(null).ms, 1600)
  assert.equal(engine.decks.b.positionMs(), 1600)
  assert.equal(choose().ms, 39500)
  assert.equal(engine.fireManual("cut").ok, true)
  assert.equal(b.currentTime, 39.5)
})

test("a chorus selection cannot hijack the DJ's loop, a different recording or an automatic marker", t => {
  const {engine, track, choose} = reviewedEntry(t)
  assert.ok(choose(40010, "old").error)
  assert.ok(choose(40011).error)
  track.markers[0].source = "auto"
  assert.ok(choose().error)
  track.markers[0].source = "manual"
  engine.setAuto(true)
  assert.ok(choose().error)
  engine.setAuto(false)
  engine.beatLoop("b", 2)
  const before = engine.decks.b.platterTime()
  assert.ok(choose().error)
  assert.equal(engine.loopState("b").on, true)
  assert.equal(engine.decks.b.platterTime(), before)
})

test("chorus pickup preserves the singer's anticipation and refuses a missing beat or a breather", t => {
  const {engine, track, choose, breath} = reviewedEntry(t)
  track.markers[0].ms = 39900
  assert.equal(choose(39900).ms, 39390)
  const beats = track.beats
  track.beats = null
  assert.ok(choose(39900).error)
  track.beats = beats
  const hint = {track, transition: breath, deck: "b"}
  engine.armHint(hint)
  assert.ok(cueChorus(engine, hint, "rec", 39900).error)
})

test("a parked next hint retried every frame cannot revoke a brake between two playing decks", async t => {
  const {engine, a, hint, advances, tick} = await scratchBooth(t, "one")
  a.at(3)
  hint(null, "two")
  engine.playPause("b")
  const next = {track: {id: "three", src: "three", bpm: 120}, transition: null, source_track_id: "two"}
  assert.equal(engine.armHint(next), false)
  engine.setCrossfader(.15)
  assert.equal(engine.fireManual("brake").ok, true)
  assert.equal(engine.armHint(next), false)
  assert.equal(engine.armHint(next), false, "the next song is still waiting, not dropped")
  tick(1200)
  assert.deepEqual(advances.map(e => e.type), ["brake"])
  assert.equal(engine.armHint(next), "a")
})

test("a faded-out record frees its deck even when the muted backup reaches the end first", async t => {
  const freed = []
  const {engine, a, hint} = await scratchBooth(t, "one", 2, {deckFreed: e => freed.push(e.deck)})
  const create = engine.ctx.createBufferSource.bind(engine.ctx)
  let voice
  t.mock.method(engine.ctx, "createBufferSource", () => (voice = create()))
  engine.decks.a.playDecoded(getDeckAudio("one"), 7)
  const last = voice
  hint(null, "two")
  engine.playPause("b")
  engine.setCrossfader(1)
  a.end()
  a.dispatchEvent(new Event("pause"))
  assert.deepEqual(freed, [], "the recording still sounds")
  engine.ctx.currentTime += 1
  last.onended()
  assert.equal(engine.decks.a.audible(), false)
  assert.deepEqual(freed, ["a"])
})

for (const dead of [false, true]) {
  test(`grabbing a nudged recording and letting go resumes it, dead backup: ${dead}`, async t => {
    const id = "nudged-grab-" + dead
    const {engine} = await scratchBooth(t, id, 2)
    engine.stopAll()
    engine.loadDeck("a", {id, src: "music"}, {autoplay: true})
    const deck = engine.decks.a
    engine.setVinylMode("a", true)
    deck.playDecoded(getDeckAudio(id), 2, engine.deckMix("a"))
    if (dead) { deck.el.pause(); deck.el.error = {code: 3}; deck.el.dispatchEvent(new Event("error")) }
    engine.ctx.currentTime += .5
    engine.jogTurn("a", 8)
    assert.ok(deck.entry)
    engine.jogTouch("a", true)
    engine.jogTouch("a", false)
    assert.ok(deck.audible())
    assert.ok(deck.entry)
    assert.equal(deck.playbackRate, 1)
  })
}

test("a hot cue or loop wrap right after SYNC keeps the synced tempo", t => {
  const {engine, deck} = spinningDeck(t, "b", false)
  assert.ok(engine.sync("b"))
  engine.cueTo("b", 4000)
  engine.ctx.currentTime += .1
  assert.equal(deck.baseRate, .9375)
  assert.equal(deck.playbackRate, .9375)
})

test("a replacement parked on a verse enters from that verse at the natural end", async t => {
  const {a, b, engine, hint, tick} = booth(t)
  const planned = {type: "cut", from_ms: 60_000, to_ms: 500, finish_at_end: true, ending_gap_ms: 500}
  hint(planned)
  engine.loadDeck("b", {id: "verse", src: "verse", duration_ms: 60_000}, {atMs: 21_000})
  engine.armHint({track: {id: "verse", src: "verse"}, transition: {...planned, to_ms: null}})
  assert.equal(engine.decks.b.platterTime(), 21, "a reconnect sends the same hint again")
  a.end()
  tick(600)
  await Promise.resolve()
  assert.equal(b.plays, 1)
  assert.equal(b.currentTime, 21)
})

for (const wait of [0, 4000]) {
  test(`AUTO reports a boundary the DJ postponed by ${wait} ms`, async t => {
    const {engine, a, hint, advances} = booth(t)
    hint({type: "cut", from_ms: 48_000, to_ms: 0})
    if (wait) engine.postponeFire(wait)
    a.at(48 + wait / 1000)
    await Promise.resolve()
    assert.deepEqual(advances.map(e => e.postponed), [wait > 0])
  })
}
