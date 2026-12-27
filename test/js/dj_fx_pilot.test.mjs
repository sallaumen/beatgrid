// Auto and the effects engine together: the REAL createOneClickFx under the REAL
// mountFxBooth, on a fake audio clock. A booth test whose engine answers "armed" to
// everything cannot see a move that never sounds, sounds elsewhere or sounds twice.
import assert from "node:assert/strict"
import test from "node:test"
import {audioClock} from "./fixtures/audio_clock.mjs"
import {gridPhase, mountFxBooth} from "../../assets/js/dj/fx_booth.js"
import {FX_SETTINGS_KEY, defaultFxSettings, profileId, readFxSettings, setEffect, setLevel, setMix, setProfile} from "../../assets/js/dj/fx_settings.js"
import {AUTO_LEVELS} from "../../assets/js/dj/fx_visuals.js"
import {createOneClickFx} from "../../assets/js/dj/one_click_fx.js"
import {planRoteiro} from "../../assets/js/dj/fx_roteiro.js"
import {mountPauta} from "../../assets/js/dj/pauta_view.js"
import {loadPeaks} from "../../assets/js/dj/waveform.js"
import {fakeDocument} from "./fixtures/fake_dom.mjs"
import {FX_GROUP, FX_NAMES} from "../../assets/js/dj/fx_traits.js"

class Param {
  value = 0
  events = []
  cancelScheduledValues(time) { this.events.push(["cancel", time]) }
  setValueAtTime(value, time) { this.events.push(["set", value, time]) }
  linearRampToValueAtTime(value, time) { this.events.push(["ramp", value, time]) }
  setTargetAtTime(value, time) { this.events.push(["target", value, time]) }
  exponentialRampToValueAtTime(value, time) { this.events.push(["exp", value, time]) }
}

class Node {
  constructor() { for (const name of ["gain", "frequency", "delayTime", "threshold", "ratio", "Q", "pan"]) this[name] = new Param() }
  connect() {}
  disconnect() {}
}

class El extends EventTarget {
  constructor(attrs = {}, children = []) {
    super()
    this.dataset = {}
    this.attrs = {...attrs}
    this.children = children
    this.textContent = ""
    this.offsetWidth = 1
    const props = {}
    this.style = {setProperty: (k, v) => { props[k] = v }, getPropertyValue: k => props[k]}
  }
  getAttribute(name) { return this.attrs[name] }
  setAttribute(name, value) { this.attrs[name] = value }
  click() { this.dispatchEvent(new Event("click")) }
  querySelectorAll(selector) {
    const key = selector.slice(1, -1)
    return this.children.filter(child => child.attrs[key] !== undefined)
  }
  querySelector(selector) { return this.querySelectorAll(selector)[0] || null }
}

const KINDS = ["eco", "salao", "radio", "plateia", "subida", "pingpong"]
const NAMES = {eco: "Eco voz", salao: "Salão", radio: "Rádio", plateia: "Plateia", subida: "Subida", pingpong: "Ping-pong"}

// Deck A plays on air at 120 BPM (a beat is 500 ms) unless told otherwise. The record
// and the audio clock move together in run(); seek() is the engine's Deck.seek.
// The voice-only Baixa by default: most of these tests are about Auto keeping its roteiro,
// and the remix levels' beds would crowd every timeline (they have their own tests below).
function world(t, {seed = 1, seeds = () => seed, lyrics = [], markers = [], bpm = 120, level = "baixa", durationMs = 240_000, auto = "on", compose = planRoteiro, record = undefined, sheet = null} = {}) {
  t.mock.timers.enable({apis: ["setTimeout", "setInterval"]})
  const ctx = {currentTime: 100, sampleRate: 8000, createGain: () => new Node(), createBiquadFilter: () => new Node(),
    createDelay: () => new Node(), createDynamicsCompressor: () => new Node(), createWaveShaper: () => new Node(), createConvolver: () => new Node(),
    createStereoPanner: () => new Node(), createBuffer: (c, length) => ({getChannelData: () => new Float32Array(length)})}
  const advance = audioClock(ctx)
  const deck = id => ({id, loadToken: 1, bpm, durationMs, playing: id === "a", position: 0, playbackRate: 1, controls: {filter: 0},
    hpf: new Node(), lpf: new Node(), toneTreble: new Node(), remixOutput: new Node(), analyser: new Node(), input: new Node(), voice: new Node(),
    dry: Object.assign(new Node(), {}),
    audible() { return this.playing }, positionMs() { return this.position }})
  const decks = {a: deck("a"), b: deck("b")}
  const snap = {activeDeck: "a", programDeck: "a", transitioning: false, breatherNext: false}
  const events = [], feed = []
  let fx
  for (const d of ["a", "b"]) {
    decks[d].fx = createOneClickFx(ctx, decks[d], (name, report) => {
      events.push({...report, at: decks[d].position})
      fx?.event(report)
    }, () => ({db: 0, peaks: []}), () => snap.transitioning, undefined, record)
  }
  const ids = {"dj-fxauto": new El()}
  for (const d of ["a", "b"]) {
    const buttons = KINDS.map(kind => {
      const button = new El({"data-throw": ""})
      button.dataset.throw = kind
      button.dataset.name = NAMES[kind]
      return (ids[`dj-throw-${d}-${kind}`] = button)
    })
    ids[`dj-throws-${d}`] = new El({}, buttons)
    ids[`dj-copilot-count-${d}`] = new El()
    ids[`dj-fxfeed-${d}`] = new El()
    ids[`dj-fxcaption-${d}`] = new El({}, [new El({"data-caption-voz": ""}), new El({"data-caption-banda": ""})])
  }
  const tracks = {a: {id: "t", lyrics, markers}, b: {id: "u", lyrics, markers}}
  const storage = new Map([[FX_SETTINGS_KEY, JSON.stringify({on: auto === "on", level})]])
  const changed = [], documentElement = new El()
  fx = mountFxBooth({compose, seeds, onProfileChange: next => changed.push(profileId(next)), engine: {decks, programDeck: () => snap.programDeck, snapshot: () => snap, oneClickFx: (d, kind, context) => decks[d].fx.fire(kind, context)},
    doc: {...sheet, documentElement, getElementById: id => ids[id] || sheet?.getElementById(id) || null}, track: d => tracks[d], accents: {a: "#1", b: "#2"},
    log: text => feed.push(text), storage: {getItem: k => storage.get(k) ?? null, setItem: (k, v) => storage.set(k, v)}})
  t.after(() => fx.destroy())
  const run = (toMs, step = 50) => {
    while (decks.a.position < toMs) {
      for (const d of ["a", "b"]) if (decks[d].playing) decks[d].position += step
      advance(step)
      t.mock.timers.tick(step)
    }
  }
  const seek = (ms, d = "a") => { decks[d].position = ms; decks[d].fx.moved() }
  const sounded = (d = "a") => events.filter(e => e.deck === d && e.state === "on")
  const said = pattern => feed.filter(text => pattern.test(text))
  const count = (d = "a") => ids[`dj-copilot-count-${d}`].textContent
  const pauta = (d = "a") => fx.pauta(d, decks[d].position).items
  // The bandeja's level control: any level, in one step, for both decks.
  const sense = name => fx.setSettings(setLevel(fx.settings(), name))
  const choose = id => fx.setSettings(setProfile(fx.settings(), id))
  return {fx, ctx, decks, snap, choose, changed, theme: documentElement.dataset, events, feed, ids, tracks, storage, run, seek, sounded, said, count, pauta, sense}
}

const line = (ms, endMs, gapMs, label) => ({ms, end_ms: endMs, voice_end_ms: endMs, gap_ms: gapMs, label})
// Script exact timing conflicts when testing the pilot independently of which
// arrangements the current musical policy happens to draw.
const block = (kind, fromMs, landMs) => ({kind, layer: "banda", group: FX_GROUP[kind],
  id: kind + "@" + landMs, fromMs, landMs, tailMs: landMs, label: null})

const three = () => [20_000, 40_000, 60_000].map((endMs, i) => line(endMs - 2_000, endMs, 1_500, `linha ${i}`))
// What Auto is expected to play is what the real planner planned: these tests are about
// Auto following its roteiro, whatever the roteiro's rules are (dj_fx_roteiro.test.mjs).
const roteiro = (lyrics, {level = "baixa", markers = [], durationMs = 240_000} = {}) =>
  planRoteiro({lines: lyrics, markers, bpm: 120, durationMs, level, seed: 1, gridPhaseMs: gridPhase({markers})})
const starts = moves => moves.map(move => [move.kind, move.fromMs])
// A load whose roteiro holds the scene a test needs: each load is its own remix, so the test
// reads the planner's own plans and takes the first seed where the scene happens.
//   scene(plan) -> what the test needs from that load, or null; plan(settings) is the roteiro the booth would lay
function loadWhere(lyrics, durationMs, scene) {
  for (let seed = 1; seed <= 400; seed++) {
    const found = scene(settings => planRoteiro({lines: lyrics, markers: [], bpm: 120, durationMs, seed, gridPhaseMs: 0, settings}))
    if (found) return {seed, ...found}
  }
  throw new Error("no load in 400 lays this scene: the roteiro's rules changed, pick other lyrics")
}
const ALTA = setLevel(defaultFxSettings(), "alta"), MEDIA = setLevel(defaultFxSettings(), "media")
const section = ms => ({type: "cue", source: "auto", role: "repeated_section", ms, repeat_ms: ms + 30_000})

test("pilot ticks leave a stable count untouched and repair a stale tooltip", t => {
  const w = world(t, {lyrics: three()})
  w.run(400)
  const label = w.ids["dj-copilot-count-a"]
  const writes = t.mock.method(label, "setAttribute")
  w.run(3000)
  assert.equal(writes.mock.callCount(), 0)

  label.attrs.title = "old count"
  w.run(4000)
  assert.equal(label.getAttribute("title"), "")
  assert.equal(writes.mock.callCount(), 1)
})

test("the first pilot tick after loading a record keeps the DJ's skip", t => {
  const w = world(t, {lyrics: three()}), [first] = roteiro(three())
  w.seek(15_000)
  w.run(15_400)
  assert.equal(w.fx.skip("a", first.id), true)
  assert.equal(w.pauta().find(item => item.id === first.id).state, "skipped")

  // Load the same song again: the move returns, and the DJ can take it out immediately.
  w.decks.a.loadToken++
  assert.notEqual(w.pauta().find(item => item.id === first.id).state, "skipped")
  assert.equal(w.fx.skip("a", first.id), true)
  const feed = w.ids["dj-fxfeed-a"], confirmation = "Salão saiu do roteiro · “linha 0”"
  assert.equal(feed.textContent, confirmation)
  w.run(15_850)
  assert.equal(feed.textContent, confirmation, "the delayed load notice leaves the DJ's confirmation readable")
  assert.equal(feed.getAttribute("title"), confirmation)
  assert.equal(w.said(/deck A · Auto do deck A: roteiro com/).length, 2, "both loads appear in the event log")
  assert.equal(w.pauta().find(item => item.id === first.id).state, "skipped")
  assert.equal(w.count(), `0 de ${roteiro(three()).length - 1}`)
  w.run(23_000)
  assert.deepEqual(w.sounded(), [], "the skipped move stays silent when the needle reaches it")
})

test("the wave removes and restores a skipped mark while the sounding throw stays lit", t => {
  const w = world(t, {lyrics: three()})
  w.run(20_250)
  const before = w.fx.wave("a")
  const [playing, next, last] = before.roteiro
  assert.equal(playing.lit, true)
  const id = roteiro(three())[1].id
  assert.equal(w.fx.skip("a", id), true)
  const after = w.fx.wave("a")
  assert.deepEqual(after.roteiro, [playing, last])
  assert.equal(after.suggestions, before.suggestions, "the rest is still available by hand")
  assert.equal(w.fx.wave("a").roteiro, after.roteiro, "the wave reuses unchanged marks")
  assert.equal(w.fx.skip("a", id), true)
  assert.deepEqual(w.fx.wave("a").roteiro, [playing, next, last])
})

test("the first pilot tick keeps the chosen sensitivity and the next record gets its own notice", t => {
  const w = world(t, {lyrics: three(), level: "media"})
  w.sense("baixa")
  const feed = w.ids["dj-fxfeed-a"], confirmation = feed.textContent, other = w.ids["dj-fxfeed-b"]
  assert.match(confirmation, /^Sensibilidade Baixa/)
  assert.match(other.textContent, /^Sensibilidade Baixa/, "the level is both decks': each one's feed says it")
  w.run(450)
  assert.equal(feed.textContent, confirmation)
  assert.match(other.textContent, /^Sensibilidade Baixa/)
  assert.equal(w.said(/deck B · Auto do deck B: roteiro com/).length, 1, "the delayed load notice still reaches the event log")

  w.decks.a.loadToken++
  w.tracks.a = {...w.tracks.a, id: "instrumental", lyrics: []}
  w.run(850)
  assert.match(feed.textContent, /Auto do deck A: faixa sem letra transcrita \(sensibilidade baixa\)$/)
})

test("H1: a pre-listen far into the record spends nothing — re-cued, the whole roteiro plays", t => {
  const w = world(t, {lyrics: three()}), plan = roteiro(three()), n = plan.length
  assert.ok(n >= 2, "a roteiro with several moves")
  w.seek(70_000)
  w.run(70_500) // the DJ hears the end of the record for a moment
  assert.equal(w.count(), "0 de 0", "nothing of the roteiro is ahead of the needle here")
  w.seek(0)
  w.run(500)
  assert.equal(w.count(), `0 de ${n}`, "back at the start, every move is ahead again")
  w.run(64_000)
  assert.deepEqual(w.sounded().map(e => [e.kind, e.startMs]), starts(plan))
  assert.equal(w.count(), `${n} de ${n}`)
})

test("H1: a deck the room does not hear is left alone, however long it plays", t => {
  const w = world(t, {lyrics: three()})
  w.snap.programDeck = w.snap.activeDeck = "b" // A plays in the headphones only
  w.run(30_000)
  assert.deepEqual(w.events, [])
  w.snap.programDeck = w.snap.activeDeck = "a"
  w.run(62_000)
  const ahead = roteiro(three()).filter(move => move.fromMs > 34_000)
  assert.ok(ahead.length > 0 && ahead.length < roteiro(three()).length)
  assert.deepEqual(w.sounded().map(e => [e.kind, e.startMs]), starts(ahead), "on air, it takes what is still ahead — what passed is gone")
})

test("H1: a move that sounded does not sound again when the DJ rewinds over it", t => {
  const w = world(t, {lyrics: three()})
  w.run(25_000)
  w.seek(10_000)
  w.run(25_000)
  assert.equal(w.sounded().length, 1)
  assert.equal(w.count(), `1 de ${roteiro(three()).length}`)
})

test("H2: Auto's Subida climbs into its planned section, not into the grid's next phrase", t => {
  // The beat ruler starts at the intro marker (250 ms): its 8-beat phrases turn at
  // 32 250 and 36 250. The section the roteiro marked starts at 34 000.
  const markers = [{type: "intro", ms: 250}, section(34_000)]
  const lyrics = [line(18000, 20000, 500, "earlier verse")]
  const w = world(t, {markers, lyrics, level: "media"})
  const plan = planRoteiro({markers, lines: lyrics, bpm: 120, durationMs: 240_000, level: "media", seed: 1, gridPhaseMs: 250})
  assert.deepEqual(plan.filter(m => m.kind === "subida").map(m => [m.id, m.fromMs, m.landMs]), [["subida@34000", 32_000, 34_000]])
  w.run(31_900)
  const [on] = w.sounded().filter(e => e.kind === "subida")
  assert.deepEqual([on.kind, on.startMs, on.endMs, on.moveId], ["subida", 32_000, 34_000, "subida@34000"])
  const {filter, dry} = w.decks.a.fx.rack().subida
  const [start, top] = filter.frequency.events.slice(-2)
  const [release, open] = dry.gain.events.slice(-2)
  const clockAt = ms => w.ctx.currentTime + (ms - w.decks.a.position) / 1000
  assert.deepEqual([start[0], top[0], release[1], open[1]], ["set", "exp", 0, 1])
  assert.ok(Math.abs(start[2] - clockAt(32_000)) < 1e-6, "the climb starts four beats before the section")
  assert.ok(Math.abs(top[2] - clockAt(34_000)) < 1e-6 && Math.abs(release[2] - top[2]) < 1e-6,
    "the DJ's filter takes the deck back on the section's first beat")
})

