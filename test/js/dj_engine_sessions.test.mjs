// Random nights on the REAL engine: nine short records in order, AUTO on, the next one armed
// whenever a record takes the floor, and a DJ who fires, regrets, jogs, jumps and loads at any
// moment. Two rules hold whatever the hands do: the room is never silent for longer than the
// longest pause a set asks for, and a record that has settled on air plays at rest.
// ENGINE_SESSIONS=300 node --test test/js/dj_engine_sessions.test.mjs plays more of them;
// ENGINE_SEED=65 replays one and prints what the DJ did.
import assert from "node:assert/strict"
import test from "node:test"
import {engineRig} from "./support/sim_rig.mjs"
import {SimNode} from "./support/sim_audio.mjs"
import {decode} from "./support/decoded_records.mjs"
import {loadPeaks} from "../../assets/js/dj/waveform.js"

const LENGTH_S = 30, GAP_MS = 3_000, TICK_MS = 10
const SESSIONS = Number(process.env.ENGINE_SESSIONS) || 120
const FIRST = Number(process.env.ENGINE_FIRST) || 1
const SEEDS = process.env.ENGINE_SEED ? [Number(process.env.ENGINE_SEED)] : Array.from({length: SESSIONS}, (_, i) => FIRST + i)
const TYPES = ["cut", "fade", "crossfade", "echo", "filter", "bass_swap", "brake", "lowpass", "spinback", "transform"]

const SCRATCH = ["scratch_cut", "spinback", "chirp", "transform", "scribble"]
const DECODED = [...TYPES, "scratch_cut", "chirp", "scribble"]
const starts = new Map()
let entries = 0, handOvers = 0, lateOnes = 0

function countStart({type, mode}) {
  const key = `${type}/${mode}`
  starts.set(key, (starts.get(key) ?? 0) + 1)
}

function scratchWorklet(t) {
  globalThis.AudioWorkletNode = class extends SimNode {
    constructor(ctx) {
      super(ctx, "worklet")
      let timer
      this.port = {close: () => clearTimeout(timer), postMessage: m => {
        if (["pattern", "scrub", "stop"].includes(m.type)) clearTimeout(timer)
        if (m.type !== "pattern" || m.token == null) return
        timer = setTimeout(() => this.port.onmessage?.({data: {type: "finished", token: m.token}}),
          Math.max(0, Math.ceil((m.end - ctx.currentTime) * 1000)))
      }}
    }
  }
  t.after(() => { delete globalThis.AudioWorkletNode })
}

function dice(seed) {
  let x = Math.imul(seed, 0x9e3779b9) >>> 0 || 1
  const next = () => { x ^= x << 13; x ^= x >>> 17; x ^= x << 5; return (x >>> 0) / 2 ** 32 }
  return {next, pick: list => list[Math.floor(next() * list.length)]}
}

