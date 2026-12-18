// The engine's side of the one-click effects: what a pause, the pitch fader and a running
// transition do to them. The real engine on stub audio (the harness of dj_engine.test.mjs).
import assert from "node:assert/strict"
import test from "node:test"
import {mountFxBooth} from "../../assets/js/dj/fx_booth.js"
import {createEngine} from "../../assets/js/dj/engine.js"
import {FX_SETTINGS_KEY} from "../../assets/js/dj/fx_settings.js"

class Media extends EventTarget {
  paused = true
  ended = false
  readyState = 3
  currentTime = 0
  duration = 60
  playbackRate = 1
  load() { this.ended = false; this.currentTime = 0 }
  removeAttribute(name) { delete this[name] }
  play() { this.paused = false; this.ended = false; return Promise.resolve() }
  pause() { this.paused = true }
  at(seconds) { this.currentTime = seconds; this.dispatchEvent(new Event("timeupdate")) }
}

class Param {
  value = 1
  cancels = 0
  setValueAtTime(value) { this.value = value }
  linearRampToValueAtTime(value) { this.value = value }
  exponentialRampToValueAtTime(value) { this.value = value }
  setTargetAtTime(value) { this.value = value }
  cancelScheduledValues() { this.cancels++ }
}

class AudioNodeStub {
  constructor() {
    for (const name of ["gain", "frequency", "Q", "delayTime", "threshold", "ratio", "knee", "attack", "release"]) this[name] = new Param()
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
    return Object.assign(new AudioNodeStub(), {stream: {getTracks: () => []}})
  }
  createDynamicsCompressor() { return new AudioNodeStub() }
  createWaveShaper() { return new AudioNodeStub() }
  createGain() { return new AudioNodeStub() }
  createAnalyser() { return new AudioNodeStub() }
  createDelay() { return new AudioNodeStub() }
}

// Deck A plays "one" at 120 BPM; reports collects the engine's oneClickFx events.
function booth(t) {
  t.mock.timers.enable({apis: ["setTimeout", "setInterval", "Date"], now: 1000})
  t.mock.method(performance, "now", () => Date.now())
  globalThis.window = {AudioContext: Context}
  globalThis.requestAnimationFrame = () => 1
  globalThis.cancelAnimationFrame = () => {}
  const a = new Media(), b = new Media()
  const reports = []
  const engine = createEngine({deckElA: a, deckElB: b, callbacks: {oneClickFx: report => reports.push(report)}})
  t.after(() => engine.destroy())
  const track = id => ({id, src: id, duration_ms: 60_000, bpm: 120})
  engine.loadDeck("a", track("one"), {autoplay: true})
  return {a, b, engine, reports, track, tick: ms => t.mock.timers.tick(ms)}
}

test("L19: pausing the deck stops its effects instead of leaving them scheduled over a stopped record", t => {
  const {a, engine, reports} = booth(t)
  a.at(9)
  assert.equal(engine.oneClickFx("a", "radio", {}).ok, true)
  assert.equal(engine.decks.a.fx.state("radio"), "armed")
  engine.decks.a.pause()
  assert.equal(engine.decks.a.fx.state("radio"), "off")
  assert.deepEqual([reports.at(-1).state, reports.at(-1).reason], ["off", "reset"])
})

test("L19: the pitch fader re-times an armed effect and stops a sounding one, like a seek", t => {
  const {a, engine, reports, tick} = booth(t)
  a.at(9)
  engine.oneClickFx("a", "radio", {})
  const armed = reports.filter(r => r.state === "armed")
  assert.equal(armed.length, 1)
  engine.setRate("a", 1.04)
  assert.equal(engine.decks.a.fx.state("radio"), "armed", "still armed, on a timer that counts at the new rate")
  engine.setRate("a", 1.04)
  assert.equal(reports.filter(r => r.state === "off").length, 0, "the same fader value moves nothing")
  // Let it land, then move the fader while it sounds.
  a.at(9.45)
  tick(400)
  assert.equal(engine.decks.a.fx.state("radio"), "on")
  engine.setRate("a", 1)
  assert.equal(engine.decks.a.fx.state("radio"), "off")
  assert.deepEqual([reports.at(-1).state, reports.at(-1).reason], ["off", "moved"])
})