test("H3: a planned move that loses its whole window to a busy deck is said as skipped, and the count closes", t => {
  // The roteiro plans around its own tails; what it cannot plan for is the DJ's hand. A
  // sixteen-beat Rádio by hand covers the first move's arming window (below Alta one at a time).
  const w = world(t, {lyrics: three()}), plan = roteiro(three())
  w.run(15_000)
  assert.equal(w.decks.a.fx.fire("radio", {lyrics: three(), beats: 16}).ok, true)
  w.run(64_000)
  const mine = w.sounded().filter(e => e.moveId), skipped = w.said(/Auto pulou (Eco voz|Salão): ocupado, Rádio ainda soava · “linha 0”$/)
  assert.equal(skipped.length, 1, "said once, where the DJ is looking")
  assert.match(w.fx.inspect("a", 64000, plan[0].id).entries[0].status, /Não executado · ocupado, Rádio ainda soava/)
  assert.equal(w.fx.inspect("a", 64000, plan[1].id).entries[0].status, "Executado")
  assert.deepEqual(mine.map(e => [e.kind, e.startMs]), starts(plan.slice(1)), "everything else of the roteiro sounded")
  assert.equal(mine.length + skipped.length, plan.length, "planned = sounded + said: nothing dropped in silence")
  assert.equal(w.count(), `${mine.length} de ${mine.length}`, "what Auto let go left the count")
})

test("H4: while a transition runs Auto arms nothing on either deck, and takes up again after it", t => {
  const w = world(t, {lyrics: three()})
  w.decks.b.playing = true
  w.snap.transitioning = true
  w.run(25_000)
  assert.deepEqual(w.events, [], "the first move's whole window passed inside the transition")
  assert.deepEqual(w.said(/pulou/), [], "a move the transition covered is not a drop")
  w.snap.transitioning = false
  w.run(62_000)
  assert.deepEqual(w.sounded().map(e => [e.kind, e.startMs]), starts(roteiro(three()).filter(move => move.fromMs > 29_000)))
})

test("H4: Rádio and Subida never take a filter a transition is ramping; a throw still may", t => {
  const w = world(t, {lyrics: three(), auto: "off"})
  w.snap.transitioning = true
  w.run(15_000)
  for (const kind of ["radio", "subida"]) {
    w.ids[`dj-throw-a-${kind}`].click()
    assert.equal(w.decks.a.fx.state(kind), "off")
    assert.equal(w.ids[`dj-throw-a-${kind}`].dataset.state, "refused")
    assert.match(w.feed.at(-1), new RegExp(`${NAMES[kind]}: a transição está com o filtro deste deck$`))
  }
  assert.deepEqual([...w.decks.a.hpf.frequency.events, ...w.decks.a.lpf.frequency.events], [], "the transition's ramps stand")
  w.ids["dj-throw-a-eco"].click()
  assert.equal(w.decks.a.fx.state("eco"), "armed")
})

test("H4: a climb armed before the transition does not land on its filter", t => {
  const w = world(t, {markers: [section(34_000)], auto: "off"})
  w.run(29_000)
  w.ids["dj-throw-a-subida"].click()
  assert.equal(w.decks.a.fx.state("subida"), "armed")
  w.snap.transitioning = true
  w.run(36_500)
  assert.deepEqual(w.sounded(), [])
  assert.deepEqual(w.decks.a.hpf.frequency.events, [])
})

test("the next rest in the feed is long enough for the room and still has an attack to catch", t => {
  const lyrics = [line(8_000, 10_100, 2_000, "já foi"), line(38_000, 40_000, 1_490, "quase"),
    line(43_000, 45_000, null, "pausa sem medida"), line(48_000, 50_000, 1_500, "no limite")]
  const w = world(t, {lyrics, auto: "off"})
  const room = w.ids["dj-throw-a-salao"]

  for (const position of [10_000, 22_000]) {
    w.seek(position)
    room.click()
    assert.equal(w.decks.a.fx.state("salao"), "off")
    assert.match(w.feed.at(-1), /a próxima pausa que serve é em 0:50$/)
  }

  w.seek(49_900)
  room.click()
  assert.match(w.feed.at(-1), /nenhuma até o fim da faixa$/)

  w.seek(46_000)
  room.click()
  w.run(50_000)
  assert.deepEqual(w.sounded().map(e => [e.label, e.startMs]), [["no limite", 49_750]])
})

test("a room at a slow tempo needs a whole beat of rest", t => {
  const lyrics = [line(68_000, 70_000, 1_500, "menos de um tempo"), line(78_000, 80_000, 2_000, "um tempo")]
  const w = world(t, {lyrics, bpm: 30, auto: "off"})
  w.ids["dj-throw-a-salao"].click()
  assert.match(w.feed.at(-1), /nenhuma linha deixa 1 tempo de pausa nos próximos 32 tempos · a próxima pausa que serve é em 1:20$/)
})

test("H6: a jump ahead while armed keeps the throw on the line it was armed for, on the words it catches", t => {
  const lyrics = [line(18_000, 20_000, 1_500, "um"), line(28_000, 30_000, 1_500, "dois")]
  const w = world(t, {lyrics, auto: "off"})
  w.run(12_000)
  w.ids["dj-throw-a-eco"].click()
  w.seek(17_000) // five seconds ahead: "um" is still to come
  w.run(31_000)
  // Two beats of "um" (a hand's throw is short: half a bar at most), closed an eighth after the voice stops.
  assert.deepEqual(w.sounded().map(e => [e.label, e.startMs, e.endMs, e.plan.catchBeats, e.plan.delayMs]), [["um", 19_000, 20_062.5, 2, 1_000]])
})

test("H6: a scrub that does not pass the spot re-arms in silence; one past it says the new line", t => {
  const lyrics = [line(18_000, 20_000, 1_500, "um"), line(28_000, 30_000, 1_500, "dois")]
  const w = world(t, {lyrics, auto: "off"})
  w.run(12_000)
  w.ids["dj-throw-a-eco"].click()
  const armed = () => w.events.filter(e => e.state === "armed").map(e => e.label)
  w.seek(13_000)
  w.seek(12_500)
  assert.deepEqual(armed(), ["um"], "same spot: the booth heard it once")
  w.seek(21_000)
  assert.deepEqual(armed(), ["um", "dois"])
  assert.match(w.feed.at(-1), /Eco voz armado · “dois”$/)
})

test("M8: the breather's finale is in the pauta ahead of time, said in the feed, and its own when the regular plan is empty", t => {
  const lyrics = [line(18_000, 20_000, 1_500, "meio"), line(48_000, 50_000, null, "até a próxima")]
  const w = world(t, {lyrics, compose: () => [], durationMs: 60_000})
  w.snap.breatherNext = true
  w.run(42_000) // 16 beats before the last word
  const chip = w.pauta().find(item => item.id === "fim@1")
  assert.deepEqual([chip.name, chip.state, chip.hand, chip.label], ["Eco voz", "next", undefined, "até a próxima"])
  w.run(47_000)
  assert.deepEqual(w.said(/Respiro armou Eco voz · “até a próxima” · a voz do fim$/).length, 1)
  assert.equal(w.ids["dj-throw-a-eco"].dataset.origin, "auto")
  assert.equal(w.pauta().find(item => item.id === "fim@1").state, "armed")
  assert.deepEqual(w.pauta().filter(item => item.hand), [], "not a hand's throw")
  w.run(52_000)
  // A long catch: the whole bar the last line sings, given back a bar apart into the rest.
  assert.deepEqual(w.sounded().map(e => [e.kind, e.startMs, e.moveId, e.plan.catchBeats, e.plan.delayMs]), [["eco", 48_000, "fim@1", 4, 2_000]])
  assert.equal(w.count(), "0 de 0", "the finale is outside the regular plan")
})

test("M8: a move the roteiro has on the last line is the voice of the end — the finale adds nothing", t => {
  const lyrics = [line(18_000, 20_000, 1_500, "meio"), line(28_000, 30_000, 200, "sem pausa"), line(48_000, 50_000, null, "até a próxima")]
  const w = world(t, {lyrics, durationMs: 60_000})
  w.snap.breatherNext = true
  const plan = roteiro(lyrics, {durationMs: 60_000})
  assert.ok(plan.some(move => move.line === lyrics.at(-1)), "the roteiro has its own move on the last line")
  w.run(58_000)
  assert.deepEqual(w.sounded().map(e => e.moveId), plan.map(move => move.id))
  assert.deepEqual(w.said(/Respiro/), [])
  assert.equal(w.count(), `${plan.length} de ${plan.length}`)
})

test("M8: the DJ can take the finale out on its chip", t => {
  const lyrics = [line(48_000, 50_000, null, "até a próxima")]
  const w = world(t, {lyrics, compose: () => [], durationMs: 60_000})
  w.snap.breatherNext = true
  w.run(42_000)
  assert.equal(w.fx.skip("a", "fim@0"), true)
  w.run(52_000)
  assert.deepEqual(w.events, [])
})

test("M9: the sensitivity goes straight to the level asked, never through another: both decks replan, say it and it is stored", t => {
  const w = world(t, {lyrics: three(), level: "media"})
  assert.equal(w.fx.settings().level, "media")
  for (const name of ["alta", "baixa", "media"]) {
    w.sense(name)
    assert.equal(w.fx.settings().level, name)
    assert.equal(JSON.parse(w.storage.get(FX_SETTINGS_KEY)).level, name)
    for (const d of ["a", "b"]) {
      assert.match(w.ids[`dj-fxfeed-${d}`].textContent, new RegExp(`^Sensibilidade ${AUTO_LEVELS[name].label} · `))
      assert.equal(w.count(d), `0 de ${roteiro(three(), {level: name}).length}`, `deck ${d} counts over the ${name} roteiro`)
    }
  }
})

test("M9: lowering the sensitivity takes back a move Auto had armed that the new roteiro does not have", t => {
  // Take a band move unique to Alta's arrangement.
  const alta = roteiro(three(), {level: "alta"}), media = roteiro(three(), {level: "media"})
  const only = alta.find(move => move.layer === "banda" && !media.some(m => m.id === move.id) &&
    move.fromMs > 12_000)
  assert.ok(only, "Alta has a move Média does not")
  const w = world(t, {lyrics: three(), level: "alta"})
  const beat = 500, armedAt = only.layer === "banda" ? only.fromMs - 3 * beat : only.fromMs - 5 * beat
  w.run(armedAt)
  assert.equal(w.decks.a.fx.state(only.kind), "armed")
  w.sense("media")
  assert.equal(w.decks.a.fx.state(only.kind), "off")
  assert.match(w.count(), new RegExp(`^\\d+ de \\d+$`))
  w.run(only.landMs + 2_000)
  assert.deepEqual(w.sounded().filter(e => e.moveId === only.id), [], "the Alta-only move never sounds")
  w.sense("baixa")
  w.sense("alta")
  assert.equal(w.pauta().some(item => item.state === "skipped"), false, "Auto took it back, the DJ did not skip it")
})

test("lowering the overlap limit respects tails still playing from the old roteiro", t => {
  // Two moves of the Alta roteiro still sounding where the roteiro for two at once starts a third.
  // (The reverse echo needs decoded audio, which this world has none of.)
  const tails = [block("jato", 29000, 35500), block("phaser", 28500, 34500)]
  const third = block("tremolo", 31000, 35000)
  const w = world(t, {lyrics: [], level: "alta", durationMs: 60000, compose: () => [...tails, third]})
  const state = kind => w.decks.a.fx.state(kind), kinds = tails.map(m => m.kind)
  w.seek(25_000)
  w.run(Math.max(...tails.map(m => m.layer === "voz" ? m.landMs : m.fromMs)) + 350)
  assert.deepEqual([...kinds.map(state), state(third.kind)], ["on", "on", "armed"], "three at once at Alta: the third is already armed")
  w.decks.b.playing = true
  w.decks.b.position = w.decks.a.position
  w.fx.key("subida", true) // Shift+U: the DJ's own move on B.
  assert.equal(w.decks.b.fx.state("subida"), "armed")

  w.fx.setSettings(setMix(w.fx.settings(), "atOnce", 2))
  w.run(third.fromMs + 500)
  assert.deepEqual([...kinds.map(state), state(third.kind)], ["on", "on", "off"], `${kinds} keep sounding, ${third.kind} waits`)
  assert.equal(w.sounded().some(fx => fx.moveId === third.id), false)
  w.run(w.decks.b.position + 2_500)
  assert.notEqual(w.decks.b.fx.state("subida"), "armed", "the hand's move on the other deck went its own way")
  assert.ok(w.events.some(fx => fx.deck === "b" && fx.kind === "subida" && fx.state === "on"))
})

test("retuning an armed Repete replaces its slice even after the normal arm window", t => {
  const lyrics = [line(36_000, 39_000, 200, "vem dançar"), line(92_000, 94_000, 200, "pra gente rodar"),
    line(100_000, 103_000, 200, "vem dançar")]
  const compose = ({settings}) => [{...block("repete", 98000, 100000), sliceBeats: settings.effects.repete ? 2 : 1}]
  const w = world(t, {compose, lyrics, level: "alta", durationMs: 200000})
  w.seek(94_000)
  w.run(97_650)
  const initial = w.events.find(e => e.moveId === "repete@100000" && e.state === "armed")
  assert.equal(initial.plan.sliceMs, 500)

  w.fx.setSettings(setEffect(w.fx.settings(), "repete", {amount: "muito"}))
  w.run(98_250)
  const heard = w.sounded().filter(e => e.moveId === initial.moveId)
  assert.deepEqual(heard.map(e => [e.startMs, e.endMs, e.plan.sliceMs, e.plan.plays]), [[98_000, 100_000, 1000, 2]])
})

test("changing level replaces an armed throw when the same line calls for another effect", t => {
  const lyrics = three().map(line => ({...line, gap_ms: 1_000}))
  const w = world(t, {lyrics, level: "alta"})
  w.seek(35_500)
  w.run(36_500)
  assert.equal(w.decks.a.fx.state("dub"), "armed")
  w.sense("media") // the same word now calls for Eco.
  w.run(37_000)
  assert.equal(w.decks.a.fx.state("dub"), "off")
  assert.equal(w.decks.a.fx.state("eco"), "armed")
  const chip = w.pauta().find(move => move.id === "voz@1")
  assert.deepEqual([chip.kind, chip.state], ["eco", "armed"])
  w.run(41_000)
  assert.deepEqual(w.sounded().filter(fx => fx.moveId === "voz@1").map(fx => fx.kind), ["eco"])
})

test("changing level keeps both versions of the echo within the same vocal rest", t => {
  const lyrics = three().map(line => ({...line, gap_ms: 1_000}))
  const w = world(t, {lyrics, level: "media"})
  w.seek(35_500)
  w.run(36_500)
  const echoes = () => w.events.filter(fx => fx.state === "armed" && fx.moveId === "voz@1")
  const [before] = echoes()
  assert.equal(before.kind, "eco")
  w.sense("baixa") // Eco stays, its lush tail does not.
  w.run(37_000)
  assert.ok(echoes().every(fx => fx.plan.tailEndMs <= 41000), "both levels respect the same next entry")
  w.run(41_000)
  assert.equal(w.sounded().filter(fx => fx.moveId === "voz@1").length, 1)

})

// Alta and Média lay the same bed into the same downbeat, and Média's starts later: which bed,
// where and on which load is the planner's (each load is its own remix).
const sameDownbeat = () => [20_000, 40_000, 116_000].map((endMs, i) => line(endMs - 2_000, endMs, 1_000, `linha ${i}`))
function sharedBlock() {
  return loadWhere(sameDownbeat(), 240_000, plan => {
    const media = plan(MEDIA)
    for (const early of plan(ALTA)) {
      const late = media.find(move => move.id === early.id && move.layer === "banda" && move.fromMs > early.fromMs)
      if (late) return {id: early.id, kind: early.kind, earlyMs: early.fromMs, lateMs: late.fromMs, landMs: early.landMs}
    }
    return null
  })
}