async function night(t, seed, decoded = false) {
  if (decoded) scratchWorklet(t)
  const types = decoded ? DECODED : TYPES
  const {next, pick} = dice(seed), said = [], plans = {}, waiting = []
  let engine, armed = null, over = false, pendingLoad = null
  const record = n => ({id: decoded ? `d${seed}:${n}` : `r${n}`, src: `r${n}`, title: `r${n}`, duration_ms: LENGTH_S * 1000, bpm: 90 + n * 5, markers: []})
  const after = id => Number(id.slice(decoded ? id.indexOf(":") + 1 : 1)) % 9 + 1
  const plan = () => {
    const type = pick(types), late = LENGTH_S * 1000
    return pick([
      {type, enabled: true, from_ms: late - pick([8_000, 12_000]), to_ms: pick([0, 1_200, 4_000]), reason: "tempo"},
      {type: pick(["echo", "fade", "cut"]), enabled: true, breather: true, from_ms: late - 6_000, to_ms: 0, gap_ms: GAP_MS},
      null,
    ])
  }
  // What console.js does with a hint: a busy deck keeps it waiting for the next tick.
  const prepare = track => loadPeaks(track.id, track.src, rig.ctx).catch(() => {})
  const load = (deck, track, options) => {
    const result = engine.loadDeck(deck, track, options)
    if (decoded && result === true) prepare(track)
    return result
  }
  const arm = hint => {
    const deck = engine.armHint(hint)
    if (decoded && deck) prepare(hint.track)
    armed = deck === false ? hint : null
  }
  const follow = id => waiting.push({at: Date.now() + 30, hint: {track: record(after(id)), transition: plans[id] ??= plan(), source_track_id: id}})
  const rig = await engineRig(t, {
    deckStarted: e => follow(e.trackId),
    transitionStarted: e => { if (decoded) countStart(e); follow(e.toTrackId) },
    transitionCancelled: e => follow(e.trackId),
    trackEnded: () => { over = true },
    // The server skips a file that does not open: the next record starts on the other deck,
    // or is armed in its place.
    deckError: e => {
      const instead = record(after(e.trackId))
      if (e.wasPlaying) pendingLoad = {deck: e.deck === "a" ? "b" : "a", track: instead}
      else if (live().trackId) waiting.push({at: Date.now() + 30, hint: {track: instead, transition: null, source_track_id: live().trackId}})
    },
    deckFreed: () => armed && arm(armed),
  })
  engine = rig.engine
  if (decoded) decode(t, rig.ctx)
  let frame = null // the page paints: the crossfader's mirror follows its glide
  globalThis.requestAnimationFrame = fn => { frame = fn; return 1 }
  globalThis.cancelAnimationFrame = () => { frame = null }
  for (const el of [rig.a, rig.b]) {
    el.duration = LENGTH_S
    // As in the HTML spec: PLAY on an element that reached its end starts it over.
    const play = el.play
    el.play = () => { if (el.currentTime >= el.duration) el.currentTime = 0; return play.call(el) }
  }

  let silent = 0, settled = 0, settledOn = null, hand = false, broken = null
  const live = () => engine.decks[engine.snapshot().activeDeck], idle = () => engine.decks[live().id === "a" ? "b" : "a"]
  const check = () => {
    const snap = engine.snapshot(), deck = live(), heard = engine.programDeck()
    silent = heard || hand || over ? 0 : silent + 100
    if (silent > 2 * GAP_MS) return `the room has been silent for ${silent / 1000} s`
    if (settledOn !== (settledOn = deck.trackId)) settled = 0
    settled = heard === deck.id && !hand && !snap.transitioning && !snap.breather ? settled + 100 : 0
    if (settled < 9_000) return null
    const off = [["level", deck.gain.gain.value, 1], ["dry", deck.dry.gain.value, 1], ["echo send", deck.echoSend.gain.value, 0],
      ["bass", deck.bass.gain.value, 0], ["high-pass", deck.hpf.frequency.value / 20_000, 10 / 20_000], ["low-pass", deck.lpf.frequency.value / 20_000, 1]]
      .filter(([, value, rest]) => Math.abs(value - rest) > .03)
    return off.length ? `${deck.trackId} has been alone on air for 9 s with ${off.map(([name, value]) => `${name} ${value.toFixed(2)}`)}` : null
  }
  const run = async ms => {
    for (let at = 0; at < ms && !broken; at += TICK_MS) {
      for (const el of [rig.a, rig.b]) {
        if (el.paused || el.ended) continue
        el.currentTime = Math.min(el.currentTime + el.playbackRate * TICK_MS / 1000, LENGTH_S)
        if (el.currentTime < LENGTH_S) continue
        el.ended = el.paused = true
        el.dispatchEvent(new Event("ended"))
      }
      if (decoded && (engine.decks.a.entry || engine.decks.b.entry)) entries++
      rig.ctx.advance(TICK_MS / 1000)
      t.mock.timers.tick(TICK_MS)
      for (let i = 0; i < 6; i++) await null
      // A drop or breather can start and be cancelled between two paints
      // (9662, 9762, 271228238). Those ticks were not time alone at rest.
      if (settled && engine.snapshot().transitioning) settled = 0
      if (at % 100) continue
      const paint = frame
      frame = null
      paint?.(performance.now())
      for (const el of [rig.a, rig.b]) if (!el.paused) el.dispatchEvent(new Event("timeupdate"))
      if (armed) arm(armed)
      if (pendingLoad && load(pendingLoad.deck, pendingLoad.track, {autoplay: true})) pendingLoad = null
      while (waiting[0]?.at <= Date.now()) arm(waiting.shift().hint)
      broken = check()
    }
  }

  // The booth said the set ran out (nothing could be armed in time): the DJ starts the next.
  const resume = () => {
    over = false
    load(idle().id, record(after(live().trackId)), {autoplay: true})
  }

  // Each hand does one thing; the ones that hold something return how to let go.
  const HANDS = {
    wait: () => {}, listen: () => {},
    fire: () => { engine.fireManual(pick(types)) },
    fireAgain: () => { engine.fireManual(pick(types)) },
    now: () => { engine.fireHint() },
    cancel: () => { engine.cancelTransition() },
    later: () => { const {breather, breatherTail} = engine.snapshot(); if (!breather && !breatherTail) engine.postponeFire(10_000) }, // in the pause, W asks for silence
    jump: () => { engine.cueTo(live().id, pick([2, 8, 15, 20]) * 1000) },
    jogLive: () => { const {id} = live(); engine.jogTouch(id, true); engine.jogTurn(id, .2); return () => engine.jogTouch(id, false) },
    jogIdle: () => { const {id} = idle(); engine.jogTouch(id, true); engine.jogTurn(id, .2); return () => engine.jogTouch(id, false) },
    cueIdle: () => { const {id} = idle(); engine.cueButton(id, true); return () => engine.cueButton(id, false) },
    sync: () => { engine.sync(pick(["a", "b"])) },
    curve: () => { engine.setCrossfaderCurve(pick(["smooth", "sharp"])) },
    length: () => { engine.setTransitionLength(pick([2, 5, 8, 12])) },
    load: () => { load(idle().id, record(1 + Math.floor(next() * 9))) },
    playOther: () => {
      const {id, trackId} = idle()
      if (!trackId || engine.decks[id].audible()) return
      engine.playPause(id)
      const other = id === "a" ? "b" : "a"
      return () => {
        if (live().id !== id) return // it ended under the hand: the fader stays with the one that sounds
        engine.setCrossfader(id === "a" ? 0 : 1)
        if (engine.decks[other].audible()) engine.playPause(other)
      }
    },
    pause: () => { const {id} = live(); if (!engine.decks[id].audible()) return; engine.playPause(id); return () => { if (!engine.programDeck() && !engine.decks[id].audible() && !engine.snapshot().breather) engine.playPause(id) } }, // they press PLAY where they pressed PAUSE
    unplug: () => { engine.setRoomOutputAvailable(false); return () => engine.setRoomOutputAvailable(true) },
    autoOff: () => { engine.setAuto(false); return () => engine.setAuto(true) },
    eject: () => { engine.eject(idle().id) },
    broken: () => { const {el, trackId} = pick([live(), idle()]); if (!trackId) return; el.error = {code: 3}; el.dispatchEvent(new Event("error")); el.error = null },
    loop: () => { const {id} = live(); engine.beatLoop(id, pick([1, 2, 4])); return () => engine.loopState(id).on && engine.loopControl(id, "toggle") },
  }
  engine.setAuto(true)
  load("a", record(1), {autoplay: true})
  await run(300)
  for (let step = 0; step < 45 && !broken; step++) {
    if (over) {
      resume()
      await run(100) // a hand starts a record and then reaches for the next control (271254424)
    }
    const name = pick(Object.keys(HANDS)), deck = live()
    said.push(`${(Date.now() / 1000 - 1).toFixed(1)}s ${name} · ${deck.id}:${deck.trackId}@${(deck.positionMs() / 1000).toFixed(1)}`)
    const release = HANDS[name]()
    hand = Boolean(release)
    await run(pick([100, 300, 900, 2_500]))
    release?.()
    hand = false
    await run(pick([200, 1_000, 4_000, 9_000]))
  }
  engine.setCrossfaderCurve("smooth")
  return broken && `${broken}\n  ${said.slice(-8).join("\n  ")}`
}