test("H4: the snapshot says a transition is running, and Rádio/Subida leave its filter ramps alone", async t => {
  const {a, engine, track, tick} = booth(t)
  engine.loadDeck("b", track("two"))
  a.at(20)
  assert.equal(engine.snapshot().transitioning, false)
  assert.equal(engine.fireManual("filter").ok, true)
  await Promise.resolve()
  assert.equal(engine.snapshot().transitioning, true)
  const hpf = engine.decks.a.hpf.frequency, lpf = engine.decks.a.lpf.frequency
  const before = [hpf.cancels, lpf.cancels]
  for (const kind of ["radio", "subida"]) {
    assert.deepEqual(engine.oneClickFx("a", kind, {}), {ok: false, reason: "transicao"})
    assert.deepEqual(engine.oneClickFx("b", kind, {}), {ok: false, reason: "transicao"})
  }
  assert.deepEqual([hpf.cancels, lpf.cancels], before, "the sweep the transition scheduled was not cancelled")
  tick(30_000) // the sweep ends and the outgoing deck stops
  assert.equal(engine.decks.a.audible(), false)
  assert.equal(engine.snapshot().transitioning, false)
  assert.equal(engine.oneClickFx("b", "radio", {}).ok, true, "the deck now on air takes the radio again")
})

test("H4: a cut stops being a transition when its overlap ends, even if the DJ plays the old deck again", async t => {
  const {a, engine, track, tick} = booth(t)
  engine.loadDeck("b", track("two"))
  a.at(20)
  assert.equal(engine.fireManual("cut").ok, true)
  await Promise.resolve()
  tick(2_000)
  assert.equal(engine.snapshot().transitioning, false)
  engine.playPause("a")
  assert.equal(engine.decks.a.audible(), true)
  assert.equal(engine.snapshot().transitioning, false, "bringing the retired deck back by hand is not a transition")
})

test("H4: a breather is a transition until the next record enters, and not after the old one is played again", async t => {
  const {a, b, engine, track, tick} = booth(t)
  engine.setAuto(true)
  engine.armHint({track: track("two"), transition: {type: "echo", breather: true, from_ms: 56_000, to_ms: 500, gap_ms: 2_500}})
  assert.equal(engine.snapshot().breatherNext, true)
  assert.equal(engine.snapshot().transitioning, false, "an armed hint is not a transition yet")
  a.at(56)
  await Promise.resolve()
  assert.equal(engine.snapshot().transitioning, true, "the record's last seconds belong to the breather")
  a.currentTime = a.duration
  a.paused = a.ended = true
  a.dispatchEvent(new Event("ended"))
  tick(1_000)
  assert.equal(engine.snapshot().transitioning, true, "so does the silence")
  tick(5_000)
  await Promise.resolve()
  assert.equal(b.paused, false, "the next record came in")
  assert.equal(engine.snapshot().transitioning, false)
  engine.playPause("a")
  assert.equal(engine.snapshot().transitioning, false, "the retired deck played by hand is not a transition")
})