test("changing level moves an armed band block to the new start before the same downbeat", t => {
  const {seed, id, kind, earlyMs, lateMs, landMs} = sharedBlock()
  const w = world(t, {seed, lyrics: sameDownbeat(), level: "alta"})
  w.seek(earlyMs - 2_500)
  w.run(earlyMs - 1_500)
  assert.equal(w.decks.a.fx.state(kind), "armed")
  w.sense("media")
  assert.equal(w.decks.a.fx.state(kind), "off")
  w.run(landMs + 500)
  const blocks = w.sounded().filter(fx => fx.moveId === id)
  assert.deepEqual(blocks.map(fx => [fx.startMs, fx.landMs]), [[lateMs, landMs]])
})

test("changing level keeps an unchanged armed throw and lets a sounding throw ring out", t => {
  const lyrics = three().map(line => ({...line, gap_ms: 1_000}))
  const w = world(t, {lyrics, level: "alta"})
  w.seek(15_500)
  w.run(16_500)
  assert.equal(w.decks.a.fx.state("pingpong"), "armed")
  w.sense("media") // Alta and Média plan the same Ping-pong.
  w.run(20_100)
  assert.deepEqual(w.events.filter(fx => fx.moveId === "voz@0").map(fx => fx.state), ["armed", "on"])
  w.sense("baixa") // the word has already sounded.
  const chip = w.pauta().find(move => move.id === "voz@0")
  assert.deepEqual([chip.kind, chip.name, chip.state], ["pingpong", "Ping-pong", "on"])
  const mark = w.fx.wave("a", 20_100).roteiro.find(move => move.lit && move.landMs === 20_000)
  assert.deepEqual([mark.kind, mark.name], ["pingpong", "Ping-pong"], "the wave names the sounding throw at its word")
  w.run(25_500) // the long catch repeats two beats apart: its tail is out at 25 s
  const played = w.events.filter(fx => fx.moveId === "voz@0")
  assert.deepEqual(played.map(fx => fx.kind), ["pingpong", "pingpong", "pingpong"])
  assert.equal(played.at(-1).reason, "done")
})

test("a ringing band block stays on the jog, pauta and wave after its anchor leaves the roteiro", t => {
  const bed = {id: "jato@16000", kind: "jato", group: FX_GROUP.jato, layer: "banda", fromMs: 8000, landMs: 16000, tailMs: 16000}
  const w = world(t, {level: "alta", compose: ({level}) => level === "alta" ? [bed] : []})
  w.run(10000)
  const [block] = w.sounded(), name = FX_NAMES[bed.kind]
  assert.deepEqual([block.kind, block.startMs, block.landMs], [bed.kind, 8_000, 16_000])

  w.sense("baixa") // The instrumental has an empty roteiro at Baixa.
  w.fx.paint("a", 10_000)
  const caption = w.ids["dj-fxcaption-a"].querySelector("[data-caption-banda]")
  assert.equal(caption.textContent, name)
  const view = w.fx.pauta("a", 10_000)
  assert.equal(view.total, 0)
  assert.equal(view.ahead, null)
  assert.equal(w.count(), "1 de 1", "the sounding block still counts on this load")
  const [chip] = view.items
  assert.equal(chip?.id, block.moveId)
  assert.deepEqual([chip.name, chip.state, chip.x0, chip.x1], [name, "on", -1 / 9, 7 / 9])
  assert.deepEqual(w.fx.wave("a").roteiro, [
    {kind: bed.kind, layer: "banda", name, fromMs: 8_000, landMs: 16_000, lit: true},
  ])

  const doc = fakeDocument(), band = doc.el({"data-lane": "banda"})
  const root = doc.add("pauta", {}, [band, doc.el({"data-pauta-empty": ""})])
  const pauta = mountPauta({root, fx: w.fx, d: "a"})
  t.after(() => pauta.destroy())
  pauta.paint(10_000)
  assert.equal(band.children[0].getAttribute("aria-haspopup"), "dialog")
  assert.equal(pauta.skipNext(), false)

  w.run(16_500)
  w.fx.paint("a", 16_500)
  assert.equal(w.ids["dj-fxcaption-a"].hidden, true)
  assert.deepEqual(w.pauta(), [])
  assert.deepEqual(w.fx.wave("a").roteiro, [])
  assert.deepEqual(w.sounded().map(fx => fx.moveId), [block.moveId])
})

test("a sounding block keeps its actual start when a new roteiro moves the same anchor", t => {
  const {seed, id, kind, earlyMs, landMs} = sharedBlock()
  const w = world(t, {seed, lyrics: sameDownbeat(), level: "alta"})
  w.seek(earlyMs - 2_500)
  w.run(earlyMs + 1_000)
  w.sense("media") // Média would start the same bed later.
  const chips = w.pauta().filter(move => move.id === id)
  assert.deepEqual(chips.map(({state, x0, x1}) => [state, x0, x1]), [["on", 0, (landMs - earlyMs) / 9_000]])
  const marks = w.fx.wave("a").roteiro.filter(move => move.kind === kind && move.landMs === landMs)
  assert.deepEqual(marks.map(({fromMs, lit}) => [fromMs, lit]), [[earlyMs, true]])
  w.run(landMs + 500)
  const played = w.fx.wave("a").roteiro.find(move => move.kind === kind && move.landMs === landMs)
  assert.deepEqual([played.fromMs, played.lit], [earlyMs, false], "the completed block keeps its original start")
})

test("M9: switching Auto off takes its armed move back too", t => {
  const w = world(t, {lyrics: three()})
  const [first] = roteiro(three())
  w.run(17_000)
  assert.equal(w.decks.a.fx.state(first.kind), "armed")
  w.ids["dj-fxauto"].click()
  assert.equal(w.decks.a.fx.state(first.kind), "off")
  w.run(25_000)
  assert.deepEqual(w.sounded(), [])
})

test("M12: a section marked mid-song reaches the roteiro without a reload", t => {
  const w = world(t, {level: "media", lyrics: [line(18000, 20000, 500, "early verse")]})
  w.run(10_000)
  const before = Number(w.count().split(" de ")[1])
  w.tracks.a.markers = [section(34_000)] // the booth swaps the array on "dj_markers"
  w.run(36_000)
  assert.deepEqual(w.sounded().filter(e => e.kind === "subida").map(e => [e.kind, e.endMs]), [["subida", 34_000]])
  assert.ok(Number(w.count().split(" de ")[1]) >= before, "the climb joins what Auto already had")
})

test("M13: Auto names the real reason a record has no roteiro", t => {
  const explained = (options, mutate) => {
    const w = world(t, options)
    mutate?.(w)
    w.ids["dj-fxauto"].click()
    w.ids["dj-fxauto"].click() // off and on again: said on switching on
    t.mock.timers.reset()
    return w.said(/^deck A · /).at(-1) // the switch is both decks': deck B answers after A
  }
  assert.match(explained({lyrics: three(), bpm: null}), /Auto do deck A: faixa sem BPM — marque o BPM na página da faixa$/)
  assert.match(explained({lyrics: [{ms: 20_000, end_ms: 22_000, label: "sem refino"}]}),
    /Auto do deck A: a letra desta faixa ainda não tem o fim da voz medido em nenhuma linha \(sensibilidade baixa\)$/)
  assert.match(explained({level: "baixa"}), /Auto do deck A: faixa sem letra transcrita \(sensibilidade baixa\)$/)
  // From Média up an instrumental is not empty: the beds still lay over it.
  assert.match(explained({level: "media"}), /Auto do deck A: faixa sem letra transcrita \(sensibilidade média\)$/)
  assert.match(explained({lyrics: [line(20_000, 22_000, 300, "sem pausa")]}),
    /Auto do deck A: nenhuma linha desta letra deixa 1 tempo de respiro \(sensibilidade baixa\)$/)
})

const voiceReturns = () => [4_500, 14_500, 24_500, 40_500, 56_500, 72_500, 88_500, 104_500, 120_500, 136_500].map((ms, i, all) =>
  line(ms, ms + 2_000, (all[i + 1] ?? 240_000) - ms - 2_000, `volta ${i}`))
test("retuning keeps the rare effects already spent on each load", t => {
  // Both Repetes over by 30 s, and the retuned roteiro puts its two somewhere else.
  const spent = [10000, 20000]
  const compose = ({settings}) => (settings.effects.repete?.amount ? [46000, 62000] : spent).map(at => block("repete", at, at + 4000))
  const w = world(t, {compose, lyrics: voiceReturns(), level: "alta"})
  const repetes = d => w.fx.wave(d).roteiro.filter(move => move.kind === "repete")
  w.fx.setSettings(setEffect(w.fx.settings(), "repete", {cap: 2}))
  w.run(30_000)
  const sounded = () => w.sounded().filter(fx => fx.kind === "repete").map(fx => fx.startMs)
  assert.deepEqual(sounded(), spent)
  w.fx.setSettings(setEffect(w.fx.settings(), "repete", {amount: "pouco"}))
  assert.equal(repetes("a").length, 0, "the new roteiro moved its two Repetes, but their slots already sounded")
  assert.equal(repetes("b").length, 2, "the other loaded deck still has its allowance")
  w.run(70_000)
  assert.deepEqual(sounded(), spent)
  w.decks.a.loadToken++
  assert.equal(repetes("a").length, 2, "a fresh load gets both Repetes")
})

test("retuning leaves the next move a remaining slot without charging it twice", t => {
  // One Repete over by 21 s, the other still far; the retuned roteiro has one between there and 66 s.
  const first = 10000, next = 46000
  const compose = ({settings}) => (settings.effects.repete?.amount ? [next, 90000] : [first, 106000]).map(at => block("repete", at, at + 4000))
  const w = world(t, {compose, lyrics: voiceReturns(), level: "alta"})
  const tune = patch => w.fx.setSettings(setEffect(w.fx.settings(), "repete", patch))
  tune({cap: 2})
  w.run(21_000)
  tune({amount: "pouco"})
  assert.deepEqual(w.fx.wave("a").roteiro.filter(move => move.kind === "repete").map(move => move.fromMs), [next])
  w.run(70_000)
  assert.deepEqual(w.sounded().filter(fx => fx.kind === "repete").map(fx => fx.startMs), [first, next])
})

function retuneRepetes(t, before, after, at) {
  const compose = ({settings}) => (settings.effects.repete?.amount ? after : before).map(ms => block("repete", ms, ms + 4000))
  const w = world(t, {compose, lyrics: voiceReturns(), level: "alta"})
  w.fx.setSettings(setEffect(w.fx.settings(), "repete", {cap: 2}))
  w.run(at)
  w.fx.setSettings(setEffect(w.fx.settings(), "repete", {amount: "pouco"}))
  return w
}

test("a block too late to arm cannot take the last slot from a future block on retuning", t => {
  const w = retuneRepetes(t, [10000, 106000], [20000, 46000], 21000)
  w.run(54000)
  assert.deepEqual(w.sounded().map(fx => fx.startMs), [10000, 46000])
})

test("a matching block already armed keeps its last slot even after its arm window closes", t => {
  const w = retuneRepetes(t, [10000, 46000], [46000, 90000], 45800)
  assert.equal(w.decks.a.fx.state("repete"), "armed")
  w.run(96000)
  assert.deepEqual(w.sounded().map(fx => fx.startMs), [10000, 46000])
})

test("a missed block with a spare slot stays available after a rewind and reactivation", t => {
  const w = retuneRepetes(t, [10000, 106000], [20000], 21000)
  w.ids["dj-fxauto"].click()
  w.seek(16000)
  w.ids["dj-fxauto"].click()
  w.run(28000)
  assert.deepEqual(w.sounded().map(fx => fx.startMs), [10000, 20000])
})

test("a moved pickup at an armed anchor cannot hold the last slot past its new deadline", t => {
  const compose = ({settings}) => settings.effects.repete?.amount
    ? [block("repete", 42000, 50000), block("repete", 90000, 94000)]
    : [block("repete", 10000, 14000), block("repete", 46000, 50000)]
  const w = world(t, {compose, lyrics: voiceReturns(), level: "alta"})
  w.run(45800)
  assert.equal(w.decks.a.fx.state("repete"), "armed")
  w.fx.setSettings(setEffect(w.fx.settings(), "repete", {amount: "pouco"}))
  w.run(96000)
  assert.deepEqual(w.sounded().map(fx => fx.startMs), [10000, 90000])
})

test("lowering the whole-track limit accounts for sounds outside the new roteiro", t => {
  const lyrics = Array.from({length: 10}, (_, i) => line(16_000 + i * 12_000, 18_000 + i * 12_000, 2_000, `verso ${i}`))
  const w = world(t, {level: "alta", lyrics})
  w.run(110_000)
  const played = w.sounded().map(fx => fx.moveId)
  assert.ok(played.length > 4)
  w.fx.setSettings(setMix(w.fx.settings(), "budget", 4))
  assert.equal(w.fx.pauta("a", 110_000).ahead, null)
  assert.equal(w.fx.wave("b").roteiro.length, 4)
  w.run(140_000)
  assert.deepEqual(w.sounded().map(fx => fx.moveId), played)
})

test("a pending profile cannot relabel a played reply on the wave or the pauta after a rewind", t => {
  const lyrics = three().map(line => ({...line, gap_ms: 1000}))
  const w = world(t, {lyrics, level: "alta", markers: [{type: "cue", ms: 32000}]})
  w.seek(15500)
  w.run(20100)
  const [heard] = w.sounded()
  assert.equal(heard.kind, "pingpong")
  const different = setEffect(setProfile(w.fx.settings(), "pulse"), "pingpong", {on: false})
  w.fx.setSettings(different)
  assert.equal(profileId(w.fx.pending()), "pulse")
  w.run(33500)
  assert.deepEqual(w.changed, ["pulse"])
  w.seek(15500)
  const atWord = deck => w.fx.wave(deck).roteiro.find(move => move.landMs === heard.landMs)
  assert.equal(atWord("b").kind, "eco", "the other deck can still play the new profile's choice")
  const [entry] = w.fx.inspect("a", heard.landMs, heard.moveId).entries
  const chip = w.pauta().find(move => move.id === heard.moveId)
  assert.deepEqual([entry.status, entry.kind], ["Executado", heard.kind])
  assert.deepEqual([chip.state, chip.kind, atWord("a").kind], ["past", heard.kind, heard.kind])
  w.run(22500)
  assert.equal(w.sounded().filter(fx => fx.moveId === heard.moveId).length, 1)
  w.decks.a.loadToken++
  assert.equal(atWord("a").kind, "eco", "a fresh load has no played reply")
})

test("changing profiles keeps the load history and counts only the new remaining moves", t => {
  const w = world(t, {lyrics: three()})
  w.run(32_000)
  assert.deepEqual(w.sounded().map(move => move.kind), ["salao"])
  assert.equal(w.count(), "1 de 3")

  w.snap.programDeck = null
  w.decks.a.playing = false
  w.choose("roots")
  assert.deepEqual(w.fx.wave("a").roteiro.map(move => move.kind), ["eco"])
  assert.equal(w.count(), "1 de 2", "one Salão already played and one Eco remains")
  assert.equal(w.count("b"), "0 de 1", "the other deck has its own history")
  w.decks.a.loadToken++
  w.decks.a.playing = true
  w.seek(0)
  w.run(500)
  assert.equal(w.count(), "0 de 1", "a new load clears that history")
})

test("M14: the count never shows more sounded than planned, whatever the level does", t => {
  const lyrics = Array.from({length: 6}, (_, i) => line(20_000 + i * 8_000, 22_000 + i * 8_000, 600, `linha ${i}`))
  const w = world(t, {lyrics, level: "alta"})
  w.run(50_000)
  const [used, total] = w.count().split(" de ").map(Number)
  assert.ok(used >= 3 && used <= total, w.count())
  w.sense("media") // none of these short rests is in its roteiro
  const [after, of] = w.count().split(" de ").map(Number)
  assert.ok(after <= of, `${w.count()} after lowering`)
})