// Another DJ: no queue, both hands on the mixer, and Auto on because nobody turned it off. When
// the record the room hears runs out and another one is playing, the room hears that one. Not if
// the room had already heard it since its last PLAY: somebody took it out, and it stays out. And
// the fader never goes to a deck that plays nothing: some files are slow, some break, some hang.
// One that comes late to an empty room is heard, if the hand left the fader alone. A record the
// DJ stopped is not an ending: the fader stays.
async function handMixedNight(t, seed, decoded) {
  if (decoded) scratchWorklet(t)
  const {next, pick} = dice(seed), said = []
  const late = decoded ? pick([0, .05]) : 0 // the media element may report the end after the decoded copy
  let engine, curve = "smooth", auto = true, mine = false, active = null, taking = {}, due = null, moved = null, awaited = null, last = null, emptied = false, failing = false, broken = null, loads = 0
  const arrivals = [], known = {a: false, b: false}, shut = {a: false, b: false}, over = {a: false, b: false}
  const inUse = id => engine.decks[id].audible() || engine.decks[id].playPending
  const down = id => engine.decks[id].controls.level < .1
  const other = id => id === "a" ? "b" : "a"
  const gain = (id, pos = engine.snapshot().xfadePos) => {
    const from = id === "a" ? pos : 1 - pos // 0 = all the way on its side
    return curve === "sharp" ? Math.min(Math.max((.7 - from) / .12, 0), 1) : Math.cos(from * Math.PI / 2)
  }
  const rig = await engineRig(t, {xfadePos: ({pos, automated}) => {
    if (mine || automated || failing) return
    for (const id of ["a", "b"]) if (shut[id] && gain(id, pos) >= .1 && engine.decks[id].audible() && active !== id) {
      if (known[id]) broken ??= `the engine brought back ${id}, which had been taken out`
      if (down(id)) broken ??= `the fader went to ${id}, whose level the DJ had closed`
    }
    for (const id of ["a", "b"]) {
      if (!shut[id] && gain(id, pos) < .1) known[id] = false // no hand took it out
      if (!shut[id] || gain(id, pos) < .1) continue
      if (!engine.decks[id].audible()) moved = {id, at: Date.now() + 100}
      if (last && !emptied && media[other(id)].currentTime < LENGTH_S - .1) broken ??= `the fader went to ${id}, and ${other(id)} had not ended`
    }
  }})
  engine = rig.engine
  if (decoded) decode(t, rig.ctx)
  const media = {a: rig.a, b: rig.b}
  for (const el of [rig.a, rig.b]) {
    el.duration = LENGTH_S
    const play = el.play
    el.play = () => { if (el.currentTime >= el.duration) el.currentTime = 0; return play.call(el) }
  }
  const look = () => {
    for (const id of ["a", "b"]) {
      shut[id] = gain(id) < .1
      if (inUse(id) && !shut[id]) known[id] = true
    }
  }
  const run = async ms => {
    for (let gone = 0; gone < ms && !broken; gone += TICK_MS) {
      const heard = engine.programDeck(), {activeDeck} = engine.snapshot()
      if (activeDeck !== taking.id) taking = {id: activeDeck, at: Date.now()}
      if (Date.now() >= taking.at + 200) active = activeDeck // not the one an ending has just put on air
      if (!mine) look()
      const left = heard && other(heard)
      const waits = left && auto && !over[heard] && !engine.decks[heard].cueState && engine.decks[left].audible() && shut[left] && !known[left] && !down(left)
      for (const id of ["a", "b"]) {
        const el = media[id]
        if (el.paused || el.ended) continue
        el.currentTime = Math.min(el.currentTime + el.playbackRate * TICK_MS / 1000, LENGTH_S + late)
        if (el.currentTime < LENGTH_S + late) continue
        el.ended = el.paused = true
        el.dispatchEvent(new Event("pause"))
        el.dispatchEvent(new Event("ended"))
      }
      rig.ctx.advance(TICK_MS / 1000)
      t.mock.timers.tick(TICK_MS)
      for (const id of ["a", "b"]) over[id] = media[id].currentTime >= LENGTH_S && !engine.decks[id].entry
      if (heard) { last = heard; emptied = false }
      if (last && over[last]) emptied = true
      if (heard && auto && (active === left || !known[left]) && over[heard] && !engine.decks[heard].audible() && !down(heard) &&
          engine.decks[left].playPending && shut[left]) awaited = left
      if (waits && over[heard] && !engine.loopState(heard).on) {
        due = {id: left, at: Date.now() + 100}
        if (activeDeck === heard) handOvers++
      }
      for (let i = 0; i < 6; i++) await null
      for (const el of [rig.a, rig.b]) if (!el.paused && gone % 100 === 0) el.dispatchEvent(new Event("timeupdate"))
      for (const file of arrivals) {
        if (Date.now() < file.at) continue
        file.at = Infinity
        if (engine.decks[file.id].loadToken !== file.load) continue
        if (file.breaks) media[file.id].error = {code: 2}
        else media[file.id].readyState = 4
        failing = file.breaks // a failure gives the room back to whatever still plays
        media[file.id].dispatchEvent(new Event(file.breaks ? "error" : "canplay"))
        failing = false
        if (!file.breaks && awaited === file.id && inUse(file.id) && !engine.decks[other(file.id)].audible()) {
          due = {id: file.id, at: Date.now() + 100}
          lateOnes++
        }
      }
      if (moved && Date.now() >= moved.at) {
        if (!engine.decks[moved.id].audible()) broken ??= `the fader went to ${moved.id}, which plays nothing`
        moved = null
      }
      if (!due || Date.now() < due.at) continue
      if (engine.decks[due.id].audible() && !down(due.id) && engine.programDeck() !== due.id) broken ??= `${due.id} plays, the other record is over and the room hears nothing`
      due = null
    }
  }
  const slide = async (...way) => {
    for (const pos of way) {
      look() // a record may have started since the last tick
      due = awaited = null
      mine = true
      engine.setCrossfader(pos)
      mine = false
      look()
      await run(100)
    }
  }
  const start = async id => {
    if (engine.decks[id].audible() || !engine.decks[id].trackId) return
    engine.playPause(id)
    active = id // the DJ put it there
    taking = {id, at: 0}
    known[id] = false
    awaited = null
    await run(20)
  }
  const load = (id, slow) => {
    if (inUse(id)) return
    Object.assign(media[id], {error: null, readyState: slow ? 0 : 4})
    const n = 1 + Math.floor(next() * 9), track = {id: decoded ? `h${seed}:${++loads}` : `h${n}`, src: `r${n}`, title: `h${n}`, duration_ms: LENGTH_S * 1000, bpm: 90 + n * 5, markers: []}
    if (engine.loadDeck(id, track, {atMs: pick([0, 0, 12_000])}) === true && decoded && !slow) loadPeaks(track.id, track.src, rig.ctx).catch(() => {})
  }
  const hear = () => engine.programDeck() ?? pick(["a", "b"])
  const HANDS = {
    listen: () => run(pick([2_000, 6_000, 12_000])),
    start: () => start(other(hear())),
    again: async () => { const id = hear(); if (engine.decks[id].audible()) engine.playPause(id); await run(pick([100, 700])); await start(id) },
    cue: async () => { const id = hear(); engine.cueButton(id, true); await run(100); engine.cueButton(id, false); await start(id) },
    across: () => slide(...pick([[.5], [.25, .5, .75], []]), hear() === "a" ? 1 : 0),
    peek: () => { const at = engine.snapshot().xfadePos; return slide(pick([.25, .5, .75]), at) },
    stop: () => { const id = other(hear()); if (engine.decks[id].audible()) engine.playPause(id) },
    load: () => load(other(hear())),
    slowFile: async () => {
      const id = other(hear())
      if (inUse(id)) return
      load(id, true)
      if (engine.decks[other(id)].audible() && next() < .5) engine.cueTo(other(id), (LENGTH_S - 1) * 1000) // it may not last
      arrivals.push({id, load: engine.decks[id].loadToken, at: Date.now() + pick([400, 3_000, Infinity]), breaks: next() < .3})
      await start(id)
    },
    level: () => { const id = other(hear()); engine.setDeckLevel(id, down(id) ? 1 : 0) },
    platter: async () => { const id = other(hear()); engine.jogTouch(id, true); await run(300); engine.jogTouch(id, false) },
    pad: async () => { // it opens the fader for a moment and gives it back as it was
      const id = other(hear())
      if (!engine.startAutoScratch(id, "baby").ok) return
      mine = true
      await run(pick([100, 400]))
      engine.stopAutoScratch(id)
      mine = false
    },
    curve: () => { mine = true; engine.setCrossfaderCurve(curve = pick(["smooth", "sharp"])); mine = false },
    autoOff: async () => { engine.setAuto(auto = false); await run(1_000); engine.setAuto(auto = true) },
  }
  engine.setAuto(true)
  load("a")
  load("b")
  await slide(0)
  await start("a")
  for (let step = 0; step < 60 && !broken; step++) {
    if (!engine.decks.a.audible() && !engine.decks.b.audible()) {
      const id = shut.a ? "b" : "a", slow = ["a", "b"].find(side => engine.decks[side].playPending)
      if (slow && next() < .5) { // PLAY again, in case it helps, and wait a little more
        said.push(`${(Date.now() / 1000 - 1).toFixed(1)}s PLAY twice on ${slow}, which is loading`)
        for (let i = 0; i < 2; i++) engine.playPause(slow)
        await run(pick([200, 1_000, 4_000]))
        continue
      }
      for (const side of ["a", "b"]) if (engine.decks[side].playPending) engine.playPause(side) // enough waiting
      load(id)
      engine.setDeckLevel(id, 1)
      await start(id)
    }
    const name = pick(Object.keys(HANDS)), {activeDeck, xfadePos} = engine.snapshot()
    said.push(`${(Date.now() / 1000 - 1).toFixed(1)}s ${name} · fader ${xfadePos.toFixed(2)} ${curve} · no ar ${activeDeck}, a sala ouve ${engine.programDeck()}`)
    due = moved = null // from here on the DJ is at it
    await HANDS[name]()
    await run(pick([200, 1_000, 4_000]))
  }
  engine.setCrossfaderCurve("smooth")
  return broken && `${broken}\n  ${said.slice(-9).join("\n  ")}`
}