test("Auto leaves the only playing deck alone behind the crossfader, then arms it on the floor", t => {
  const {a, engine, reports, tick} = booth(t)
  const song = {lyrics: [{ms: 16000, end_ms: 18500, label: "earlier verse"}], markers: [{type: "cue", source: "auto", role: "repeated_section", ms: 30_000, repeat_ms: 42_000}]}
  const auto = Object.assign(new EventTarget(), {setAttribute() {}, getAttribute() { return null }})
  const fx = mountFxBooth({engine, seeds: () => 1, track: d => d === "a" ? song : null, accents: {}, log() {},
    doc: {getElementById: id => id === "dj-fxauto" ? auto : null},
    storage: {getItem: key => key === FX_SETTINGS_KEY ? JSON.stringify({on: true}) : null}})
  t.after(() => fx.destroy())
  assert.equal(engine.togglePfl("a"), true)
  engine.setCrossfader(1)
  a.at(27)
  tick(400)
  assert.equal(a.paused, false, "the record is turning in the headphones")
  assert.deepEqual(reports, [], "nothing from the roteiro arms behind a closed crossfader")
  engine.setCrossfader(0)
  tick(400)
  assert.deepEqual(reports.map(({kind, state}) => [kind, state]), [["subida", "armed"]])
})

test("an Auto move armed on the floor goes back when the DJ closes the fader before it lands", t => {
  const {a, engine, reports, tick} = booth(t)
  a.at(27)
  const move = {id: "subida@30000", fromMs: 28_000, landMs: 30_000}
  assert.equal(engine.oneClickFx("a", "subida", {move}).state, "armed")
  engine.setCrossfader(1)
  a.at(27.95)
  tick(1_000)
  assert.deepEqual(reports.map(event => event.state), ["armed", "off"])
  engine.setCrossfader(0)
  engine.decks.a.seek(27)
  assert.equal(engine.oneClickFx("a", "subida", {move}).state, "armed")
})

test("the DJ can still audition a hand throw through PFL with the program fader closed", t => {
  const {a, engine, reports, tick} = booth(t)
  engine.togglePfl("a")
  engine.setCrossfader(1)
  a.at(9)
  assert.equal(engine.oneClickFx("a", "radio", {}).state, "armed")
  a.at(9.45)
  tick(400)
  assert.deepEqual(reports.map(event => event.state), ["armed", "on"])
})

test("a rehearsed bass swap still starts while Auto chops the dry: the chop is the effect's, and it lets go", t => {
  const {a, engine} = booth(t)
  a.at(9)
  const deck = engine.decks.a
  // The DJ's own mix leaves the dry open; a hole in it with no effect holding it is not neutral.
  const pair = {from: "a", to: "b"}
  const neutral = engine.canRecallBass(pair, null)
  assert.equal(neutral, true, "a fresh deck is clean")
  deck.dry.gain.value = 0
  assert.equal(engine.canRecallBass(pair, null), false, "a closed dry the DJ left is not a clean deck")
  assert.equal(engine.oneClickFx("a", "tremolo", {}).ok, true)
  assert.equal(deck.fx.holds("dry"), true)
  assert.equal(engine.canRecallBass(pair, null), neutral, "Tremolo's hole reads as open: the passage resets it as it starts")
  engine.decks.a.fx.reset()
  assert.equal(deck.fx.holds("dry"), false)
})

test("a beat loop takes over an armed Auto repeat and keeps the DJ's independent filter", t => {
  const {engine, a, tick, reports} = booth(t)
  const {fx} = engine.decks.a
  a.at(9)
  engine.oneClickFx("a", "radio", {})
  a.at(9.45)
  tick(400)
  assert.equal(fx.state("radio"), "on")
  const repeat = {move: {id: "repeat", fromMs: 10_000, landMs: 12_000, sliceBeats: 2}}
  assert.equal(engine.oneClickFx("a", "repete", repeat).state, "armed")
  engine.beatLoop("a", 1)
  assert.equal(fx.state("repete"), "off")
  assert.equal(fx.state("radio"), "on")
  assert.equal(reports.at(-1).moveId, repeat.move.id)
  assert.equal(reports.at(-1).reason, "hand")
  assert.deepEqual(engine.oneClickFx("a", "repete", repeat), {ok: false, reason: "ocupado"})
  engine.beatLoop("a", 1)
  assert.equal(engine.oneClickFx("a", "repete", repeat).state, "armed")
})