test("M14: a move the DJ cancels while armed leaves the count and shows as taken out", t => {
  const w = world(t, {lyrics: three()}), plan = roteiro(three()), [first] = plan
  w.run(17_000)
  assert.equal(w.count(), `0 de ${plan.length}`)
  w.ids[`dj-throw-a-${first.kind}`].click() // the DJ's hand on Auto's armed throw
  assert.equal(w.count(), `0 de ${plan.length - 1}`)
  assert.equal(w.pauta().find(item => item.id === first.id).state, "skipped")
  w.run(25_000)
  assert.deepEqual(w.sounded(), [], "Auto does not arm it again behind the DJ's back")
})

test("M18: Auto's own moves are matched by id — the Rádio is never a hand's chip, at any tempo", t => {
  for (const bpm of [85, 120]) {
    const lyrics = [line(20_000, 22_000, 400, "entra a voz"), line(23_000, 25_000, 400, "segue")]
    const w = world(t, {lyrics, level: "alta", bpm})
    w.run(17_000)
    const radio = w.events.find(e => e.kind === "radio" && e.state === "on")
    assert.deepEqual([radio.moveId, radio.endMs], ["radio@20000", 20_000], `at ${bpm} BPM it opens on the voice`)
    assert.deepEqual(w.pauta().filter(item => item.kind === "radio").map(item => [item.id, item.state, item.hand]),
      [["radio@20000", "on", undefined]], `one chip at ${bpm} BPM, and it is the roteiro's`)
    assert.equal(w.ids["dj-throw-a-radio"].dataset.origin, "auto")
    t.mock.timers.reset()
  }
})

test("M18: a manual Salão lands on its first return after the room pre-delay", t => {
  const w = world(t, {lyrics: [line(18_000, 20_000, 3_000, "palavra")], auto: "off"})
  w.run(17_000)
  w.ids["dj-throw-a-salao"].click() // a four-beat block: it would end at 21 750
  const [chip] = w.pauta()
  const expected = (19_750 + 125 - (17_000 - 1_000)) / 9_000
  assert.deepEqual([chip.id, chip.hand], ["mao:salao", true])
  assert.ok(Math.abs(chip.x1 - expected) < 1e-9 && chip.x0 === chip.x1, `x ${chip.x1}, expected ${expected}`)
})

test("L21: the radio never opens a low-pass the DJ had closed further than its own band", t => {
  const w = world(t, {lyrics: [line(20_000, 22_000, 400, "voz")], auto: "off"})
  w.decks.a.controls.filter = -0.8 // the knob deep into the low-pass
  w.run(15_000)
  w.ids["dj-throw-a-radio"].click()
  w.run(16_000)
  const lpf = w.decks.a.lpf.frequency.events.filter(e => e[0] !== "cancel")
  const closed = lpf.at(-1)[1] // where the sweep returns: the DJ's own cutoff
  assert.ok(closed < 2_800, `the DJ's low-pass sits at ${closed} Hz`)
  assert.ok(lpf.every(e => e[1] <= closed), `no step above it: ${JSON.stringify(lpf.map(e => e[1]))}`)
})

test("L24: no feed or refusal timer outlives the booth", t => {
  const w = world(t, {auto: "off"})
  w.decks.a.playing = false
  w.ids["dj-throw-a-eco"].click() // refused: a stopped deck
  assert.equal(w.ids["dj-throw-a-eco"].dataset.state, "refused")
  assert.equal(w.ids["dj-fxfeed-a"].dataset.show, "true")
  w.fx.destroy()
  t.mock.timers.tick(10_000)
  assert.equal(w.ids["dj-throw-a-eco"].dataset.state, "refused", "the flash timer was cleared")
  assert.equal(w.ids["dj-fxfeed-a"].dataset.show, "true", "the fade timer was cleared")
})

test("the wave highlights only the armed move on a long remix", t => {
  const durationMs = 480_000, level = "alta"
  const plan = Array.from({length: 72}, (_, i) => block("jato", 8000 + i * 5000, 12000 + i * 5000))
  const w = world(t, {level, durationMs, compose: () => plan})
  const wave = () => w.fx.wave("a", 0).roteiro
  const lit = () => wave().flatMap((move, index) => move.lit ? [index] : [])
  assert.ok(plan.length > 64)
  for (const index of [0, 32, 64]) {
    const move = plan[index]
    const report = {deck: "a", kind: move.kind, moveId: move.id, startMs: move.fromMs, endMs: move.landMs,
      plan: {beatMs: 500, repeats: [], tailEndMs: move.tailMs}}
    w.fx.event({...report, state: "armed"})
    assert.deepEqual(lit(), [index], `only move ${index} is armed`)
    const armed = wave()
    w.fx.event({...report, state: "on"})
    assert.equal(wave(), armed, "the same move stays lit as it starts to sound")
    w.fx.event({...report, state: "off", reason: "done"})
    assert.deepEqual(lit(), [])
  }
})

test("L24: the wave gets the same roteiro array until something in it changes", t => {
  const w = world(t, {lyrics: three()})
  w.run(1_000)
  const first = w.fx.wave("a", 1_000).roteiro
  assert.equal(w.fx.wave("a", 1_050).roteiro, first)
  w.run(17_000) // the first move is armed now
  const lit = w.fx.wave("a", 17_000).roteiro
  assert.notEqual(lit, first)
  assert.deepEqual(lit.map(move => move.lit), roteiro(three()).map((_, i) => i === 0))
})

for (const plays of [2, 4]) {
  test(`a ${plays}× roll closes on the downbeat of a drifting bar`, t => {
    const beats = Array.from({length: 401}, (_, i) => i * 500 + (i >= 200 ? 48 : 0))
    const landing = beats[200]
    const lyrics = [line(36_000, 39_000, 200, "silver turn"), line(96_000, 97_900, 200, "short pickup"),
      line(landing, landing + 3000, 200, "silver turn")]
    const settings = setEffect(ALTA, "repete", {amount: "muito"})
    let scene
    for (let seed = 1; seed <= 100 && !scene; seed++) {
      const move = planRoteiro({lines: lyrics, bpm: 120, durationMs: 200_000, beats, settings, seed})
        .find(m => m.kind === "repete" && m.landMs === landing && m.sliceBeats === 4 / plays)
      if (move) scene = {move, seed}
    }
    assert.ok(scene, "an instrumental bar leads back to this refrain")
    const w = world(t, {lyrics, seed: scene.seed, level: "alta", durationMs: 200_000})
    w.tracks.a.beats = beats
    w.fx.setSettings({...settings, on: true})
    w.seek(94_000)
    w.run(landing)
    const event = w.sounded().find(e => e.moveId === scene.move.id)
    assert.ok(event, w.feed.filter(text => text.includes("Repete")).join(" / ") || "the engine actually started the scheduled roll")
    assert.equal(event.endMs, landing)
    assert.equal(event.plan.plays, plays)
    assert.equal(event.startMs + event.plan.plays * event.plan.sliceMs, landing)
  })
}
test("the booth ducks an automatic return at an early pickup and leaves only a brief quiet handoff", t => {
  const lyrics = [line(18000, 20000, 4200, "first sung phrase"), line(21000, 23500, 0, "a new pickup")]
  const w = world(t, {lyrics})
  w.run(24000)
  const echo = w.sounded().find(m => m.moveId === "voz@0")
  assert.ok(echo)
  assert.deepEqual(echo.plan.bridge, {fromMs: 21000, voiceAtMs: 21000})
  assert.ok(echo.plan.tailEndMs <= 21250 && echo.plan.tailEndMs > 21000, "at most half a beat of quiet return")
  assert.equal(echo.plan.fadeFromMs, 20000, "no capture of the pickup")
})

test("a vocal pickup arriving after arming takes the scheduled filter back before the downbeat", t => {
  const initial = [line(16000, 18500, 500, "earlier verse")]
  const w = world(t, {markers: [section(34000)], lyrics: initial, level: "media"})
  w.seek(29000)
  w.run(30600)
  assert.ok(w.events.some(e => e.kind === "subida" && e.state === "armed"))
  w.tracks.a.lyrics = [...initial, line(31800, 34000, 250, "pickup")]
  w.run(34500)
  assert.ok(w.events.some(e => e.kind === "subida" && e.state === "off"))
  assert.ok(!w.sounded().some(e => e.kind === "subida"))
})

test("the pilot arms the verse room on the first phrase, keeps it through the middle and closes it on the last", t => {
  const lyrics = [line(14400, 17000, 1200, "first image"), line(18200, 22000, 1000, "second image"),
    line(23400, 27900, 300, "third image"), line(28200, 31000, 1000, "the refrain"),
    line(32000, 35000, 5000, "the refrain")]
  const w = world(t, {lyrics, level: "media", seed: 13})
  w.run(10000)
  const chip = w.pauta().find(m => m.id === "verso@0")
  assert.ok(chip && chip.beatsLeft <= 9, "the upcoming word appears at the verse entrance")
  w.run(22000)
  const played = w.sounded().filter(m => m.moveId === "verso@0")
  assert.equal(played.length, 1)
  assert.deepEqual([played[0].startMs, played[0].landMs, played[0].endMs, played[0].plan.tailEndMs], [14400, 14400, 27900, 27900])
  assert.equal(w.pauta().find(m => m.id === "verso@0")?.state, "on")
  w.run(28500)
  assert.ok(w.events.some(e => e.moveId === "verso@0" && e.state === "off" && e.reason === "done"))
})

test("a support touch is visible and does not consume the principal count or a retuned slot", t => {
  const rate = 8000, samples = new Float32Array(rate * 28)
  for (const ms of [10500, 11500]) for (let i = 0; i < 800; i++)
    samples[Math.round(ms * rate / 1000) + i] = .24 * Math.sin(2 * Math.PI * 600 * i / rate) * Math.exp(-i / 300)
  const audio = {sampleRate: rate, numberOfChannels: 1, getChannelData: () => samples}
  const touch = {...block("acento", 10000, 12000), support: true}
  const main = block("jato", 20000, 24000)
  const w = world(t, {level: "alta", compose: () => [touch, main], record: () => ({audio, sampleRate: rate})})
  assert.equal(w.count(), "0 de 1")
  w.run(11000)
  assert.equal(w.decks.a.fx.state("acento"), "on")
  assert.equal(w.count(), "0 de 1")
  assert.ok(w.pauta().some(item => item.kind === "acento" && item.support && item.state === "on"))
  assert.match(w.ids["dj-copilot-count-a"].getAttribute("title"), /1 de 1 toques de apoio/)
  w.run(25000)
  assert.deepEqual(w.sounded().map(e => e.kind), ["acento", "jato"])
  assert.equal(w.count(), "1 de 1")
})

test("Auto arms a short repeated Rádio motif before its pickup on the 400 ms pilot clock", t => {
  for (const [from, end] of [[30_350, 31_550], [30_350, 31_950]]) {
    const motif = {...block("radio", from, end), radioMotif: true}
    const w = world(t, {level: "media", compose: () => [motif]})
    w.run(33_000)
    assert.deepEqual(w.sounded().map(e => [e.kind, e.startMs, e.endMs]), [["radio", from, end]])
    assert.equal(w.decks.a.fx.state("radio"), "off")
    t.mock.timers.reset()
  }
})

test("Auto can prepare the next block without skipping an adjacent Acento as a DJ cancellation", t => {
  const rate = 8000, samples = new Float32Array(rate * 18)
  for (const ms of [10500, 11500]) for (let i = 0; i < 800; i++)
    samples[ms * 8 + i] = .24 * Math.sin(2 * Math.PI * 600 * i / rate) * Math.exp(-i / 300)
  const audio = {sampleRate: rate, numberOfChannels: 1, getChannelData: () => samples}
  const touch = {...block("acento", 10000, 12000), support: true}
  const before = block("jato", 8000, 10000), after = block("subida", 12000, 14000)
  for (const plan of [[before, touch], [touch, after]]) {
    const w = world(t, {level: "alta", compose: () => plan, record: () => ({audio, sampleRate: rate})})
    w.run(15000)
    assert.deepEqual(w.events.filter(e => e.state === "off").map(e => [e.kind, e.reason]),
      plan.map(m => [m.kind, "done"]))
    assert.deepEqual(w.sounded().map(e => [e.kind, e.startMs]), starts(plan))
    t.mock.timers.reset()
  }
})

test("Raiz at low density checks the decoded audio while Cantador at medium needs none", async t => {
  t.mock.method(globalThis, "fetch", async () => new Response(new Uint8Array(1)))
  await loadPeaks("t", "/record", {decodeAudioData: async () => ({
    sampleRate: 8000, duration: 1, numberOfChannels: 1, getChannelData: () => new Float32Array(8000),
  })})
  const probes = new Map()
  const w = world(t, {compose: ({settings, focoEligible, calorEligible, accentEligible}) => {
    probes.set(profileId(settings), [focoEligible, calorEligible, accentEligible].map(test => typeof test === "function"))
    return []
  }})
  w.decks.a.trackId = "t"
  w.snap.programDeck = null
  w.decks.a.playing = false
  w.tracks.b = null
  w.fx.setSettings(setProfile(w.fx.settings(), "roots"))
  w.fx.setSettings(setProfile(w.fx.settings(), "voice"))
  assert.deepEqual(probes.get("roots"), [true, true, true])
  assert.deepEqual(probes.get("voice"), [false, false, false])
})

test("reselecting the current profile never saves a draft, including after a failed save", t => {
  const sheet = fakeDocument()
  const save = sheet.el({"data-sheet-save": ""})
  const root = sheet.add("dj-fxsheet", {}, [sheet.el({"data-sheet-mix": ""}), sheet.el({"data-sheet-status": ""}), save])
  const w = world(t, {sheet, level: "alta", markers: [{type: "cue", ms: 4000}]})
  const budget = root.querySelector("[data-mix=budget]")
  budget.value = "8"
  budget.dispatchEvent(new Event("input"))
  const stored = () => readFxSettings({getItem: key => w.storage.get(key)})
  w.choose("classic")
  assert.equal(stored().mix.budget, undefined)
  assert.equal(root.dataset.save, "dirty")
  const denied = t.mock.method(w.storage, "set", () => { throw new Error("quota") })
  save.click()
  denied.mock.restore()
  w.choose("classic")
  assert.equal(root.dataset.save, "error")
  w.choose("psy")
  w.run(4200)
  assert.equal(stored().profile, "psy")
  assert.equal(stored().profiles.classic.mix.budget, undefined)
  assert.equal(w.fx.settings().profiles.classic.mix.budget, 8)
  assert.equal(root.dataset.save, "dirty")
  save.click()
  assert.equal(root.dataset.save, "saved")
  assert.equal(setProfile(stored(), "classic").mix.budget, 8)
})

test("only the last profile request reaches storage, the room and both decks after a measured breath", t => {
  const lyrics = [line(100, 2000, 100, "vem pra cá"), line(2100, 3700, 1200, "meu bem")]
  const w = world(t, {lyrics})
  w.run(1000)
  w.choose("pulse")
  w.choose("roots")
  w.run(3600)
  assert.equal(profileId(w.fx.settings()), "classic")
  assert.equal(profileId(w.fx.pending()), "roots")
  assert.deepEqual(w.theme, {fxProfile: "classic", fxPending: "roots"})
  assert.equal(profileId(JSON.parse(w.storage.get(FX_SETTINGS_KEY))), "classic")
  assert.deepEqual(w.changed, [])
  w.run(4200)
  assert.deepEqual(w.changed, ["roots"])
  assert.equal(w.fx.pending(), null)
  assert.equal(profileId(JSON.parse(w.storage.get(FX_SETTINGS_KEY))), "roots")
  assert.deepEqual(w.theme, {fxProfile: "roots"})
  assert.match(w.ids["dj-fxauto"].getAttribute("title"), /Raiz/)
  for (const d of ["a", "b"]) assert.match(w.ids[`dj-fxfeed-${d}`].textContent, /Raiz/)
})

test("an untracked breath starts after both the measured voice and the longer transcript", t => {
  const lyrics = [{...line(100, 1600, 900, "vem pra cá"), end_ms: 2000}, line(2500, 4000, 100, "meu bem")]
  const w = world(t, {lyrics})
  w.run(400)
  w.choose("roots")
  w.run(1950)
  assert.deepEqual(w.changed, [], "the recognizer still protects the line at the measured stop")
  w.run(2050)
  assert.deepEqual(w.changed, ["roots"], "one full beat of the original rest remains")
  assert.equal(w.fx.pending(), null)
})