// Exercise the interval between an audio handoff and the next display frame.
// Use an independent stream: existing night seeds must keep their gestures.
for (const [i, gesture] of ["release", "phrase", "hand", "jump", "revoke", "edge"].entries()) {
  for (const side of ["a", "b"]) for (const curve of ["sharp", "smooth"]) {
    const seed = (Number(process.env.ENGINE_SEED) || FIRST) + i
    test(`unpainted landing ${seed} ${side} ${curve} ${gesture}`, async t => {
      const {pick} = dice(seed)
      scratchWorklet(t)
      const starts = [], frames = new Map()
      const {engine, ctx, track, run} = await engineRig(t, {transitionStarted: e => starts.push(e.type)})
      decode(t, ctx)
      let serial = 0
      t.mock.method(globalThis, "requestAnimationFrame", fn => { frames.set(++serial, fn); return serial })
      t.mock.method(globalThis, "cancelAnimationFrame", id => frames.delete(id))
      const into = side === "a" ? "b" : "a"
      const entry = side === "a" ? 1 : 0
      const type = pick(SCRATCH)
      const outgoing = {...track("from-" + t.name), src: "r6"}
      const incoming = {...track("into-" + t.name), src: "r7"}
      for (const record of [outgoing, incoming]) await loadPeaks(record.id, record.src, ctx)
      engine.setCrossfaderCurve(curve)
      engine.loadDeck(side, outgoing, {autoplay: true, atMs: pick([8800, 9000, 9180])})
      engine.loadDeck(into, incoming, {atMs: 3000})
      engine.setCrossfader(1 - entry)
      await Promise.resolve()
      assert.ok(engine.fireManual(type).ok)
      await Promise.resolve()
      for (let ms = 0; !starts.length && ms < 6000; ms += 5) run(5)
      assert.deepEqual(starts, [type])
      run(10)
      assert.equal(engine.snapshot().xfadePos, 1 - entry)
      if (side === "b") {
        for (const frame of [...frames.values()]) frame(performance.now())
        assert.ok(engine.snapshot().xfadePos > 0 && engine.snapshot().xfadePos < 1, "one partial paint")
      }
      const manual = gesture === "hand" || gesture === "edge"
      const hand = gesture === "edge" ? (into === "a" ? .89 : .14) : pick([.14, .35, .62, .89])
      if (gesture === "jump") {
        engine.armHint({track: outgoing, source_track_id: incoming.id,
          transition: {type: "echo", enabled: true, breather: true, gap_ms: GAP_MS, from_ms: 28000}})
        engine.fireHint()
        await Promise.resolve()
        assert.ok(engine.snapshot().transitioning)
        engine.cueTo(into, 0)
      } else if (gesture === "revoke") {
        assert.ok(engine.fireManual("spinback").ok)
        await Promise.resolve()
        assert.ok(engine.snapshot().transitioning)
        engine.armHint({track: track("replacement"), source_track_id: incoming.id})
      } else {
        assert.ok(engine.startAutoScratch(side, "baby").ok)
        run(15)
        assert.equal(engine.programDeck(), into, "the pickup cut the backing record")
        if (manual) engine.setCrossfader(hand)
        if (gesture !== "phrase") engine.stopAutoScratch(side)
      }
      run(5000)
      assert.equal(engine.snapshot().xfadePos, manual ? hand : entry)
      if (manual && curve === "sharp" && (into === "a" ? hand === .89 : hand === .14)) {
        assert.equal(engine.programDeck(), null, "the hand closed the cut curve")
        engine.setCrossfader(.5)
        run(250)
      }
      assert.equal(engine.programDeck(), into, "lost the only record")
      engine.setCrossfaderCurve("smooth")
    })
  }
}