test("closing a hand loop restores direct sound immediately if Auto is repeating", t => {
  const {engine, a, tick} = booth(t)
  const deck = engine.decks.a
  a.at(9)
  engine.loopControl("a", "in")
  assert.equal(engine.oneClickFx("a", "repete", {move: {id: "repeat", fromMs: 10_000, landMs: 12_000, sliceBeats: 2}}).state, "armed")
  a.at(9.85)
  tick(850)
  assert.equal(deck.fx.state("repete"), "on")
  a.at(11.2)
  deck.dry.gain.value = 0
  engine.loopControl("a", "out")
  assert.equal(deck.fx.state("repete"), "off")
  assert.equal(deck.dry.gain.value, 1)
  assert.equal(deck.fx.rack().repete.ret.gain.value, 0)
  assert.equal(engine.loopState("a").on, true)
})

test("wrapping a manual beat loop preserves a running effect, a seek still stops it", t => {
  const {a, engine, tick} = booth(t)
  a.at(9)
  engine.oneClickFx("a", "radio", {})
  a.at(9.45)
  tick(440)
  const deck = engine.decks.a
  assert.equal(deck.fx.state("radio"), "on")
  engine.ctx.currentTime = 1
  a.at(9.6)
  engine.beatLoop("a", 1)
  a.at(10.12)
  tick(25)
  assert.ok(a.currentTime < 10)
  assert.equal(deck.fx.state("radio"), "on")
  deck.seek(12)
  assert.equal(deck.fx.state("radio"), "off")
})

for (const kind of ["subida", "jato", "phaser"]) {
  test(`a manual ${kind} pressed inside a one-beat loop lands once and keeps the selected length`, t => {
    const {a, engine, reports, tick} = booth(t)
    const deck = engine.decks.a
    a.at(9.13)
    engine.beatLoop("a", 1)
    const advance = ms => {
      for (let i = 0; i < ms; i += 10) {
        engine.ctx.currentTime += 0.01
        a.at(a.currentTime + 0.01)
        tick(10)
      }
    }
    advance(80)
    assert.ok(engine.oneClickFx("a", kind, {beats: 4}).ok)
    advance(1550)
    assert.ok(deck.loop.on)
    const starts = reports.filter(e => e.kind === kind && e.state === "on")
    assert.equal(starts.length, 1)
    assert.deepEqual([starts[0].startMs, starts[0].endMs], [9630, 11630])
    assert.equal(deck.fx.state(kind), "on")
    assert.equal(engine.oneClickFx("a", kind, {}).state, "off")
    advance(600)
    assert.equal(deck.fx.state(kind), "off")
    assert.equal(reports.at(-1).reason, "hand")
  })
}

test("a late pad press near the end of the record waits one pass and counts the loop's beats", t => {
  const {a, engine, reports, tick} = booth(t)
  a.at(59.43)
  engine.beatLoop("a", 1)
  a.at(59.87)
  const beatTimes = Array.from({length: 140}, (_, i) => i * 490)
  assert.ok(engine.oneClickFx("a", "jato", {beats: 4, beatTimes}).ok)
  for (let i = 0; i < 130; i++) {
    engine.ctx.currentTime += 0.01
    a.at(a.currentTime + 0.01)
    tick(10)
  }
  const starts = reports.filter(e => e.kind === "jato" && e.state === "on")
  assert.equal(starts.length, 1)
  assert.deepEqual([starts[0].startMs, starts[0].endMs, starts[0].beats], [59_930, 61_930, 4])
})

test("a resized pad keeps its pulse for Subida without pretending to be the original pad", t => {
  const {a, engine} = booth(t)
  a.at(9.13)
  engine.beatLoop("a", 4)
  engine.loopControl("a", "half")
  engine.loopControl("a", "half")
  assert.equal(engine.loopState("a").beats, null)
  const {spot} = engine.oneClickFx("a", "subida", {})
  assert.deepEqual([spot.startMs, spot.endMs], [9_630, 11_630])
})