test("a manual effect on B owns the first untracked breath and the pilot waits for the next", t => {
  const lyrics = [{...line(100, 1600, 1400, "vem pra cá"), end_ms: 2000},
    {...line(3000, 7500, 1000, "meu bem"), end_ms: 8000}]
  const w = world(t, {lyrics})
  w.decks.b.playing = true
  w.fx.key("subida", true)
  w.choose("roots")
  w.run(2000)
  assert.notEqual(w.decks.b.fx.state("subida"), "off")
  w.run(7950)
  assert.deepEqual(w.changed, [])
  assert.deepEqual(w.sounded("b").map(e => e.kind), ["subida"])
  w.run(8050)
  assert.deepEqual(w.changed, ["roots"])
})

test("an untracked breath cannot borrow the covered part of a gap or split a repeated hook", t => {
  const lyrics = [
    {...line(100, 1600, 899, "vem pra cá"), end_ms: 2000},
    {...line(2600, 3700, 1400, "meu bem"), end_ms: 4000},
    line(5100, 6000, 100, "meu bem"),
    {ms: 6100, end_ms: 7100, label: "só legenda"},
    {ms: 7200, voice_end_ms: 7700, end_ms: 8000, label: "sem pausa medida"},
  ]
  const w = world(t, {lyrics})
  w.choose("roots")
  w.run(9000)
  assert.deepEqual(w.changed, [])
  assert.equal(profileId(w.fx.pending()), "roots")
  w.tracks.b.lyrics = []
  w.decks.b.playing = true
  w.snap.programDeck = "b"
  w.run(9600)
  assert.deepEqual(w.changed, ["roots"])
})

test("the profile progress follows the record, drops stale windows and clears after a handover", t => {
  const w = world(t)
  const opener = w.ids["dj-fxsheet-toggle"] = new El()
  const progress = () => opener.style.getPropertyValue("--fx-phrase-progress")
  w.tracks.a.beats = Array.from({length: 24}, (_, i) => i * 560)
  w.run(1000)
  w.choose("space")
  w.run(2800)
  assert.ok(Math.abs(Number(progress()) - 1800 / 3480) < 0.001)
  assert.equal(opener.dataset.advancing, "true")
  assert.match(opener.ariaDescription, /deck A/)
  w.decks.a.seekVersion = 1
  w.seek(4600)
  w.run(5000)
  assert.equal(Number(progress()), 0, "a seek retires the first estimate")
  assert.equal(opener.dataset.advancing, undefined)
  w.run(6400)
  assert.ok(Number(progress()) > 0)
  w.fx.cancelPending()
  assert.equal(progress(), "")
  w.choose("pulse")
  w.run(9300)
  assert.deepEqual(w.changed, ["pulse"])
  assert.equal(progress(), "")
  w.tracks.a.beats = null
  w.decks.a.seekVersion++
  w.choose("voice")
  w.run(10_000)
  assert.equal(progress(), "", "do not count down to an unknown boundary")
  assert.equal(opener.ariaDescription, null)
})

test("the pilot follows the band's eighth tracked beat and ignores a phrase crossed in a seek", t => {
  const w = world(t)
  w.tracks.a.beats = Array.from({length: 24}, (_, i) => i * 560)
  w.run(1000)
  w.choose("space")
  w.run(4000)
  assert.deepEqual(w.changed, [], "the fixed 120 BPM line would be early")
  w.decks.a.seekVersion = 1
  w.seek(4400)
  w.run(8800)
  assert.deepEqual(w.changed, [], "seeking past the phrase is not hearing it")
  w.run(9300)
  assert.deepEqual(w.changed, ["space"])
})

test("a pending profile respects an Auto tail and the DJ's armed hand on B and never catches up late", t => {
  const current = block("jato", 8000, 13500)
  const old = block("phaser", 15500, 18500)
  const late = block("tremolo", 16000, 19000)
  const w = world(t, {level: "alta", compose: ({settings}) => profileId(settings) === "classic" ? [current, old] : [late]})
  w.tracks.a.beats = Array.from({length: 80}, (_, i) => i * 500)
  w.run(9000)
  assert.equal(w.decks.a.fx.state("jato"), "on")
  w.choose("pulse")
  w.run(13000)
  assert.deepEqual(w.changed, [])
  assert.equal(w.decks.a.fx.state("jato"), "on")
  w.decks.b.playing = true
  w.fx.key("subida", true)
  assert.equal(w.decks.b.fx.state("subida"), "armed")
  w.run(16200)
  assert.deepEqual(w.changed, [], "the manual pad on B still owns the handoff")
  w.run(30000)
  assert.deepEqual(w.changed, ["pulse"])
  assert.deepEqual(w.sounded().map(e => e.kind), ["jato"])
  assert.deepEqual(w.sounded("b").map(e => e.kind), ["subida"])
})

test("a stopped audio clock cannot hand an unfinished effect to a pending profile", t => {
  const w = world(t, {markers: [{type: "cue", ms: 12000}, {type: "cue", ms: 16000}],
    compose: () => [block("jato", 8000, 13500)]})
  w.run(9000)
  assert.equal(w.decks.a.fx.state("jato"), "on")
  w.choose("pulse")
  w.snap.programDeck = null
  t.mock.timers.tick(8000)
  t.mock.timers.tick(400)
  assert.deepEqual(w.changed, [])
  w.snap.programDeck = "a"
  w.run(14500)
  assert.equal(w.decks.a.fx.state("jato"), "off")
  assert.deepEqual(w.changed, [], "the first cue belonged to Jato")
  w.run(16500)
  assert.deepEqual(w.changed, ["pulse"])
})

test("without timing the pilot awaits the next record, even when a second deck loads during a transition", t => {
  const w = world(t)
  w.run(400)
  w.choose("voice")
  w.decks.b.loadToken++
  w.run(8000)
  assert.deepEqual(w.changed, [])
  w.snap.transitioning = true
  w.snap.programDeck = "b"
  w.decks.b.playing = true
  w.run(9000)
  assert.deepEqual(w.changed, [])
  w.snap.transitioning = false
  w.run(9600)
  assert.deepEqual(w.changed, ["voice"])
  w.choose("roots")
  w.decks.b.loadToken++
  w.run(10400)
  assert.deepEqual(w.changed, ["voice", "roots"])
})

// The change lands on a quiet booth, so the boundary belongs to it: a reply that would ring
// across it is armed from neither roteiro. The DJ is told, and nothing counts down to it.
test("a queued profile change says which reply its boundary takes, and nothing counts down to it", t => {
  const w = world(t, {lyrics: three()})
  const chip = () => w.pauta().find(item => item.id === "voz@0")
  w.run(14_000)
  assert.deepEqual([chip().state, w.count()], ["next", "0 de 3"])
  w.choose("voice") // waits for the end of "linha 0" (20 000), where its reply would ring
  w.run(14_400)
  assert.deepEqual([chip().state, w.count()], ["past", "0 de 2"])
  assert.equal(w.fx.pauta("a", 14_400).ahead.label, "linha 1", "the next line's reply is still promised")
  const [row] = w.fx.inspect("a", 14_400, "voz@0").entries
  assert.deepEqual([row.status, row.canSkip], ["Não executado · a troca de perfil entra nesta frase", false])
  assert.deepEqual(w.said(/pulou/), [], "said when the reply would have armed, not before")
  w.run(23_000)
  assert.deepEqual(w.said(/pulou/), ["deck A · Auto pulou Salão: a troca de perfil entra nesta frase · “linha 0”"])
  assert.deepEqual(w.changed, ["voice"])
  assert.deepEqual(w.sounded().filter(e => e.moveId === "voz@0"), [])
})

test("cancelling a queued profile change before the reply is due gives the reply back", t => {
  const w = world(t, {lyrics: three()})
  w.run(14_000)
  w.choose("voice")
  w.run(15_000)
  assert.equal(w.count(), "0 de 2")
  w.fx.cancelPending()
  w.run(21_000)
  assert.deepEqual(w.sounded().map(e => e.moveId), ["voz@0"])
  assert.equal(w.count(), "1 de 3")
  assert.deepEqual(w.said(/pulou/), [])
})

test("a profile asked after the record's last safe phrase says it waits for the next record", t => {
  // No tracked beats and no markers: the measured line ends are the only boundaries.
  const w = world(t, {lyrics: three()})
  const title = () => w.ids["dj-fxauto"].getAttribute("title")
  w.run(62_000)
  w.choose("voice")
  assert.match(title(), /Aguardando a próxima faixa para Cantador\./)
  w.run(70_000)
  assert.deepEqual(w.changed, [])
  assert.equal(profileId(w.fx.pending()), "voice")
  // A cue back before a sung line finds a phrase again, and the line follows the needle.
  w.decks.a.seekVersion = 1
  w.seek(50_000)
  w.run(50_400)
  assert.match(title(), /Aguardando uma frase segura para Cantador\./)
  w.decks.a.seekVersion = 2
  w.seek(62_000)
  w.run(62_400)
  assert.match(title(), /Aguardando a próxima faixa para Cantador\./)
  w.decks.a.loadToken++
  w.decks.a.position = 0
  w.run(400)
  assert.deepEqual(w.changed, ["voice"])
  assert.doesNotMatch(title(), /Aguardando/)
})

test("cancel, reselect, Auto off and destroy leave no queued change, and a stopped booth switches immediately", t => {
  const w = world(t)
  w.choose("psy")
  w.fx.cancelPending()
  assert.equal(w.fx.pending(), null)
  w.choose("voice")
  w.choose("classic")
  assert.equal(w.fx.pending(), null)
  w.choose("pulse")
  w.ids["dj-fxauto"].click()
  assert.deepEqual(w.theme, {})
  assert.equal(w.fx.pending(), null)
  w.choose("roots")
  assert.deepEqual(w.changed, ["roots"])
  w.ids["dj-fxauto"].click()
  assert.deepEqual(w.theme, {fxProfile: "roots"})
  w.choose("voice")
  w.decks.a.playing = false
  w.snap.programDeck = null
  t.mock.timers.tick(400)
  w.choose("space")
  assert.deepEqual(w.changed, ["roots", "voice", "space"])
  w.decks.a.playing = true
  w.snap.programDeck = "a"
  w.choose("psy")
  w.fx.destroy()
  assert.deepEqual(w.theme, {})
  assert.equal(w.fx.pending(), null)
  w.run(9000)
  assert.deepEqual(w.changed, ["roots", "voice", "space"])
})

test("a new profile keeps this load's seed, skip and spent moves even after a rewind", t => {
  const draws = [], played = block("jato", 4000, 6500), skipped = block("phaser", 13000, 15500)
  const w = world(t, {seeds: id => draws.push(id), compose: () => [played, skipped]})
  w.decks.a.trackId = "same-record"
  w.decks.a.loadToken++
  w.tracks.a.beats = Array.from({length: 48}, (_, i) => i * 500)
  w.run(6900)
  assert.equal(w.fx.skip("a", skipped.id), true)
  w.choose("psy")
  w.run(8300)
  w.seek(0)
  w.run(17000)
  assert.deepEqual(w.changed, ["psy"])
  assert.deepEqual(draws.filter(Boolean), ["same-record"])
  assert.deepEqual(w.sounded().map(e => e.moveId), [played.id])
})

test("editing the current profile while waiting preserves both the edit and the handoff", t => {
  const w = world(t, {markers: [{type: "cue", ms: 3200}]})
  w.choose("roots")
  w.fx.setSettings(setEffect(w.fx.settings(), "eco", {on: false}))
  w.run(3600)
  assert.deepEqual(w.changed, ["roots"])
  assert.equal(setProfile(w.fx.settings(), "classic").effects.eco.on, false)
})

test("a transition ending inside the new singer's line waits for the measured breath", t => {
  const w = world(t)
  w.tracks.b.lyrics = [line(0, 4500, 2000, "minha voz")]
  w.choose("voice")
  w.decks.b.playing = true
  w.snap.programDeck = "b"
  w.snap.transitioning = true
  w.run(2000)
  w.snap.transitioning = false
  w.run(4000)
  assert.deepEqual(w.changed, [])
  w.run(5000)
  assert.deepEqual(w.changed, ["voice"])
})

test("the other open fader needs a full local beat clear of pickups during a profile change", t => {
  const w = world(t, {markers: [2000, 4000, 6000].map(ms => ({type: "cue", ms}))})
  w.tracks.b.beats = Array.from({length: 18}, (_, i) => i * 560)
  w.tracks.b.lyrics = [line(100, 1950, 100, "vem comigo"), line(2050, 3800, 750, "olha o céu"),
    line(4550, 5800, 760, "coração"), line(6560, 7400, 100, "meu amor")]
  w.decks.b.playing = true
  w.snap.xfadePos = 0.35
  w.choose("voice")
  w.run(2400)
  assert.deepEqual(w.changed, [], "A's cue falls in a 100 ms gap on B")
  w.run(4400)
  assert.equal(profileId(w.fx.pending()), "voice", "550 ms clear is less than B's tracked beat")
  w.run(6400)
  assert.deepEqual(w.changed, ["voice"], "the next pickup is exactly one beat away")
})

test("an incoming record just before a vocal pickup defers the switch to its measured rest", t => {
  const w = world(t)
  w.choose("voice")
  w.run(400)
  w.tracks.b.lyrics = [line(500, 2400, 1000, "minha voz")]
  w.decks.b.loadToken++
  w.decks.b.playing = true
  w.snap.programDeck = "b"
  w.run(1200)
  assert.deepEqual(w.changed, [], "the first tick of B is 100 ms before the pickup")
  w.run(3000)
  assert.deepEqual(w.changed, ["voice"])
})

test("a pickup on the other open fader protects the next phrase, but a closed fader is only a pre-listen", t => {
  const w = world(t, {markers: [{type: "cue", ms: 2000}, {type: "cue", ms: 4000}]})
  w.tracks.b.lyrics = [line(0, 6500, 2000, "minha voz")]
  w.decks.b.playing = true
  w.snap.xfadePos = 0.35
  w.choose("voice")
  w.run(2500)
  assert.deepEqual(w.changed, [])
  w.snap.xfadePos = 0
  w.run(4400)
  assert.deepEqual(w.changed, ["voice"])
})

test("a phrase the transition owned is never cashed in on the following pilot tick", t => {
  const w = world(t, {markers: [{type: "cue", ms: 2000}, {type: "cue", ms: 6000}]})
  w.choose("voice")
  w.snap.transitioning = true
  w.run(2200)
  w.snap.transitioning = false
  w.run(5800)
  assert.deepEqual(w.changed, [])
  w.run(6200)
  assert.deepEqual(w.changed, ["voice"])
})

test("a profile switch cannot spend a secondary Eco again on the same load", t => {
  const lyrics = three()
  const compose = args => planRoteiro(args).filter(m => m.kind === "eco" &&
    (profileId(args.settings) === "classic" ? m.landMs <= 20000 : m.landMs > 20000))
  const w = world(t, {lyrics, compose})
  w.fx.setSettings(setEffect(w.fx.settings(), "salao", {on: false}))
  w.run(32000)
  assert.deepEqual(w.sounded().map(m => m.kind), ["eco"])
  w.snap.programDeck = null
  w.decks.a.playing = false
  w.choose("roots")
  assert.equal(profileId(w.fx.settings()), "roots")
  assert.equal(w.fx.wave("b").roteiro.length, 1)
  assert.equal(w.fx.wave("a").roteiro.length, 0)
})