for (const seed of SEEDS) {
  test(`random night ${seed} on the engine never goes silent and settles at rest`, async t => {
    assert.equal(await night(t, seed), null)
  })
  if (process.env.ENGINE_SEED || seed % 2 === 0) {
    test(`decoded night ${seed}`, async t => assert.equal(await night(t, seed, true), null))
  }
}

for (const seed of SEEDS) {
  test(`night ${seed} mixed by hand never leaves a record playing to nobody, nor the fader on a silent deck`, async t => {
    assert.equal(await handMixedNight(t, seed, seed % 2 === 0), null)
  })
}

if (!process.env.ENGINE_SEED) test("the nights mixed by hand reach a record behind the fader when the other ends, playing or still loading", t => {
  t.diagnostic(`${handOvers} times playing, ${lateOnes} still loading`)
  assert.ok(handOvers > 0 && lateOnes > 0)
})

if (!process.env.ENGINE_SEED) test("decoded nights reach scheduled entries and automatic scratch drops", t => {
  t.diagnostic(JSON.stringify({entries, starts: Object.fromEntries(starts)}))
  assert.ok(entries > 0, "no decoded entry ticks")
  for (const type of ["brake", "spinback", "transform"]) {
    assert.ok(starts.has(type + "/manual") || starts.has(type + "/auto"), `missing ${type}`)
  }
  assert.ok(SCRATCH.some(type => starts.has(type + "/auto")), "no automatic scratch drop")
})