test("comparing full scores shares the existing seed without touching fired, skipped, queued or stored state", t => {
  const draws = [], calls = []
  const w = world(t, {lyrics: three(), level: "media", seeds: id => draws.push(id),
    compose: inputs => { calls.push([profileId(inputs.settings), inputs.seed]); return planRoteiro(inputs) }})
  w.fx.wave("a")
  const plan = planRoteiro({lines: three(), bpm: 120, level: "media", seed: calls[0][1], durationMs: 240000, settings: w.fx.settings()})
  assert.ok(plan.length > 1)
  assert.equal(w.fx.skip("a", plan[1].id), true)
  w.run(25000)
  w.choose("voice")
  const before = [w.fx.settings(), w.fx.pending(), w.storage.get(FX_SETTINGS_KEY), w.events.length, draws.length]
  const other = setProfile(w.fx.settings(), "pulse")
  const view = w.fx.compare("a", other)
  const returns = plan.map(m => [m.kind, m.softEntry?.fromMs ?? m.rest?.fromMs ?? m.fromMs]).sort((a, b) => a[1] - b[1])
  assert.deepEqual(view.scores[0].moves.map(m => [m.kind, m.fromMs]), returns)
  assert.deepEqual(calls.at(-1), ["pulse", calls.at(-2)[1]])
  const count = calls.length
  w.fx.compare("a", setProfile(w.fx.settings(), "pulse"))
  assert.equal(calls.length, count, "no new plans on a clock tick")
  assert.deepEqual([w.fx.settings(), w.fx.pending(), w.storage.get(FX_SETTINGS_KEY), w.events.length, draws.length], before)
  assert.equal(w.fx.skip("a", plan[1].id), true)
  assert.match(w.feed.at(-1), /voltou/)
  w.decks.a.bpm = 112
  w.fx.compare("a", other)
  assert.ok(calls.length > count)
  w.decks.a.loadToken++
  assert.equal(w.fx.compare("a", other).scores, null, "preview cannot draw a seed for an unseen load")
  assert.equal(draws.length, before.at(-1))
})

test("a replacement record retries tonal preparation after the previous load filled the worker queue", async t => {
  const original = globalThis.Worker, jobs = []
  globalThis.Worker = class {
    postMessage({mode}) { jobs.push({mode, finish: data => this.onmessage({data})}) }
    terminate() {}
  }
  t.after(() => { globalThis.Worker = original })
  t.mock.method(globalThis, "fetch", async () => new Response(new Uint8Array(1)))
  for (const id of ["old-song", "new-song"]) {
    const pcm = new Float32Array(64000)
    await loadPeaks(id, "/record", {decodeAudioData: async () => ({
      sampleRate: 16000, duration: 4, numberOfChannels: 1, getChannelData: () => pcm,
    })})
  }
  const w = world(t, {level: "alta", compose: ({lines, focoEligible, octaveEligible}) => {
    if (lines.length) {
      for (let ms = 0; ms <= 2000; ms += 500) focoEligible?.(ms, ms + 2000)
      return []
    }
    return octaveEligible?.(2000, 4000) ? [block("oitava", 2000, 4000)] : []
  }})
  const load = (id, lyrics) => {
    w.decks.a.trackId = id
    w.decks.a.loadToken++
    w.tracks.a = {id, lyrics}
    return w.fx.wave("a").roteiro
  }
  load("old-song", [line(0, 100, 500, "olha o céu")])
  assert.deepEqual(load("new-song", []), [])
  for (let i = 0; i < 5; i++) {
    assert.equal(jobs.length, 1)
    assert.equal(jobs[0].mode, "foco")
    jobs.shift().finish(null)
    await Promise.resolve()
    assert.deepEqual(w.fx.wave("a").roteiro, [], "nothing plays until the new texture is ready")
  }
  assert.equal(jobs[0]?.mode, "oitava", "retry the new recording without another load or edit")
  jobs.shift().finish({channels: [new Float32Array(32000)], sampleRate: 16000})
  await Promise.resolve()
  assert.deepEqual(w.fx.wave("a").roteiro.map(m => m.kind), ["oitava"])
  assert.equal(jobs.length, 0)
})

test("comparison reads prepared tonal windows without spending a worker slot", async t => {
  t.mock.method(globalThis, "fetch", async () => new Response(new Uint8Array(1)))
  const pcm = new Float32Array(44100)
  await loadPeaks("score-record", "/record", {decodeAudioData: async () => ({
    sampleRate: 44100, duration: 1, numberOfChannels: 1, getChannelData: () => pcm,
  })})
  const w = world(t, {compose: ({focoEligible, calorEligible}) => {
    focoEligible?.(10, 900)
    calorEligible?.(10, 900)
    return []
  }})
  w.decks.a.trackId = "score-record"
  w.fx.wave("a")
  let workers = 0
  const original = globalThis.Worker
  globalThis.Worker = class { constructor() { workers++; throw Error("unexpected worker") } }
  t.after(() => { globalThis.Worker = original })
  const other = setProfile(w.fx.settings(), "space")
  assert.equal(w.fx.compare("a", other).measuring, true)
  const view = w.fx.compare("a", other, true)
  assert.equal(view.scores[1].partial, true)
  assert.equal(workers, 0)
})

test("the comparison follows the program or a chosen deck, and never borrows a missing tempo", t => {
  const w = world(t, {auto: "off", lyrics: three()})
  w.run(500)
  const prefs = setProfile(w.fx.settings(), "roots")
  assert.equal(w.fx.compare(null, prefs).d, "a")
  w.decks.b.bpm = 0
  const b = w.fx.compare("b", prefs)
  assert.deepEqual([b.d, b.missingTempo, b.scores], ["b", true, null])
  w.decks.b.bpm = 120
  w.snap.programDeck = "b"
  assert.ok(w.fx.compare(null, prefs).scores[0].moves.length)
  w.tracks.b = null
  assert.equal(w.fx.compare("b", prefs).d, "a")
  w.tracks.a = null
  assert.equal(w.fx.compare("a", prefs), null)
  assert.equal(w.events.length, 0)
})

test("a singer on the second fader still protects the handoff while tempo analysis is pending", t => {
  const w = world(t, {markers: [{type: "cue", ms: 2000}, {type: "cue", ms: 6000}]})
  w.tracks.b.lyrics = [line(0, 4500, 2000, "minha voz")]
  w.decks.b.bpm = null
  w.decks.b.playing = true
  w.snap.xfadePos = 0.35
  w.choose("voice")
  w.run(2500)
  assert.deepEqual(w.changed, [])
  w.run(6400)
  assert.deepEqual(w.changed, ["voice"])
  assert.deepEqual(w.sounded("b"), [])
})

test("retuning the intro cannot buy a second sustained room on the same load", t => {
  const lyrics = [line(14400, 17000, 1200, "first image"), line(18200, 22000, 1000, "second image"),
    line(23400, 27900, 300, "third image"), line(28200, 31000, 1000, "the refrain"),
    line(32000, 35000, 5000, "the refrain"), line(48000, 51000, 1000, "another image"),
    line(52000, 56000, 1000, "last image"), line(57000, 60000, 5000, "the refrain")]
  const w = world(t, {lyrics, level: "media", seed: 13})
  const rooms = () => w.sounded().filter(m => m.moveId?.startsWith("verso@")).map(m => m.startMs)
  w.run(30000)
  assert.deepEqual(rooms(), [14400])
  const next = setMix(w.fx.settings(), "introBeats", 64)
  w.fx.setSettings(next)
  assert.ok(!w.fx.wave("a").roteiro.some(m => m.kind === "salao" && m.fromMs === 48000))
  w.fx.setSettings(setEffect(next, "salao", {amount: "muito"}))
  assert.ok(w.fx.wave("a").roteiro.some(m => m.kind === "salao" && m.fromMs === 48000))
  w.fx.setSettings(next)
  w.run(62000)
  assert.deepEqual(rooms(), [14400])
  w.decks.a.loadToken++
  w.seek(0)
  w.run(62000)
  assert.deepEqual(rooms(), [14400, 48000])
})

test("waveform rest lights follow the active profile and manual thresholds at the same density", t => {
  const w = world(t, {lyrics: [line(18000, 20000, 750, "short breath"), line(28000, 30000, 1500, "long breath")]})
  const lights = () => w.fx.wave("a").suggestions.map(s => [s.atMs, s.auto])
  assert.deepEqual(lights(), [[20000, true], [30000, true]])
  w.fx.setSettings(setMix(w.fx.settings(), "introBeats", 48))
  assert.deepEqual(lights(), [[20000, false], [30000, true]])
  w.fx.setSettings(setMix(w.fx.settings(), "minGapBeats", 4))
  assert.deepEqual(lights(), [[20000, false], [30000, false]])
  w.snap.programDeck = null
  w.decks.a.playing = false
  w.choose("roots")
  assert.deepEqual(lights(), [[20000, false], [30000, true]])
  w.fx.setSettings(setEffect(w.fx.settings(), "eco", {on: false}))
  assert.deepEqual(lights(), [[20000, false], [30000, false]])
})

test("Auto off keeps even the last line dry before a breather", t => {
  const w = world(t, {lyrics: [line(48_000, 50_000, null, "até a próxima")], auto: "off", durationMs: 60_000})
  w.snap.breatherNext = true
  w.run(52_000)
  assert.deepEqual(w.events, [])
})

test("turning Auto off releases its running bus without cancelling the DJ's manual effect", t => {
  const w = world(t, {level: "alta", compose: () => [block("jato", 10_000, 18_000)]})
  w.run(11_000)
  w.ids["dj-throw-a-radio"].click()
  const state = kind => w.decks.a.fx.state(kind)
  assert.equal(state("jato"), "on")
  assert.equal(state("radio"), "armed")
  w.ids["dj-fxauto"].click()
  assert.equal(state("jato"), "off")
  assert.equal(state("radio"), "armed")
})

test("the waveform and the score place a roll at its first replay and a voice at its audible return", t => {
  const roll = {...block("repete", 10_000, 12_000), sliceBeats: 1}
  const dub = {id: "voz@2", kind: "dub", layer: "voz", fromMs: 12_500, landMs: 13_000, audibleMs: 13_250, tailMs: 14_000}
  const w = world(t, {level: "alta", compose: () => [roll, dub]})
  w.run(7000)
  const [band, voice] = w.fx.wave("a").roteiro
  assert.deepEqual([band.fromMs, voice.landMs], [10_500, 13_250])
  assert.deepEqual(w.pauta().map(chip => chip.beatsLeft), [7, 13])
})

test("a manual pad can sound over Auto during a beat loop, and each tail finishes independently", t => {
  const w = world(t, {level: "alta", compose: () => [block("jato", 10_000, 18_000)]})
  w.run(11_000)
  w.ids["dj-throw-a-radio"].click()
  w.run(12_000)
  const deck = w.decks.a
  const wrap = () => {
    deck.position -= 500
    deck.fx.moved({loopWrap: true})
    w.run(12_000)
  }
  const sounding = () => w.pauta().filter(chip => chip.state === "on").map(chip => chip.kind)
  wrap()
  assert.deepEqual(sounding(), ["jato", "radio"])
  for (let i = 0; i < 9; i++) wrap()
  assert.deepEqual(sounding(), ["jato"])
  wrap()
  wrap()
  assert.deepEqual(sounding(), [])
  assert.deepEqual(w.events.filter(e => e.state === "off").map(e => e.reason), ["done", "done"])
})

test("Auto arms a move past the DJ's loop once, not on every lap, and it sounds when the loop is let go", t => {
  const w = world(t, {level: "alta", compose: () => [block("jato", 12_000, 16_000)]})
  w.run(10_400)
  w.decks.a.loop = {on: true, startMs: 9_900, endMs: 10_400, beats: 1}
  for (let lap = 0; lap < 8; lap++) {
    w.decks.a.position -= 500
    w.decks.a.fx.moved({loopWrap: true})
    w.run(10_400)
  }
  assert.equal(w.said(/Auto armou Jato/).length, 1)
  w.decks.a.loop = {on: false}
  w.run(17_000)
  assert.deepEqual(w.sounded().map(e => [e.kind, e.startMs]), [["jato", 12_000]])
})

test("a queued profile change does not wait on a move that is held past the DJ's loop", t => {
  const beats = Array.from({length: 400}, (_, i) => i * 500)
  const w = world(t, {level: "alta", compose: () => [block("jato", 17_000, 21_000)]})
  w.tracks.a.beats = beats
  w.run(15_500)
  assert.equal(w.decks.a.fx.state("jato"), "armed")
  w.decks.a.loop = {on: true, startMs: 15_500, endMs: 16_500, beats: 2}
  w.choose("roots")
  for (let lap = 0; lap < 4; lap++) {
    w.run(16_500)
    w.decks.a.position -= 1_000
    w.decks.a.fx.moved({loopWrap: true})
  }
  assert.equal(profileId(w.fx.settings()), "roots")
})

test("a Repete refused by the DJ's loop is not explained as already armed", t => {
  const w = world(t, {level: "alta", compose: () => [{...block("repete", 12_000, 14_000), sliceBeats: 2}]})
  w.decks.a.loop = {on: true, startMs: 0, endMs: 60_000}
  w.run(11_000)
  assert.deepEqual(w.said(/pulou Repete/), ["deck A · Auto pulou Repete: este trecho já está com outro efeito ou com o loop · até a virada"])
})

test("Baixa can arm a separate bus behind a manual filter that ends before the pickup", t => {
  const w = world(t, {lyrics: three()})
  w.run(15_000)
  const radio = w.decks.a.fx.fire("radio", {lyrics: three(), beats: 8})
  const first = roteiro(three())[0]
  assert.ok(radio.spot.endMs < first.fromMs)
  w.run(22_000)
  assert.deepEqual(w.sounded().map(e => [e.kind, e.startMs]), [["radio", radio.spot.startMs], [first.kind, first.fromMs]])
  assert.deepEqual(w.events.filter(e => e.state === "off").map(e => e.reason), ["done", "done"])
})

test("an Auto accent follows a manual jet on the next bar without cancelling either", t => {
  const rate = 8000, samples = new Float32Array(rate * 16)
  for (const ms of [8500, 9500]) for (let i = 0; i < 800; i++)
    samples[ms * 8 + i] = .24 * Math.sin(2 * Math.PI * 600 * i / rate) * Math.exp(-i / 300)
  const audio = {sampleRate: rate, numberOfChannels: 1, getChannelData: () => samples}
  const touch = {...block("acento", 8000, 10000), support: true}
  const w = world(t, {level: "alta", compose: () => [touch], record: () => ({audio, sampleRate: rate})})
  w.run(5000)
  const jet = w.decks.a.fx.fire("jato", {beats: 4})
  assert.equal(jet.spot.endMs, touch.fromMs)
  w.run(11_000)
  assert.deepEqual(w.sounded().map(e => e.kind), ["jato", "acento"])
  assert.deepEqual(w.events.filter(e => e.state === "off").map(e => e.reason), ["done", "done"])
})

test("Baixa releases a manual filter's original slot as its envelope runs across loop wraps", t => {
  const w = world(t, {lyrics: three()})
  w.run(15_000)
  const deck = w.decks.a
  const radio = deck.fx.fire("radio", {lyrics: three(), beats: 16})
  assert.ok(radio.spot.endMs > roteiro(three())[0].fromMs)
  w.run(16_000)
  for (let i = 0; i < 9; i++) {
    deck.position -= 500
    deck.fx.moved({loopWrap: true})
    w.run(16_000)
  }
  assert.equal(deck.fx.state("radio"), "on")
  w.run(22_000)
  assert.deepEqual(w.sounded().map(e => e.kind), ["radio", "salao"])
  // Each wrap can re-arm the future pickup. Neither sounding bus is cancelled.
  for (const kind of ["radio", "salao"]) {
    const events = w.events.filter(e => e.kind === kind)
    assert.deepEqual(events.slice(events.findIndex(e => e.state === "on")).map(e => e.reason ?? e.state), ["on", "done"])
  }
})

test("a completed analysis with no words gives the same instrumental phrases in preview and playback", async t => {
  const samples = Float32Array.from({length: 8000 * 60}, (_, i) =>
    Math.sin(2 * Math.PI * i * (Math.floor(i / 16000) % 2 ? 500 : 1200) / 8000) * 0.2)
  t.mock.method(globalThis, "fetch", async () => new Response(new Uint8Array(1)))
  await loadPeaks("solo", "/record", {decodeAudioData: async () => ({
    sampleRate: 8000, duration: 60, numberOfChannels: 1, getChannelData: () => samples,
  })})
  const w = world(t, {durationMs: 60000, level: "alta"})
  w.decks.a.trackId = "solo"
  w.tracks.a.beats = Array.from({length: 120}, (_, i) => i * 500)
  const other = setProfile(w.fx.settings(), "psy")
  assert.equal(w.fx.wave("a").roteiro.length, 0)
  assert.equal(w.fx.compare("a", other).scores[0].moves.length, 0)
  w.tracks.a.transcribed = true
  const moves = w.fx.wave("a").roteiro
  assert.ok(moves.length >= 2)
  const preview = w.fx.compare("a", other)
  assert.deepEqual(preview.scores[0].moves.map(m => m.fromMs), moves.map(m => m.fromMs))
  w.run(60000)
  assert.deepEqual(w.sounded().map(e => e.startMs), moves.map(m => m.fromMs))
})

test("a lone Reverso still reads the measured instrumental pickup after every other band pedal is off", async t => {
  const samples = Float32Array.from({length: 8000 * 60}, (_, i) => {
    const gain = i < 16 * 8000 ? 0.05 : i < 18 * 8000 ? 0.25 : 0.12
    return Math.sin(2 * Math.PI * i * 850 / 8000) * gain
  })
  t.mock.method(globalThis, "fetch", async () => new Response(new Uint8Array(1)))
  await loadPeaks("pickup", "/record", {decodeAudioData: async () => ({
    sampleRate: 8000, duration: 60, numberOfChannels: 1, getChannelData: () => samples,
  })})
  const w = world(t, {durationMs: 60000, level: "alta"})
  w.decks.a.trackId = "pickup"
  w.tracks.a.beats = Array.from({length: 120}, (_, i) => i * 500)
  w.tracks.a.transcribed = true
  let settings = setProfile(w.fx.settings(), "psy")
  for (const kind of ["jato", "phaser", "horizonte", "suspensao", "varredura", "subida"]) {
    settings = setEffect(settings, kind, {on: false})
  }
  w.snap.programDeck = null
  w.fx.setSettings(settings)
  assert.equal(profileId(w.fx.settings()), "psy")
  const pickup = w.fx.wave("a").roteiro.find(m => m.kind === "reverso")
  assert.equal(pickup?.landMs, 16000)
  w.fx.setSettings(setEffect(settings, "reverso", {on: false}))
  assert.equal(w.fx.wave("a").roteiro.length, 0)
})

// The page's timers stop for `ms` while the record and the audio clock carry on, then run late.
function stall(t, w, ms) {
  w.decks.a.position += ms
  w.ctx.currentTime += ms / 1000
  t.mock.timers.tick(ms)
}

test("a move armed and lost to a stalled page is said in the feed and leaves the pauta's count", t => {
  const w = world(t, {lyrics: three()})
  w.run(19_500) // armed for 19 750; the landing timer is due at 19 600
  stall(t, w, 300) // the record is past the spot when the timer finally runs
  assert.equal(w.decks.a.fx.state("salao"), "off")
  assert.notEqual(w.pauta().find(item => item.id === "voz@0")?.state, "next", "the pauta counts down to a move that cannot sound")
  w.run(22_000)
  assert.equal(w.sounded().length, 0)
  assert.deepEqual(w.said(/pulou/), ["deck A · Auto pulou Salão: armou, mas não chegou a soar · “linha 0”"])
  assert.equal(w.count(), "0 de 2")
})

test("a move the engine takes back inside its arm window is armed again without a word", t => {
  const w = world(t, {lyrics: three()})
  w.run(17_000) // armed for 19 750, two beats and more ahead
  assert.equal(w.decks.a.fx.state("salao"), "armed")
  w.decks.a.fx.moved() // the pitch fader: the move goes back to Auto, which arms it again
  w.run(22_000)
  assert.deepEqual(w.sounded().map(e => [e.moveId, e.startMs]), [["voz@0", 19_750]])
  assert.deepEqual(w.said(/pulou/), [])
})

test("a lost move is not held against its own arm window after a cue back", t => {
  const w = world(t, {lyrics: three()})
  w.run(19_000)
  w.seek(19_600) // past the landing: the engine takes the armed Salão back
  w.run(19_800)
  assert.equal(w.said(/não chegou a soar/).length, 1)
  w.seek(17_500) // its arm window is open again
  w.run(22_000)
  assert.deepEqual(w.sounded().map(e => [e.moveId, e.startMs]), [["voz@0", 19_750]])
  assert.equal(w.said(/não chegou a soar/).length, 1, "said once")
})

test("with no frame painted, a throw taken back while it sounds stays paid", t => {
  const w = world(t, {lyrics: [line(18_200, 20_200, 1_500, "linha")]})
  w.run(20_350) // the return opened at 20 200, between two ticks; a hidden tab paints nothing
  w.decks.a.fx.moved()
  assert.equal(w.count(), "1 de 1")
  w.run(22_000)
  assert.deepEqual(w.said(/pulou/), [])
  w.seek(12_000)
  w.run(22_000)
  assert.equal(w.sounded().length, 1, "heard once on this load")
})

test("a cue forward through a throw's silent capture leaves it unpaid", t => {
  const w = world(t, {lyrics: three()})
  w.run(19_700) // "on" since the landing; the Salão's return only opens at 20 000
  w.seek(21_000) // past the return it never played
  assert.equal(w.count(), "0 de 2")
  w.seek(12_000)
  w.run(22_000)
  assert.equal(w.sounded().filter(e => e.moveId === "voz@0").length, 2, "the second pass plays it")
})

test("a throw heard for a moment and cued back is not played twice on the load", t => {
  const w = world(t, {lyrics: [line(18_200, 20_200, 1_500, "linha")]})
  w.run(20_350) // the return opened at 20 200, between two of the pilot's ticks
  w.fx.paint("a", w.decks.a.position) // a frame saw it sounding
  w.seek(12_000)
  w.run(22_000)
  assert.equal(w.sounded().filter(e => e.moveId === "voz@0").length, 1)
})

test("a throw taken back during its silent capture is not counted and plays after a rewind", t => {
  const w = world(t, {lyrics: three()})
  w.run(19_700) // "on" since the landing; the Salão's return only opens at 20 000
  assert.equal(w.sounded().length, 1)
  w.decks.a.fx.moved() // what the pitch fader does to a sounding effect
  assert.equal(w.count(), "0 de 2", "nobody heard it, and from here it can no longer be armed")
  w.seek(12_000)
  w.run(22_000)
  assert.equal(w.sounded().filter(e => e.moveId === "voz@0").length, 2)
  assert.equal(w.count(), "1 de 3")
})

test("a cue past a move's arm window stops the pauta counting down to it", t => {
  const w = world(t, {lyrics: three()})
  w.run(10_000)
  w.seek(19_000) // the send would open at 19 750; Auto arms throws until two beats before
  w.run(19_400)
  assert.equal(w.pauta().find(item => item.id === "voz@0").state, "past")
  w.run(22_000)
  assert.equal(w.sounded().length, 0)
})

// A record whose every look at the PCM costs 3 ms: a long record is slow to measure.
async function coldRecord(t, id, costMs = 3) {
  t.mock.method(globalThis, "fetch", async () => new Response(new Uint8Array(1)))
  const pcm = new Float32Array(44_100 * 60), state = {reads: 0}
  await loadPeaks(id, "/record", {decodeAudioData: async () => ({sampleRate: 44_100, duration: 60, numberOfChannels: 1,
    getChannelData: () => {
      state.reads++
      for (const until = performance.now() + costMs; performance.now() < until;);
      return pcm
    }})})
  return state
}
// Twelve windows a plan must measure before it keeps its audio-only move. The record is
// silent, so none has warmth to add; `shift` asks other windows, as an edit or a marker does.
const WINDOWS = 12
const measured = (calorEligible, shift = 0, windows = WINDOWS) => Array.from({length: windows}, (_, i) => calorEligible(i * 700 + shift, i * 700 + 1_500 + shift))
  .every(warm => !warm)
const edited = settings => settings.effects.eco?.amount ? 7 : 0

test("cold signal measurements wait their turn instead of holding the pilot's tick", async t => {
  const record = await coldRecord(t, "cold-record")
  const w = world(t, {level: "alta", compose: ({calorEligible}) => calorEligible && measured(calorEligible) ? [block("jato", 100_000, 104_000)] : []})
  w.decks.a.trackId = "cold-record"
  record.reads = 0
  const roteiro = () => w.fx.wave("a").roteiro.map(move => move.kind) // what a frame or the pilot's tick asks for
  assert.deepEqual(roteiro(), [], "Auto keeps the arrangement it had while the record is measured")
  const held = record.reads
  assert.ok(held > 0 && held < WINDOWS, `${held} of ${WINDOWS} cold windows were measured in one go`)
  w.run(400)
  assert.ok(record.reads >= WINDOWS, "the page measured the rest in slices")
  assert.deepEqual(roteiro(), ["jato"], "the plan was made again from what was measured")
  record.reads = 0
  w.fx.setSettings(setMix(w.fx.settings(), "minGapBeats", 2))
  assert.deepEqual([roteiro(), record.reads], [["jato"], 0], "what the record answered once is not measured again")
})

test("a tuning edit that needs new measurements keeps a move that is already armed", async t => {
  await coldRecord(t, "armed-record")
  const w = world(t, {level: "alta", compose: ({calorEligible, settings}) =>
    calorEligible && measured(calorEligible, edited(settings)) ? [block("jato", 20_000, 24_000)] : []})
  w.decks.a.trackId = "armed-record"
  w.run(19_600) // armed since 18 s; its arm window closed at 19.5 s
  assert.equal(w.decks.a.fx.state("jato"), "armed")
  w.fx.setSettings(setEffect(w.fx.settings(), "eco", {amount: "muito"}))
  assert.equal(w.decks.a.fx.state("jato"), "armed")
  w.run(21_000)
  assert.deepEqual(w.events.filter(e => e.kind === "jato").map(e => e.state), ["armed", "on"])
  assert.equal(w.said(/armou Jato/).length, 1)
})

test("a marker added mid-song does not cut a measured move that is sounding", async t => {
  await coldRecord(t, "sounding-record")
  const w = world(t, {level: "alta", compose: ({calorEligible, markers}) =>
    calorEligible && measured(calorEligible, markers.length) ? [block("jato", 20_000, 28_000)] : []})
  w.decks.a.trackId = "sounding-record"
  w.run(21_000)
  assert.equal(w.decks.a.fx.state("jato"), "on")
  w.tracks.a.markers = [{type: "cue", ms: 90_000}] // far from the effect: the new plan keeps the move
  w.run(22_000) // no frame in between: the pilot's own tick notices the marker
  assert.equal(w.decks.a.fx.state("jato"), "on")
})

test("a move that starts sounding while the plan is measured again still pays its slot", async t => {
  await coldRecord(t, "paying-record")
  const w = world(t, {level: "alta", compose: ({calorEligible, markers}) =>
    calorEligible && measured(calorEligible, markers.length) ? [block("jato", 20_000, 24_000), block("phaser", 60_000, 64_000)] : []})
  w.decks.a.trackId = "paying-record"
  w.run(19_800)
  assert.equal(w.decks.a.fx.state("jato"), "armed")
  w.tracks.a.markers = [{type: "cue", ms: 90_000}]
  w.fx.pauta("a", 19_800) // a frame sees the marker and the measuring starts
  w.run(26_000)
  assert.deepEqual([w.sounded().map(e => e.kind), w.count()], [["jato"], "1 de 2"])
})

test("a record still arriving is not shown as a refusal", t => {
  const w = world(t, {level: "alta", compose: () => []})
  Object.assign(w.tracks.a, {id: "arriving-record", transcribed: true, beats: Array.from({length: 480}, (_, i) => i * 500)})
  w.decks.a.trackId = "arriving-record"
  w.decks.a.loadToken++
  w.run(500)
  const feed = w.ids["dj-fxfeed-a"]
  assert.match(feed.textContent, /aguardando o áudio/)
  assert.equal(feed.dataset.tone, "auto")
})

test("the load notice and a level change announce the measured roteiro, once", async t => {
  await coldRecord(t, "notice-record")
  // Without the signal two beds look possible; measured, one is.
  const w = world(t, {level: "alta", compose: ({calorEligible, settings}) =>
    !calorEligible ? [block("phaser", 100_000, 104_000), block("jato", 120_000, 124_000)]
      : measured(calorEligible, settings.level === "media" ? 7 : 0) ? [block("jato", 120_000, 124_000)] : []})
  const said = w.said(/deck A: roteiro com/).length // what Auto said of the record before its audio
  w.decks.a.trackId = "notice-record" // decoded earlier tonight: the audio is there at the load
  w.run(2_000)
  assert.deepEqual(w.said(/deck A: roteiro com/).slice(said).map(text => /\d+ na banda/.exec(text)?.[0]), ["1 na banda"])
  w.sense("media")
  w.run(3_000)
  assert.deepEqual(w.said(/deck A .*roteiro desta faixa/).map(text => /\d+ na banda/.exec(text)?.[0]), ["1 na banda"])
})

test("a level change that needs new measurements arms nothing from the plan it replaces", async t => {
  await coldRecord(t, "level-record")
  // Média has no bed here, and says so only after a long measuring.
  const w = world(t, {level: "alta", compose: ({calorEligible, settings}) => {
    if (!calorEligible) return []
    return settings.level === "alta" ? (measured(calorEligible) ? [block("jato", 20_000, 24_000)] : []) : (measured(calorEligible, 7, 80), [])
  }})
  w.decks.a.trackId = "level-record"
  w.run(17_950) // the Jato's arm window opens at 18 s, on the pilot's next tick
  w.sense("media") // the measuring spans that tick
  w.run(22_000)
  assert.deepEqual(w.events.filter(e => e.kind === "jato"), [])
  assert.deepEqual(w.said(/armou Jato/), [])
})

test("an effect the DJ switches off lets go of its armed move at once", async t => {
  await coldRecord(t, "off-record")
  const w = world(t, {level: "alta", compose: ({calorEligible, settings}) =>
    calorEligible && measured(calorEligible, settings.effects.jato ? 7 : 0) && settings.effects.jato?.on !== false ? [block("jato", 20_000, 24_000)] : []})
  w.decks.a.trackId = "off-record"
  w.run(19_600)
  assert.equal(w.decks.a.fx.state("jato"), "armed")
  w.fx.setSettings(setEffect(w.fx.settings(), "jato", {on: false}))
  assert.equal(w.decks.a.fx.state("jato"), "off")
  w.run(22_000)
  assert.deepEqual(w.sounded(), [])
})

test("a timing change is still owed when a tuning edit replaces its measuring", async t => {
  await coldRecord(t, "owed-record")
  const w = world(t, {level: "alta", compose: ({calorEligible, markers, settings, protectedWindows}) => {
    // As in the planner, a marked section is a protected chorus: no bed lies under it.
    for (const {ms} of markers) protectedWindows?.push([ms, ms + 8_000, true])
    return calorEligible && measured(calorEligible, markers.length * 3 + edited(settings)) && !markers.length ? [block("jato", 20_000, 28_000)] : []
  }})
  w.decks.a.trackId = "owed-record"
  w.run(21_000)
  assert.equal(w.decks.a.fx.state("jato"), "on")
  w.tracks.a.markers = [{type: "cue", ms: 21_500}] // the new timing has no bed here: a chorus comes in
  w.fx.pauta("a", 21_000) // a frame sees the marker and the measuring starts
  w.fx.setSettings(setEffect(w.fx.settings(), "eco", {amount: "muito"})) // and an edit replaces it
  w.run(22_000)
  assert.equal(w.decks.a.fx.state("jato"), "off", "the bed that left the roteiro is released")
})

test("a record loaded while the last one is measured stops that measuring", async t => {
  const first = await coldRecord(t, "ejected-record")
  await coldRecord(t, "next-record", 0)
  let seed = 1
  const w = world(t, {level: "alta", seeds: () => seed, compose: ({calorEligible, seed}) =>
    calorEligible && measured(calorEligible) ? [block("jato", 100_000 + seed, 104_000)] : []})
  w.decks.a.trackId = "ejected-record"
  w.fx.wave("a")
  seed = 2
  w.decks.a.trackId = "next-record"
  w.decks.a.loadToken++
  const before = first.reads
  t.mock.timers.tick(1) // the old slice runs before any frame saw the new load
  w.run(400)
  assert.deepEqual(w.fx.wave("a").roteiro.map(move => move.fromMs), [100_002])
  assert.ok(first.reads - before <= 4, `${first.reads - before} more looks at the ejected record`)
})

// The skip key on the real pauta over the real engine. Jato and Phaser have no pad here,
// as on the booth: the key is the only hand that can reach them.
function skipKey(t, w) {
  const doc = fakeDocument()
  const root = doc.add("pauta", {}, [doc.el({"data-lane": "banda"}), doc.el({"data-pauta-empty": ""})])
  const pauta = mountPauta({root, fx: w.fx, d: "a"})
  t.after(() => pauta.destroy())
  return () => {
    pauta.paint(w.decks.a.position)
    return pauta.skipNext()
  }
}

test("the skip key lets go of the move Auto holds armed, and the one after it still plays", t => {
  const held = block("jato", 20_000, 24_000), after = block("phaser", 26_000, 30_000)
  const w = world(t, {compose: () => [held, after]}), skip = skipKey(t, w)
  w.run(19_600)
  assert.equal(w.decks.a.fx.state("jato"), "armed")
  assert.equal(w.count(), "0 de 2")

  assert.equal(skip(), true)
  assert.equal(w.decks.a.fx.state("jato"), "off", "the engine lets the armed move go")
  assert.equal(w.ids["dj-fxfeed-a"].textContent, "Jato saiu do roteiro")
  assert.equal(w.pauta().find(item => item.id === held.id).state, "skipped")
  assert.equal(w.count(), "0 de 1")
  assert.equal(w.fx.pauta("a", 19_600).ahead.atMs, after.fromMs, "the readout moves on to the move that will play")

  w.run(27_000)
  assert.deepEqual(w.sounded().map(e => e.moveId), [after.id], "the skipped move never sounds; the next one does")
  assert.equal(skip(), false, "a move already sounding is not the key's to take")
  assert.equal(w.decks.a.fx.state("phaser"), "on")
  assert.equal(w.count(), "1 de 1")
})

test("with nothing armed, the skip key still takes out the next move", t => {
  const next = block("jato", 20_000, 24_000), after = block("phaser", 26_000, 30_000)
  const w = world(t, {compose: () => [next, after]}), skip = skipKey(t, w)
  w.run(17_000)
  assert.equal(w.decks.a.fx.state("jato"), "off")

  assert.equal(skip(), true)
  assert.equal(w.ids["dj-fxfeed-a"].textContent, "Jato saiu do roteiro")
  w.run(27_000)
  assert.deepEqual(w.sounded().map(e => e.moveId), [after.id])
  assert.equal(w.count(), "1 de 1")
})

test("the skip key leaves a throw whose capture already runs and takes the move after it", t => {
  const after = block("jato", 24_000, 28_000)
  const w = world(t, {lyrics: three(), compose: args => [...planRoteiro(args), after]}), skip = skipKey(t, w)
  w.run(19_700) // "on" since the landing; the Salão's return only opens at 20 000
  assert.equal(w.pauta().find(item => item.id === "voz@0").state, "armed", "the pauta still counts down to it")

  assert.equal(skip(), true)
  assert.equal(w.ids["dj-fxfeed-a"].textContent, "Jato saiu do roteiro")
  assert.equal(w.decks.a.fx.state("salao"), "on")
  w.run(25_000)
  assert.deepEqual(w.sounded().map(e => e.moveId), ["voz@0"])
})

// The decision panel of the real pauta over the real engine: a chip opens it.
function decisionPanel(t, w) {
  const doc = fakeDocument()
  const action = doc.el({"data-decision-action": ""}), body = doc.el({"data-decision-body": ""})
  const panel = doc.el({"data-decision-panel": ""}, [doc.el({"data-decision-title": ""}), body, action, doc.el({"data-decision-close": ""})])
  panel.showPopover = panel.hidePopover = () => {}
  body.replaceChildren = () => {}
  const lanes = ["voz", "banda"].map(name => doc.el({"data-lane": name}))
  const root = doc.add("pauta", {}, [...lanes, panel, doc.el({"data-pauta-empty": ""})])
  const pauta = mountPauta({root, fx: w.fx, d: "a"})
  t.after(() => pauta.destroy())
  return {action, open(id) {
    pauta.paint(w.decks.a.position)
    lanes.flatMap(lane => lane.children).find(chip => chip.dataset.id === id).click()
  }}
}

test("the decision panel takes out a move Auto holds armed, and offers to stop it once its capture runs", t => {
  const bed = block("jato", 24_000, 28_000)
  const w = world(t, {lyrics: three(), compose: args => [...planRoteiro(args), bed]}), panel = decisionPanel(t, w)
  w.run(18_000)
  assert.equal(w.decks.a.fx.state("salao"), "armed")
  panel.open("voz@0")
  assert.deepEqual([panel.action.hidden, panel.action.textContent], [false, "Retirar do roteiro"])
  w.run(19_700) // "on" since the landing; the Salão's return only opens at 20 000
  panel.open("voz@0")
  assert.deepEqual([panel.action.hidden, panel.action.textContent], [false, "Parar agora"], "a capture already running is stopped, no longer taken out")

  w.run(23_400)
  assert.equal(w.decks.a.fx.state("jato"), "armed")
  panel.open(bed.id)
  assert.equal(panel.action.hidden, false)
  panel.action.click()
  assert.equal(w.decks.a.fx.state("jato"), "off", "the engine lets the armed move go")
  assert.equal(w.ids["dj-fxfeed-a"].textContent, "Jato saiu do roteiro")
  w.run(29_000)
  assert.deepEqual(w.sounded().map(e => e.moveId), ["voz@0"], "the move the DJ took out never sounds")
})

// Most kinds have no pad: the panel's "Parar agora" is the second press they never had.
test("“Parar agora” stops the one sounding effect as its pad would, and the move stays played", t => {
  const bed = block("queda", 24_000, 28_000)
  const w = world(t, {lyrics: three(), compose: args => [...planRoteiro(args), bed]}), panel = decisionPanel(t, w)
  w.run(25_000)
  assert.equal(w.decks.a.fx.state("queda"), "on")
  const played = w.count()
  panel.open(bed.id)
  assert.deepEqual([panel.action.hidden, panel.action.textContent], [false, "Parar agora"])
  panel.action.click()
  assert.deepEqual(w.events.filter(e => e.kind === "queda").map(e => [e.state, e.reason ?? null]),
    [["armed", null], ["on", null], ["off", "hand"]], "the engine's own cancel, as a hand on a pad")
  assert.equal(w.ids["dj-fxfeed-a"].textContent, `${FX_NAMES.queda} cancelado`)
  assert.equal(w.count(), played, "what sounded stays counted")
  assert.equal(w.pauta().find(item => item.id === bed.id)?.state ?? "past", "past", "and is not offered again")
  assert.equal(w.decks.a.playing, true, "the record keeps playing")
  w.run(41_000)
  assert.equal(w.sounded().filter(e => e.kind === "queda").length, 1, "Auto does not play the stopped move again")
  assert.ok(w.sounded().some(e => e.moveId === "voz@1"), "and goes on with the roteiro")
})

test("“Parar agora” on a capture that has not sounded yet takes the move out, as a press on its pad does", t => {
  const w = world(t, {lyrics: three()}), panel = decisionPanel(t, w)
  w.run(19_700) // "on" since the landing; the Salão's return only opens at 20 000
  const {kind} = w.sounded().find(e => e.moveId === "voz@0")
  panel.open("voz@0")
  panel.action.click()
  assert.equal(w.decks.a.fx.state(kind), "off")
  assert.equal(w.ids["dj-fxfeed-a"].textContent, `${FX_NAMES[kind]} cancelado`)
  assert.equal(w.pauta().find(item => item.id === "voz@0").state, "skipped", "nothing reached the room: the count is not charged")
  assert.equal(w.count(), "0 de 2")
})

test("a pad's own effect, sounding, gets the same “Parar agora” as its second press", t => {
  const w = world(t, {lyrics: three(), auto: "off"}), panel = decisionPanel(t, w)
  w.run(18_000)
  w.ids["dj-throw-a-salao"].click()
  w.run(20_300)
  assert.equal(w.decks.a.fx.state("salao"), "on")
  panel.open("mao:salao")
  assert.deepEqual([panel.action.hidden, panel.action.textContent], [false, "Parar agora"])
  panel.action.click()
  assert.equal(w.decks.a.fx.state("salao"), "off")
  assert.equal(w.ids["dj-fxfeed-a"].textContent, "Salão cancelado")
})

test("switching Auto off names the effects it takes back on each deck, and says nothing when it held none", t => {
  const bed = block("queda", 24_000, 28_000), next = block("jato", 28_000, 32_000)
  const w = world(t, {compose: () => [bed, next]})
  const feed = w.ids["dj-fxfeed-a"], toggle = w.ids["dj-fxauto"]
  w.run(10_000)
  toggle.click()
  assert.doesNotMatch(feed.textContent, /cancelad/, "with nothing armed or sounding the toggle has nothing to report")
  toggle.click()
  w.run(26_500)
  assert.deepEqual([w.decks.a.fx.state("queda"), w.decks.a.fx.state("jato")], ["on", "armed"])
  toggle.click()
  assert.deepEqual([w.decks.a.fx.state("queda"), w.decks.a.fx.state("jato")], ["off", "off"])
  assert.equal(feed.textContent, `Auto desligado: ${FX_NAMES.queda} e ${FX_NAMES.jato} cancelados`)
  assert.equal(feed.dataset.tone, "auto")
  assert.doesNotMatch(w.ids["dj-fxfeed-b"].textContent, /desligado/, "the other deck had nothing to lose")

  // Back on inside the next move's window, Auto arms it again; one effect reads in the singular, as a pad's cancel.
  toggle.click()
  w.run(26_900)
  assert.equal(w.decks.a.fx.state("jato"), "armed")
  toggle.click()
  assert.equal(feed.textContent, `Auto desligado: ${FX_NAMES.jato} cancelado`)
})

// New timing for a record already playing: a transcription that ends, a beat grid, a first
// cue. A move that sounds answers only to what that timing says of the voice under the
// rest of it; anything else rings out as it was armed.
test("lyric lines re-timed a little leave a ringing return to finish its rest", t => {
  const w = world(t, {lyrics: three()})
  w.run(20_600) // voz@0 rings in its rest, 20 000–21 500
  const {kind} = w.sounded().find(e => e.moveId === "voz@0")
  assert.equal(w.decks.a.fx.state(kind), "on")
  w.tracks.a.lyrics = three().map(l => ({...l, ms: l.ms + 80, end_ms: l.end_ms + 80, voice_end_ms: l.voice_end_ms + 80}))
  w.run(22_000)
  assert.deepEqual(w.events.filter(e => e.kind === kind && e.state === "off").map(e => e.reason), ["done"])
  assert.deepEqual(w.said(/antes do fim/), [])
  assert.equal(w.count(), "1 de 3", "it played: the re-timed line is not owed a second return")
})

test("a first cue marked off the bar leaves a sounding band block to reach its downbeat", t => {
  // The band's grid follows the record's first mark: the same block, 130 ms on, is another move.
  const w = world(t, {lyrics: three(), compose: args => {
    const shift = args.gridPhaseMs % 2_000
    return [...planRoteiro(args), block("queda", 30_000 + shift, 32_000 + shift)]
  }})
  w.run(30_100)
  assert.equal(w.decks.a.fx.state("queda"), "on")
  w.tracks.a.markers = [{type: "cue", ms: 30_130}]
  w.run(33_000)
  assert.deepEqual(w.events.filter(e => e.kind === "queda").map(e => [e.state, e.moveId, e.reason ?? null]),
    [["armed", "queda@32000", null], ["on", "queda@32000", null], ["off", "queda@32000", "done"]])
  assert.deepEqual(w.said(/antes do fim/), [])
})

test("a sung line arriving under a sounding band block takes it back, and the feed says why once", t => {
  const bed = block("queda", 24_000, 28_000)
  // As the planner does: a block is in the roteiro only while no protected window lies under it.
  const w = world(t, {lyrics: three(), compose: args => {
    const plan = planRoteiro(args)
    return args.protectedWindows?.some(([from, to]) => from < bed.tailMs && to > bed.fromMs) ? plan : [...plan, bed]
  }})
  w.run(25_000)
  assert.equal(w.decks.a.fx.state("queda"), "on")
  const [first, ...later] = three()
  w.tracks.a.lyrics = [first, line(26_000, 27_500, 500, "entrada nova"), ...later]
  w.run(25_500)
  assert.equal(w.decks.a.fx.state("queda"), "off")
  w.run(29_000)
  assert.deepEqual(w.said(/antes do fim/), [`deck A · Auto encerrou ${FX_NAMES.queda} antes do fim: a voz entra neste trecho`])
  assert.equal(w.sounded().filter(e => e.kind === "queda").length, 1)
})

test("a vocal cue confirmed under a sounding band block takes it back", t => {
  const bed = block("queda", 24_000, 28_000)
  // As the planner's measured phrases do: the block leaves the roteiro once a vocal cue is marked.
  const w = world(t, {lyrics: three(), compose: args =>
    args.markers?.some(m => m.type === "vocal") ? planRoteiro(args) : [...planRoteiro(args), bed]})
  w.run(25_000)
  assert.equal(w.decks.a.fx.state("queda"), "on")
  w.tracks.a.markers = [...(w.tracks.a.markers ?? []), {type: "vocal", ms: 26_000}]
  w.run(25_500)
  assert.equal(w.decks.a.fx.state("queda"), "off")
  assert.deepEqual(w.said(/antes do fim/), [`deck A · Auto encerrou ${FX_NAMES.queda} antes do fim: a voz entra neste trecho`])
})

// A verse room sounds over the voice by design: new timing ends it only with a chorus under it.
const stanza = () => [line(14_400, 17_000, 1_200, "first image"), line(18_200, 22_000, 1_000, "second image"),
  line(23_400, 27_900, 300, "third image"), line(28_200, 31_000, 1_000, "the refrain"), line(32_000, 35_000, 5_000, "the refrain")]
const vocal = {type: "vocal", ms: 18_200}
for (const [what, before, learn, left] of [
  ["a cue marked elsewhere", [], w => { w.tracks.a.markers = [{type: "cue", source: "manual", ms: 90_000}] }, "done"],
  ["a cue marked elsewhere, with a vocal cue already on the verse,", [vocal], w => { w.tracks.a.markers = [vocal, {type: "cue", source: "manual", ms: 90_000}] }, "done"],
  ["the same lyrics sent again by a reconnect", [], w => { w.tracks.a.lyrics = stanza() }, "done"],
  ["a chorus marked inside it", [], w => { w.tracks.a.markers = [{type: "cue", source: "manual", role: "chorus", ms: 24_000}] }, "hand"]]) {
  test(`${what} ${left === "done" ? "leaves a sounding verse room to its last line" : "ends a sounding verse room"}`, t => {
    const w = world(t, {lyrics: stanza(), markers: before, level: "media", seed: 13})
    w.run(20_000)
    assert.ok(w.sounded().some(e => e.moveId === "verso@0"), "the verse room sounds")
    learn(w)
    w.run(28_500)
    assert.deepEqual(w.events.filter(e => e.moveId === "verso@0" && e.state === "off").map(e => e.reason), [left])
    assert.equal(w.said(/antes do fim/).length, left === "done" ? 0 : 1)
  })
}

// What a return may ring into is its rest: the measured pause, up to the next voice.
for (const [learned, lyrics] of [
  ["a pickup transcribed inside the rest", first => [first, line(21_500, 23_500, 0, "a new pickup")]],
  ["a shorter measured rest", first => [{...first, gap_ms: 1_200}]],
  ["a rest too short for any return", first => [{...first, gap_ms: 300}]]]) {
  test(`${learned} takes a ringing return back before the voice`, t => {
    const first = line(18_000, 20_000, 4_200, "first sung phrase")
    const w = world(t, {lyrics: [first]})
    w.run(20_600)
    const {kind} = w.sounded().find(e => e.moveId === "voz@0")
    assert.equal(w.decks.a.fx.state(kind), "on")
    w.tracks.a.lyrics = lyrics(first)
    w.run(21_100)
    assert.equal(w.decks.a.fx.state(kind), "off")
    assert.equal(w.said(/antes do fim: a voz entra neste trecho/).length, 1)
  })
}
