// The seam between the effect controller and the engine, on params that keep their
// automation (support/sim_audio.mjs): what a deck's chain is worth AFTER something
// interrupted an effect, not which calls were made.
import assert from "node:assert/strict"
import test from "node:test"
import {loadPeaks} from "../../assets/js/dj/waveform.js"
import {engineRig, fxRig, stereoRecord} from "./support/sim_rig.mjs"
import {SimNode} from "./support/sim_audio.mjs"
import {decode} from "./support/decoded_records.mjs"

async function onAir(t, atS = 9, callbacks = {}) {
  const rig = await engineRig(t, callbacks)
  const {engine, track, run, a} = rig
  engine.loadDeck("a", track("one"), {autoplay: true})
  await Promise.resolve()
  engine.loadDeck("b", track("two"))
  a.currentTime = atS
  run(1)
  return rig
}

// Plays into the copy part of a hand's Repete: the dry is shut and the loop sounds.
function intoRepete({engine, reports, run, a}) {
  assert.equal(engine.oneClickFx("a", "repete", {}).ok, true)
  const armed = reports.at(-1)
  run(Math.round(armed.startMs + armed.plan.sliceMs * 1.5 - a.currentTime * 1000))
  assert.equal(engine.decks.a.fx.state("repete"), "on")
  assert.ok(engine.decks.a.dry.gain.value < 0.001, "the Repete holds the dry shut while its copy plays")
}

test("a crossfade fired during a Repete gives the outgoing record its dry path back", async t => {
  const rig = await onAir(t)
  const {engine, run} = rig, deck = engine.decks.a
  intoRepete(rig)
  assert.equal(engine.fireManual("crossfade").ok, true)
  await Promise.resolve()
  assert.equal(deck.fx.state("repete"), "off")
  run(500)
  assert.equal(deck.audible(), true, "the outgoing record still plays into the crossfade")
  assert.ok(Math.abs(deck.dry.gain.value - 1) < 0.01, `outgoing dry is ${deck.dry.gain.value} half a second into the crossfade`)
})

test("an echo-out fired during a Repete still holds the dry a beat and then dissolves it", async t => {
  const rig = await onAir(t)
  const {engine, run} = rig, deck = engine.decks.a
  intoRepete(rig)
  assert.equal(engine.fireManual("echo").ok, true)
  await Promise.resolve()
  run(400)
  assert.ok(Math.abs(deck.dry.gain.value - 1) < 0.01, `dry is ${deck.dry.gain.value} while the last phrase is thrown`)
  let previous = deck.dry.gain.value, steepest = 0
  for (let ms = 0; ms < 3_000; ms += 5) {
    run(5)
    steepest = Math.max(steepest, previous - deck.dry.gain.value)
    previous = deck.dry.gain.value
  }
  assert.ok(deck.dry.gain.value < 0.01, "the dry has dissolved into the wash")
  assert.ok(steepest < 0.05, `the dry fell ${steepest.toFixed(2)} within 5 ms: a cut, not a dissolve`)
})

test("a crossfade fired during a Varredura reopens the outgoing low-pass", async t => {
  const {engine, reports, run, a} = await onAir(t)
  const deck = engine.decks.a
  assert.equal(engine.oneClickFx("a", "varredura", {}).ok, true)
  const armed = reports.at(-1)
  run(Math.round(armed.startMs + armed.plan.cycleMs / 2 - a.currentTime * 1000))
  assert.ok(deck.lpf.frequency.value < 1_000, "half a cycle in, the sweep is at the bottom")
  assert.equal(engine.fireManual("crossfade").ok, true)
  await Promise.resolve()
  run(1_000)
  assert.ok(deck.lpf.frequency.value > 19_000, `outgoing low-pass is at ${Math.round(deck.lpf.frequency.value)} Hz a second into the crossfade`)
})

test("pauseAll during a Repete gives the deck its dry path back", async t => {
  const rig = await onAir(t)
  const {engine, run} = rig, deck = engine.decks.a
  intoRepete(rig)
  engine.pauseAll()
  run(500)
  assert.ok(Math.abs(deck.dry.gain.value - 1) < 0.01, `dry is ${deck.dry.gain.value} after pauseAll`)
})

test("rescuing an echo-out puts the delay feedback back at rest", async t => {
  const {engine, run} = await onAir(t, 20)
  const deck = engine.decks.a, rest = deck.feedback.gain.value
  assert.equal(engine.fireManual("echo").ok, true)
  await Promise.resolve()
  run(2_900)
  assert.ok(deck.feedback.gain.value > rest + 0.1, "the echo-out blooms the feedback")
  assert.equal(engine.cancelTransition().ok, true)
  run(1_000)
  assert.ok(Math.abs(deck.feedback.gain.value - rest) < 0.005, `feedback is ${deck.feedback.gain.value.toFixed(3)} a second after the rescue`)
})

test("rescuing an echo-out with the echo knob open keeps the deck at its level", async t => {
  const {engine, run} = await onAir(t, 20)
  const deck = engine.decks.a
  engine.setEchoSend("a", 0.5)
  run(3_000)
  // What the deck sums to once its repeats have built up: the knob's compensation keeps it at unity.
  const level = () => (1 + deck.echoSend.gain.value / (1 - deck.feedback.gain.value)) * deck.channel.gain.value
  const before = level()
  assert.equal(engine.fireManual("echo").ok, true)
  await Promise.resolve()
  run(2_900)
  assert.equal(engine.cancelTransition().ok, true)
  run(5_000)
  assert.ok(Math.abs(level() - before) < 0.01, `the rescued deck sums to ${level().toFixed(3)}, ${before.toFixed(3)} before the echo-out`)
})

test("a breather fired during a Repete opens the outgoing dry at once", async t => {
  const rig = await onAir(t)
  const {engine, run, track} = rig, deck = engine.decks.a
  engine.armHint({track: track("two"), transition: {type: "echo", breather: true, from_ms: 56_000, to_ms: 500, gap_ms: 2_500}})
  intoRepete(rig)
  engine.fireHint()
  await Promise.resolve()
  assert.equal(deck.fx.state("repete"), "off")
  run(50)
  assert.ok(deck.dry.gain.value > 0.8, `outgoing dry is ${deck.dry.gain.value.toFixed(2)} 50 ms into the breather`)
})

for (const first of ["fade", "echo"]) {
  test(`a drop that falls back to a cut opens a record the ${first} was still bringing in`, async t => {
    const cuts = []
    const {engine, run} = await onAir(t, 9, {dropUnavailable: () => cuts.push(1)})
    assert.equal(engine.fireManual(first).ok, true)
    await Promise.resolve()
    run(700)
    assert.ok(engine.decks.b.gain.gain.value < 0.5, "the record is still coming in")
    assert.equal(engine.fireManual("spinback").ok, true)
    await Promise.resolve()
    run(2_000)
    const live = engine.decks[engine.snapshot().activeDeck]
    assert.deepEqual(cuts, [1])
    assert.equal(live.audible(), true)
    assert.ok(Math.abs(live.gain.gain.value - 1) < 0.01, `deck ${live.id} is on air at level ${live.gain.gain.value.toFixed(2)}`)
  })
}

const midway = armed => (armed.startMs + armed.endMs) / 2
for (const [kind, param, rest, held] of [["tremolo", deck => deck.dry.gain, 1, armed => armed.plan.fromMs + armed.plan.stepMs * 2.5],
  ["radio", deck => deck.lpf.frequency, 20_000, midway]]) {
  test(`a fade fired during a ${kind} leaves the outgoing chain at rest`, async t => {
    const {engine, reports, run, a} = await onAir(t)
    const deck = engine.decks.a
    assert.equal(engine.oneClickFx("a", kind, {}).ok, true)
    const armed = reports.at(-1)
    run(Math.round(held(armed) - a.currentTime * 1000))
    assert.equal(deck.fx.state(kind), "on")
    assert.ok(Math.abs(param(deck).value - rest) > rest * 0.1, `the ${kind} holds the chain off rest`)
    assert.equal(engine.fireManual("fade").ok, true)
    await Promise.resolve()
    run(1_000)
    assert.ok(Math.abs(param(deck).value - rest) < rest * 0.02, `${kind}: ${param(deck).value} a second into the fade`)
  })
}

for (const type of ["fade", "echo"]) {
  test(`jumping back out of a breather's last phrase (${type}) brings the record back whole`, async t => {
    const fired = []
    const {engine, run, a, track} = await onAir(t, 40, {transitionStarted: e => fired.push(e.type)})
    const deck = engine.decks.a, rest = deck.feedback.gain.value
    engine.setAuto(true)
    engine.armHint({track: track("two"), transition: {type, enabled: true, breather: true, from_ms: 50_000, to_ms: 0, gap_ms: 3_000}})
    a.currentTime = 55.5
    for (let i = 0; i < 25; i++) run(100)
    assert.equal(engine.snapshot().breatherTail, true)
    engine.cueTo("a", 20_000)
    for (let i = 0; i < 20; i++) run(100)
    assert.equal(engine.snapshot().breatherTail, false)
    for (const [name, value, want] of [["level", deck.gain.gain.value, 1], ["dry", deck.dry.gain.value, 1],
      ["echo send", deck.echoSend.gain.value, 0], ["feedback", deck.feedback.gain.value, rest]]) {
      assert.ok(Math.abs(value - want) < 0.01, `${name} is ${value.toFixed(2)} two seconds after the jump`)
    }
    // The breather still comes when the record reaches its last phrase again.
    a.currentTime = 55.5
    for (let i = 0; i < 20; i++) run(100)
    assert.equal(engine.snapshot().breatherTail, true)
    assert.deepEqual(fired, [])
  })
}

// The farewell Eco on a last line that stops at 55 s of 60, ringing just before the breather's 56 s.
async function farewell(t) {
  const rig = await onAir(t, 50), {engine, reports, run, track} = rig
  engine.setAuto(true)
  engine.armHint({track: track("two"), transition: {type: "echo", enabled: true, breather: true, from_ms: 56_000, to_ms: 500, gap_ms: 2_500}})
  assert.equal(engine.oneClickFx("a", "eco", {lush: true, lyrics: [{ms: 53_000, voice_end_ms: 55_000, gap_ms: 5_000, label: "até amanhã"}],
    move: {id: "fim@0", fromMs: 53_000, landMs: 55_000, rest: {fromMs: 55_000, toMs: 60_000}}}).ok, true)
  for (let i = 0; i < 58; i++) run(100)
  const ret = engine.decks.a.fx.rack().echo.ret.gain, open = ret.value
  assert.ok(open > 0.1, "the first repeat of the words sounds")
  assert.equal(engine.snapshot().breatherTail, false)
  const offs = () => reports.filter(r => r.deck === "a" && r.kind === "eco" && r.state === "off").map(r => r.reason)
  return {...rig, ret, open, offs}
}

test("the breather leaves the farewell Eco ringing to the end of the record", async t => {
  const {engine, run, ret, open, offs} = await farewell(t)
  for (let i = 0; i < 4; i++) run(100)
  assert.equal(engine.snapshot().breatherTail, true)
  assert.ok(ret.value > open * 0.99, `the return is at ${ret.value.toFixed(2)}, ${open.toFixed(2)} before the breather`)
  for (let i = 0; i < 39; i++) run(100)
  assert.ok(ret.value < 0.01, "and closes where its rest ends")
  assert.deepEqual(offs(), ["done"])
})

test("a jump back out of the breather still shuts the ringing farewell Eco at once", async t => {
  const {engine, run, ret, open, offs} = await farewell(t)
  for (let i = 0; i < 4; i++) run(100)
  assert.ok(ret.value > open * 0.99)
  engine.cueTo("a", 20_000)
  run(50)
  assert.ok(ret.value < 0.01, `the return is at ${ret.value.toFixed(2)} after the jump`)
  assert.deepEqual(offs(), ["moved"])
})

test("a blend by hand shuts the ringing farewell Eco at once", async t => {
  const {engine, run, ret, offs} = await farewell(t)
  assert.equal(engine.fireManual("crossfade").ok, true)
  await Promise.resolve()
  run(50)
  assert.ok(ret.value < 0.01, `the return is at ${ret.value.toFixed(2)} into the crossfade`)
  assert.deepEqual(offs(), ["reset"])
})

test("SYNC re-times a sounding effect like the pitch fader does", async t => {
  const {engine, track, reports, run, a} = await engineRig(t)
  engine.loadDeck("a", track("one"), {autoplay: true})
  await Promise.resolve()
  engine.loadDeck("b", {...track("two"), bpm: 129.6}) // SYNC takes deck A to +8 %
  a.currentTime = 9
  run(1)
  const deck = engine.decks.a
  assert.equal(engine.oneClickFx("a", "subida", {}).ok, true)
  run(Math.round(reports.at(-1).startMs + 100 - a.currentTime * 1000))
  assert.equal(deck.fx.state("subida"), "on")
  engine.sync("a")
  assert.ok(Math.abs(deck.playbackRate - 1.08) < 1e-6)
  // Its gates were timed for the old speed: the climb would hand the record back off the beat.
  assert.equal(deck.fx.state("subida"), "off")
  assert.equal(reports.at(-1).reason, "moved")
})

const block = (fromMs, landMs) => ({move: {id: `m@${landMs}`, fromMs, landMs, label: null}})

test("a jump re-times every armed effect even when one of them takes another's place", async t => {
  const {fx, deck} = await fxRig(t, {audio: stereoRecord(), sampleRate: 8000})
  assert.equal(fx.fire("subida", {}).ok, true) // a hand: waits for the phrase at 10-12 s
  assert.equal(fx.fire("horizonte", block(14_000, 18_000)).ok, true) // Auto: a later passage
  assert.deepEqual([fx.state("subida"), fx.state("horizonte")], ["armed", "armed"])
  deck.position = 12_500 // the Subida's next phrase is now 14-16 s, over the Horizonte
  fx.moved()
  assert.deepEqual([fx.state("subida"), fx.state("horizonte")], ["armed", "off"])
})

test("a hand on the finished record while the pause runs out does not hold the next one back for good", async t => {
  const {engine, run, a, track} = await onAir(t)
  engine.setAuto(true)
  engine.armHint({track: track("two"), transition: {type: "cut", enabled: true, breather: true, from_ms: 50_000, to_ms: 0, gap_ms: 3_000}})
  a.currentTime = a.duration
  a.ended = a.paused = true
  a.dispatchEvent(new Event("ended"))
  run(2_000)
  engine.jogTouch("a", true)
  for (let i = 0; i < 20; i++) { run(100); await null }
  assert.equal(engine.snapshot().activeDeck, "a", "nothing starts under the hand")
  engine.jogTouch("a", false)
  for (let i = 0; i < 5; i++) { run(100); await null }
  assert.equal(engine.snapshot().activeDeck, "b")
  assert.equal(engine.decks.b.audible(), true)
})

test("PLAY after an interrupted echo-out starts the DJ's echo from rest", async t => {
  const {engine, run} = await onAir(t, 20)
  const deck = engine.decks.a, rest = deck.feedback.gain.value
  assert.equal(engine.fireManual("echo").ok, true)
  await Promise.resolve()
  run(2_900)
  assert.ok(deck.feedback.gain.value > rest + 0.1)
  engine.pauseAll()
  engine.playPause("a")
  run(1_000)
  assert.ok(Math.abs(deck.feedback.gain.value - rest) < 0.005, `feedback is ${deck.feedback.gain.value}`)
})

for (const type of ["crossfade", "lowpass", "echo"]) {
  test(`the record that comes in ending before the ${type} is over leaves the other one on air`, async t => {
    const {engine, run, b} = await onAir(t)
    const deck = engine.decks.a
    assert.equal(engine.fireManual(type).ok, true)
    await Promise.resolve()
    run(600)
    b.currentTime = b.duration
    b.ended = b.paused = true
    b.dispatchEvent(new Event("ended"))
    assert.equal(engine.snapshot().activeDeck, "a")
    run(20_000)
    assert.equal(deck.audible(), true, "the other record is still playing")
    assert.ok(Math.abs(deck.gain.gain.value - 1) < 0.01, `its level is ${deck.gain.gain.value.toFixed(2)}`)
    assert.ok(Math.abs(deck.dry.gain.value - 1) < 0.01, `its dry is ${deck.dry.gain.value.toFixed(2)}`)
    assert.ok(deck.lpf.frequency.value > 19_900, `its low-pass is at ${deck.lpf.frequency.value.toFixed(0)} Hz`)
    assert.equal(engine.snapshot().xfadePos, 0)
  })
}
// A record that comes back quieter at its chorus: Show answers it with the beat_tuck, on the dry.
// At the same level it gets the bass_lift, on the bass shelf.
async function showArmed(t, id, chorusMs, kind = "beat_tuck") {
  const pcm = Float32Array.from({length: 60_000}, (_, i) => i < chorusMs || kind === "bass_lift" ? .3 : .1)
  t.mock.method(globalThis, "fetch", async () => new Response(new ArrayBuffer(0)))
  await loadPeaks(id, id, {decodeAudioData: async () => ({duration: 60, sampleRate: 1000, length: pcm.length,
    numberOfChannels: 1, getChannelData: () => pcm})})
  const settled = [], rig = await engineRig(t, {showSettled: event => settled.push(event.status)})
  const {engine, track, a, run} = rig
  const chorus = {type: "cue", source: "auto", ms: chorusMs, role: "repeated_section", repeat_ms: chorusMs + 20_000}
  engine.loadDeck("a", {...track(id), markers: [chorus]}, {autoplay: true})
  await Promise.resolve()
  a.currentTime = 27.5
  run(1)
  engine.setShowArmed(true)
  assert.deepEqual(engine.snapshot().score.events.map(e => [e.kind, e.endMs]), [[kind, chorusMs]])
  return {...rig, settled}
}

async function showOnAir(t, id, chorusMs) {
  const rig = await showArmed(t, id, chorusMs), {engine, settled, a, run} = rig
  assert.equal(engine.oneClickFx("a", "repete", {}).ok, true)
  const {plan, endMs} = rig.reports.at(-1)
  // Plays to `untilMs` and tells how open the dry got while the loop's copy sounded.
  const loudest = untilMs => {
    let peak = 0
    while (a.currentTime * 1000 < untilMs) {
      run(5)
      if (a.currentTime * 1000 > plan.captureEndMs + 10) peak = Math.max(peak, engine.decks.a.dry.gain.value)
    }
    return peak
  }
  return {engine, settled, plan, endMs, loudest}
}

test("Show leaves the dry shut while a hand's Repete plays its copy", async t => {
  const {settled, endMs, loudest} = await showOnAir(t, "show-under-repete", 31_500)
  const peak = loudest(endMs - 10)
  assert.ok(peak < .01, `the record came back at ${peak.toFixed(2)} over its own loop`)
  assert.deepEqual(settled, [])
})

test("a Show gesture a knob interrupts does not reopen the dry a Repete has taken", async t => {
  const {engine, settled, plan, endMs, loudest} = await showOnAir(t, "show-before-repete", 30_700)
  assert.ok(loudest(plan.captureEndMs + 50) < .01)
  engine.setFilter("a", .1)
  assert.deepEqual(settled, ["interrupted"])
  const peak = loudest(endMs - 10)
  assert.ok(peak < .01, `the record came back at ${peak.toFixed(2)} over its own loop`)
})

// Plays into the Show's gesture and fires a change by hand while it holds the outgoing record.
async function changeUnderShow(t, kind, type) {
  const rig = await showArmed(t, `show-${kind}-${type}`, 31_500, kind), {engine, track, a, run, settled} = rig
  engine.loadDeck("b", track("two"))
  const {dry, bass} = engine.decks.a
  while (a.currentTime < 31.5 && dry.gain.value > .72 && bass.gain.value > -5.9) run(5)
  assert.ok(dry.gain.value < .72 || bass.gain.value < -5.9, "the gesture holds the record")
  assert.equal(engine.fireManual(type).ok, true)
  await Promise.resolve()
  assert.deepEqual(settled, ["interrupted"])
  return rig
}

for (const kind of ["beat_tuck", "bass_lift"]) {
  test(`a crossfade fired during the Show's ${kind} gives the outgoing record its level and bass back`, async t => {
    const {engine, run} = await changeUnderShow(t, kind, "crossfade"), {dry, bass} = engine.decks.a
    run(500)
    assert.equal(engine.decks.a.audible(), true, "the outgoing record still plays into the crossfade")
    assert.ok(Math.abs(dry.gain.value - 1) < .01, `outgoing dry is ${dry.gain.value.toFixed(2)} half a second into the crossfade`)
    assert.ok(Math.abs(bass.gain.value) < .01, `outgoing bass is ${bass.gain.value.toFixed(1)} dB half a second into the crossfade`)
  })
}

test("an echo-out fired during the Show's beat_tuck dissolves the dry from its whole level", async t => {
  const {engine, run} = await changeUnderShow(t, "beat_tuck", "echo"), {dry} = engine.decks.a
  run(20)
  let previous = dry.gain.value, steepest = 0
  assert.ok(Math.abs(previous - 1) < .01, `dry is ${previous.toFixed(2)} while the last phrase is thrown`)
  for (let ms = 0; ms < 3_000; ms += 5) {
    run(5)
    steepest = Math.max(steepest, previous - dry.gain.value)
    previous = dry.gain.value
  }
  assert.ok(previous < .01, "the dry has dissolved into the wash")
  assert.ok(steepest < .05, `the dry fell ${steepest.toFixed(2)} within 5 ms: a cut, not a dissolve`)
})

for (const curve of ["smooth", "sharp"]) {
  test(`replacing a second drop before the next paint keeps the first landing audible (${curve})`, async t => {
    globalThis.AudioWorkletNode = class extends SimNode { port = {postMessage() {}, close() {}} }
    t.after(() => { delete globalThis.AudioWorkletNode })
    const starts = []
    const {engine, run, ctx, track} = await engineRig(t, {transitionStarted: e => starts.push(e.type)})
    decode(t, ctx)
    const a = {...track("out-" + curve), src: "r6"}, b = {...track("in-" + curve), src: "r7"}
    for (const record of [a, b]) await loadPeaks(record.id, record.src, ctx)
    engine.setCrossfaderCurve(curve)
    engine.loadDeck("a", a, {autoplay: true, atMs: 9000})
    engine.loadDeck("b", b)
    await Promise.resolve()
    assert.ok(engine.fireManual("transform").ok)
    await Promise.resolve()
    for (let ms = 0; !starts.length && ms < 6000; ms += 10) run(10)
    assert.deepEqual(starts, ["transform"])
    assert.equal(engine.snapshot().xfadePos, 0, "the last paint still points at A")
    assert.ok(engine.fireManual("spinback").ok)
    await Promise.resolve()
    assert.ok(engine.snapshot().transitioning)
    assert.equal(engine.armHint({track: track("replacement"), source_track_id: b.id}), "a")
    run(2000)
    assert.deepEqual(starts, ["transform"])
    assert.equal(engine.programDeck(), "b")
  })
}

test("revoking a brake partway through a two-record blend preserves both levels", async t => {
  const {engine, run} = await onAir(t)
  let paint
  t.mock.method(globalThis, "requestAnimationFrame", fn => { paint = fn; return 1 })
  engine.setTransitionLength(8)
  assert.ok(engine.fireManual("crossfade").ok)
  await Promise.resolve()
  run(5000)
  paint(performance.now())
  const mix = engine.snapshot().xfadePos
  assert.ok(mix > 0 && mix < 1)
  assert.ok(engine.fireManual("brake").ok)
  await Promise.resolve()
  assert.ok(engine.cancelTransition().ok)
  run(500)
  assert.ok(engine.decks.a.audible() && engine.decks.b.audible())
  assert.equal(engine.snapshot().xfadePos, mix)
})

// Where a passage can leave a record: level, dry, bass, the filters, the echo.
const mixOf = ({gain, dry, bass, hpf, lpf, echoSend, feedback}) => [gain.gain, dry.gain, bass.gain, hpf.frequency, lpf.frequency, echoSend.gain, feedback.gain]
  .map(param => +param.value.toFixed(2))

// Two records with their decoded copies, the first one on air for 9 s.
async function scratchable(t, name, events) {
  globalThis.AudioWorkletNode = class extends SimNode {
    constructor(context) { super(context, "worklet"); this.port = {close() {}, postMessage() {}} }
  }
  t.after(() => { delete globalThis.AudioWorkletNode })
  const rig = await engineRig(t, events), {engine, a, b, ctx, run} = rig
  decode(t, ctx)
  a.duration = b.duration = 30
  for (const [id, src] of [["a", "r1"], ["b", "r2"]]) {
    const record = {id: `${name} ${id}`, src, duration_ms: 30_000, bpm: 100}
    engine.loadDeck(id, record)
    await loadPeaks(record.id, src, ctx)
  }
  engine.setCrossfader(0)
  engine.playPause("a")
  await Promise.resolve()
  run(9_000)
  return rig
}

const CALLED_OFF = {
  X: engine => engine.cancelTransition(),
  "a hot cue on the record it lands on": (engine, into) => engine.cueTo(into, 2_000),
}
// Past its middle, a passage has handed the room over: the scratch goes back to the record it was leaving.
for (const [passage, playedMs, from] of [["fade", 900, "a"], ["echo", 1_000, "a"], ["echo", 5_500, "b"], ["filter", 900, "a"], ["filter", 3_600, "b"], ["lowpass", 3_600, "b"], ["bass_swap", 900, "a"], ["bass_swap", 5_000, "b"]]) {
  for (const [gesture, callOff] of Object.entries(CALLED_OFF)) {
    test(`a scratch ${playedMs} ms into a ${passage} and called off by ${gesture} leaves both records as their controls say`, async t => {
      const {engine, run} = await scratchable(t, `${passage} ${playedMs} ${gesture}`), {a, b} = engine.decks, whole = mixOf(a)
      engine.setDeckLevel("b", .4) // the passage opens it whole, and the booth shows it at the top
      run(100)
      assert.ok(engine.fireManual(passage).ok)
      await Promise.resolve()
      run(playedMs)
      const scratch = engine.fireManual("scratch_cut")
      assert.deepEqual([scratch.ok, scratch.from], [true, from])
      await Promise.resolve()
      run(100)
      callOff(engine, scratch.to)
      await Promise.resolve()
      run(500)
      assert.deepEqual([a.audible(), b.audible(), a.controls.level, b.controls.level], [true, true, 1, 1])
      assert.deepEqual([mixOf(a), mixOf(b)], [whole, whole])
    })
  }
}

for (const type of ["scratch_cut", "brake"]) {
  test(`${type} over a passage and called off: the incoming record comes up over the same 200 ms`, async t => {
    const {engine, run} = await scratchable(t, `rise ${type}`), {gain} = engine.decks.b.gain
    assert.ok(engine.fireManual("fade").ok)
    await Promise.resolve()
    run(900)
    const from = gain.value
    assert.ok(engine.fireManual(type).ok)
    await Promise.resolve()
    if (type === "scratch_cut") assert.ok(engine.cancelTransition().ok) // a brake opens it as it fires
    for (const part of [.25, .5, .75, 1]) {
      run(50)
      assert.ok(Math.abs(gain.value - (from + (1 - from) * part)) < .02, `${gain.value} at ${part * 200} ms`)
    }
  })
}

for (const [hand, move, heard] of [
  ["level before the scratch", {before: engine => engine.setDeckLevel("b", .3)}, [.3, "a"]],
  ["level while it is on its way", {during: engine => engine.setDeckLevel("b", .3)}, [.3, "a"]],
  ["level to the bottom", {during: engine => engine.setDeckLevel("b", 0)}, [0, "a"]],
  ["crossfader away from it", {during: engine => engine.setCrossfader(0)}, [1, "a"]],
]) {
  for (const passage of ["fade", "echo"]) {
    test(`the DJ's hand took the incoming record down (${hand}) in a ${passage}: a scratch called off leaves it down`, async t => {
      const {engine, run} = await scratchable(t, `${hand} ${passage}`), {b} = engine.decks
      assert.ok(engine.fireManual(passage).ok)
      await Promise.resolve()
      run(900)
      move.before?.(engine)
      run(50)
      assert.ok(engine.fireManual("scratch_cut").ok)
      await Promise.resolve()
      run(100)
      move.during?.(engine) // moving the crossfader calls the scratch off by itself
      engine.cancelTransition()
      run(500)
      assert.deepEqual([b.controls.level, +b.gain.gain.value.toFixed(2), engine.programDeck()], [heard[0], heard[0], heard[1]])
      if (hand.startsWith("crossfader")) assert.equal(engine.snapshot().xfadePos, 0)
    })
  }
}

test("a scratch called off while the incoming record still rises, after the other one stopped and came back, leaves it whole", async t => {
  const {engine, run} = await scratchable(t, "second half"), {a, b} = engine.decks
  assert.ok(engine.fireManual("fade").ok)
  await Promise.resolve()
  run(2_500)
  assert.equal(a.audible(), false)
  engine.playPause("a")
  await Promise.resolve()
  engine.setCrossfader(.3)
  run(100)
  assert.equal(engine.fireManual("scratch_cut").to, "b")
  await Promise.resolve()
  run(100)
  assert.ok(engine.cancelTransition().ok)
  run(500)
  assert.deepEqual([a, b].map(deck => [deck.audible(), deck.controls.level, +deck.gain.gain.value.toFixed(2)]), [[true, 1, 1], [true, 1, 1]])
})

test("a scratch lands on a record whose level was low before it: it opens whole", async t => {
  const {engine, run} = await scratchable(t, "low before"), {b} = engine.decks
  engine.setDeckLevel("b", .4)
  run(100)
  assert.ok(engine.fireManual("scratch_cut").ok)
  await Promise.resolve()
  run(3_000)
  assert.deepEqual([engine.programDeck(), b.controls.level, +b.gain.gain.value.toFixed(2)], ["b", 1, 1])
})

test("a scratch over two records mixed by hand and called off leaves the level the DJ gave the other one", async t => {
  const {engine, run} = await scratchable(t, "by hand"), {a, b} = engine.decks
  const scratch = async () => { assert.equal(engine.fireManual("scratch_cut").from, "a"); await Promise.resolve(); run(300) }
  const byHand = async (deck, pos) => { engine.playPause(deck); await Promise.resolve(); engine.setCrossfader(pos); run(500) }
  await byHand("b", .3)
  await scratch()
  engine.setDeckLevel("b", .4) // the landing does not open it over the DJ's hand
  run(3_000)
  assert.deepEqual([a.audible(), engine.programDeck(), b.controls.level], [false, "b", .4])
  await byHand("a", .3)
  await scratch()
  assert.ok(engine.cancelTransition().ok)
  run(500)
  assert.deepEqual([a, b].map(deck => [deck.audible(), +deck.gain.gain.value.toFixed(2)]), [[true, 1], [true, .4]])
  assert.equal(engine.snapshot().xfadePos, .3)
})

// The level each deck's face shows, painted as console.js paints it.
const faces = () => {
  const shown = {a: 1, b: 1}
  return {shown, events: {fxReset: ({deck}) => { shown[deck] = 1 }, mixApplied: ({deck, mix}) => { shown[deck] = mix.level }}}
}

for (const passage of ["fade", "echo"]) {
  test(`a scratch called off (${passage}) leaves the incoming level on the screen where the DJ put it`, async t => {
    const {shown, events} = faces()
    const {engine, run} = await scratchable(t, `screen ${passage}`, events), {b} = engine.decks
    assert.ok(engine.fireManual(passage).ok)
    await Promise.resolve()
    run(900)
    engine.setDeckLevel("b", .3)
    run(50)
    assert.ok(engine.fireManual("scratch_cut").ok)
    await Promise.resolve()
    run(100)
    assert.ok(engine.cancelTransition().ok)
    run(500)
    assert.deepEqual([b.audible(), b.controls.level, shown], [true, .3, {a: 1, b: .3}])
  })
}

test("a scratch called off over a stopped record leaves its level on the screen, and PLAY sounds at it", async t => {
  const {shown, events} = faces()
  const {engine, run} = await scratchable(t, "screen stopped", events), {b} = engine.decks
  engine.setDeckLevel("b", .4)
  run(100)
  assert.ok(engine.fireManual("scratch_cut").ok)
  await Promise.resolve()
  run(100)
  assert.ok(engine.cancelTransition().ok)
  run(500)
  assert.deepEqual([b.audible(), shown], [false, {a: 1, b: .4}])
  engine.playPause("b")
  await Promise.resolve()
  run(500)
  assert.deepEqual([b.audible(), +b.gain.gain.value.toFixed(2), shown.b], [true, .4, .4])
})

const BEFORE_IT_STARTS = {
  "X": ({engine}) => assert.ok(engine.cancelTransition().ok),
  "the browser refuses the file": ({refuse}) => refuse(new Error("refused")),
  "the DJ stops the record on air": ({engine}) => engine.playPause("a"),
}
for (const passage of ["cut", "crossfade", "fade", "echo", "filter", "lowpass", "bass_swap", "scratch_cut", "brake"]) {
  for (const [way, stop] of Object.entries(BEFORE_IT_STARTS)) {
    test(`${way} before the incoming record starts (${passage}): the screen shows the level PLAY will sound at`, async t => {
      const {shown, events} = faces()
      const {engine, run, b} = await scratchable(t, `not started ${passage} ${way}`, events)
      engine.setDeckLevel("b", shown.b = .4)
      run(100)
      const play = b.play
      let refuse
      b.play = () => new Promise((_, reject) => { refuse = reject })
      assert.ok(engine.fireManual(passage).ok)
      await Promise.resolve()
      run(100)
      stop({engine, refuse})
      b.play = play
      for (let i = 0; i < 5; i++) await Promise.resolve()
      run(500)
      assert.deepEqual([b.paused, shown.b], [true, engine.decks.b.controls.level])
      engine.playPause("b")
      await Promise.resolve()
      run(500)
      assert.deepEqual([engine.decks.b.audible(), +engine.decks.b.gain.gain.value.toFixed(2)], [true, shown.b])
    })
  }
}

const IN_THE_PAUSE = {
  "X": BEFORE_IT_STARTS.X,
  "the browser refuses the file": BEFORE_IT_STARTS["the browser refuses the file"],
  "PLAY on the next record before its turn": null,
}
for (const [way, stop] of Object.entries(IN_THE_PAUSE)) {
  test(`${way} in a breather's pause: PLAY sounds at the level on the screen`, async t => {
    const {shown, events} = faces()
    const {engine, run, a, b, track} = await onAir(t, 9, events)
    engine.setAuto(true)
    engine.armHint({track: track("two"), transition: {type: "fade", enabled: true, breather: true, from_ms: 50_000, to_ms: 0, gap_ms: stop ? 1_000 : 9_000}})
    engine.setDeckLevel("b", shown.b = .4)
    const play = b.play
    let refuse
    if (stop) b.play = () => new Promise((_, reject) => { refuse = reject })
    a.currentTime = a.duration
    a.ended = a.paused = true
    a.dispatchEvent(new Event("ended"))
    for (let i = 0; i < 20; i++) { run(100); await null }
    assert.deepEqual([shown.b, engine.decks.b.audible()], [1, false], "the pause holds the next record")
    stop?.({engine, refuse})
    b.play = play
    for (let i = 0; i < 5; i++) await null
    engine.playPause("b")
    for (let i = 0; i < 10; i++) { run(100); await null }
    assert.deepEqual([engine.decks.b.audible(), +engine.decks.b.gain.gain.value.toFixed(2)], [true, shown.b])
  })
}

test("changing the crossfader curve during a blend lets the blend finish", async t => {
  const cancelled = []
  const {engine, run, a, b} = await onAir(t, 9, {transitionCancelled: e => cancelled.push(e)})
  assert.equal(engine.fireManual("crossfade").ok, true)
  await Promise.resolve()
  run(1_000)
  engine.setCrossfaderCurve("sharp")
  t.after(() => engine.setCrossfaderCurve("smooth"))
  run(15_000)
  assert.deepEqual(cancelled, [])
  assert.equal(engine.snapshot().xfadePos, 1)
  assert.deepEqual([a.paused, b.paused], [true, false])
})

test("changing the crossfader curve in a breather's pause leaves the fader to the next record", async t => {
  const {engine, run, a, track} = await onAir(t)
  engine.setAuto(true)
  engine.armHint({track: track("two"), transition: {type: "cut", enabled: true, breather: true, from_ms: 50_000, to_ms: 0, gap_ms: 3_000}})
  a.currentTime = a.duration
  a.ended = a.paused = true
  a.dispatchEvent(new Event("ended"))
  run(1_000)
  engine.setCrossfaderCurve("sharp")
  t.after(() => engine.setCrossfaderCurve("smooth"))
  for (let i = 0; i < 40; i++) { run(100); await null }
  assert.equal(engine.decks.b.audible(), true)
  assert.equal(engine.snapshot().xfadePos, 1)
})

for (const cue of [null, 3200]) {
  test(`PLAY after the decoded copy ended with a broken backup starts at ${cue ?? 0} ms`, async t => {
    const ended = [], id = "ended-copy-" + cue
    const {engine, track, a, run} = await engineRig(t, {trackEnded: event => ended.push(event.trackId)})
    engine.setAuto(false)
    t.mock.method(globalThis, "fetch", async () => new Response(new ArrayBuffer(0)))
    await loadPeaks(id, id, {decodeAudioData: async () => stereoRecord(60)})
    engine.loadDeck("a", track(id))
    Object.assign(a, {readyState: 0, duration: NaN, error: {code: 4}})
    engine.cueTo("a", 59000)
    engine.playPause("a")
    run(1200)
    assert.equal(engine.decks.a.ended(), true)
    assert.equal(a.ended, false)
    assert.deepEqual(ended, [id])
    assert.equal(engine.sessionDeck(), null)
    if (cue != null) engine.cueTo("a", cue)
    engine.playPause("a")
    run(300)
    assert.equal(engine.decks.a.playPending, false)
    assert.equal(engine.programDeck(), "a")
    assert.ok(Math.abs(engine.decks.a.positionMs() - (cue ?? 0) - 300) < 5)
    assert.deepEqual(ended, [id])
  })
}

test("a refused decoded restart cannot wait for canplay on a failed backup", async t => {
  const id = "refused-voice", events = []
  const {engine, track, a, ctx} = await engineRig(t, {
    deckStarted: () => events.push("started"),
    deckError: e => events.push([e.trackId, e.wasPlaying]),
  })
  t.mock.method(globalThis, "fetch", async () => new Response(new ArrayBuffer(0)))
  await loadPeaks(id, id, {decodeAudioData: async () => stereoRecord()})
  engine.loadDeck("a", track(id))
  Object.assign(a, {readyState: 0, duration: NaN, error: {code: 4}})
  t.mock.method(ctx, "createBufferSource", () => { throw Error("device refused the next voice") })
  engine.playPause("a")
  assert.equal(engine.sessionDeck(), null)
  assert.equal(engine.decks.a.playPending, false)
  assert.deepEqual(events, [[id, false]])
})

// The set ended with Auto off: the server heard it and the room is silent.
async function setEnded(t) {
  const ends = [], rig = await onAir(t, 40, {trackEnded: e => ends.push(e)}), {engine, run, a, track} = rig
  engine.setAuto(false)
  engine.armHint({track: track("two"), transition: {type: "cut", enabled: true, from_ms: 50_000, to_ms: 0}})
  a.currentTime = a.duration
  a.ended = a.paused = true
  a.dispatchEvent(new Event("ended"))
  run(100)
  assert.equal(ends.length, 1)
  assert.equal(engine.sessionDeck(), null)
  return rig
}

test("Auto turned on after the set ended does not put the finished record back on air", async t => {
  const {engine, run, track} = await setEnded(t)
  engine.setAuto(true)
  run(100)
  assert.equal(engine.sessionDeck(), null, "nothing sounds")
  assert.ok(engine.loadDeck("a", track("three")), "its deck takes another record")
})

test("a loop turned on after the set ended does not hold the deck of the finished record", async t => {
  const {engine, run, a, track} = await onAir(t, 10)
  engine.setAuto(false)
  engine.loopControl("a", "in")
  run(2_000)
  engine.loopControl("a", "out")
  engine.loopControl("a", "toggle")
  a.currentTime = a.duration
  a.ended = a.paused = true
  a.dispatchEvent(new Event("ended"))
  run(100)
  engine.loopControl("a", "toggle")
  run(100)
  assert.equal(engine.sessionDeck(), null, "nothing sounds")
  assert.ok(engine.loadDeck("a", track("three")), "its deck takes another record")
})

test("a failed PLAY still opening over the floor returns it before reporting the lost file", async t => {
  const events = []
  const {engine, a, b, run, track} = await onAir(t, 9, {
    deckStarted: ({trackId}) => events.push(["started", trackId]),
    deckError: ({trackId, wasPlaying}) => events.push(["error", trackId, wasPlaying]),
  })
  b.load = () => Object.assign(b, {readyState: 0, duration: NaN, currentTime: 0, error: null})
  assert.ok(engine.loadDeck("b", track("lost")))
  engine.playPause("b")
  assert.equal(engine.snapshot().activeDeck, "b")
  events.length = 0
  b.error = {code: 4}
  b.dispatchEvent(new Event("error"))
  run(500)
  assert.equal(engine.snapshot().activeDeck, "a")
  assert.deepEqual(events, [["started", "one"], ["error", "lost", false]])
  assert.ok(a.currentTime > 9.4)
  assert.equal(engine.armHint({source_track_id: "one", track: track("next")}), "b")
})

for (const ready of [false, true]) {
  test(`a failed PLAY before the first frame returns the floor, ${ready ? "ready" : "waiting for canplay"}`, async t => {
    const events = []
    const {engine, a, b, run} = await onAir(t, 9, {
      deckStarted: ({trackId}) => events.push(["started", trackId]),
      deckError: ({trackId, wasPlaying}) => events.push(["error", trackId, wasPlaying]),
    })
    let reject
    b.readyState = ready ? 3 : 0
    b.play = () => new Promise((_, fail) => { reject = fail })
    engine.playPause("b")
    if (!ready) {
      b.readyState = 3
      b.dispatchEvent(new Event("canplay"))
    }
    events.length = 0
    b.error = {code: 3}
    b.dispatchEvent(new Event("error"))
    reject(new Error("decoder refused the first frame"))
    await Promise.resolve()
    run(500)
    assert.equal(engine.snapshot().activeDeck, "a")
    assert.deepEqual(events, [["started", "one"], ["error", "two", false]])
    assert.ok(a.currentTime > 9.4)
  })
}

test("a record that started before its file failed still reports a failure on air", async t => {
  const errors = []
  const {engine, b, run} = await onAir(t, 9, {deckError: error => errors.push(error)})
  engine.playPause("b")
  await Promise.resolve()
  run(200)
  assert.ok(b.currentTime > 0)
  b.error = {code: 3}
  b.dispatchEvent(new Event("error"))
  assert.deepEqual(errors, [{trackId: "two", deck: "b", wasPlaying: true}])
})

for (const sounding of [false, true]) {
  test(`PLAY on a record whose file already failed says so and takes no floor, ${sounding ? "over another record" : "in silence"}`, async t => {
    const said = [], hear = name => e => said.push([name, e.trackId])
    const {engine, run, b, track} = await engineRig(t, {deckStarted: hear("started"), deckError: hear("failed")})
    if (sounding) {
      engine.loadDeck("a", track("one"), {autoplay: true})
      await Promise.resolve()
    }
    b.load = () => Object.assign(b, {readyState: 0, duration: NaN, currentTime: 0, error: null})
    engine.loadDeck("b", track("lost"))
    b.error = {code: 4}
    b.dispatchEvent(new Event("error"))
    said.length = 0
    engine.playPause("b")
    run(500)
    assert.deepEqual(said, [["failed", "lost"]])
    assert.equal(engine.sessionDeck(), sounding ? "a" : null)
    assert.ok(engine.loadDeck("b", track("three")), "its deck takes another record")
  })
}

test("AUTO off releases a natural rest synchronously and reports its end only once", async t => {
  const ends = []
  const {engine, run, a, b, track} = await onAir(t, 59, {trackEnded: e => ends.push(e.trackId)})
  engine.setAuto(true)
  engine.armHint({track: track("two"), transition: {type: "cut", finish_at_end: true, ending_gap_ms: 500}})
  a.currentTime = a.duration
  a.ended = a.paused = true
  a.dispatchEvent(new Event("ended"))
  run(200)
  assert.equal(engine.snapshot().breather.fromTrackId, "one")
  assert.deepEqual(ends, [])
  engine.setAuto(false)
  assert.deepEqual(ends, ["one"], "the console must notify the server before calling setAuto")
  run(600)
  assert.deepEqual(ends, ["one"])
  assert.ok(b.paused)
})

for (const autoplay of [false, true]) {
  test(`a refused ${autoplay ? "autoplay" : "PLAY"} frees the booth without a pause event`, async t => {
    const reports = []
    const {engine, track, a} = await engineRig(t, {
      playRefused: e => reports.push(["refused", e.deck]),
      deckFreed: () => { if (!engine.sessionDeck()) reports.push(["idle"]) },
      deckError: () => reports.push(["bad file"]),
    })
    a.play = () => Promise.reject(new DOMException("Gesture required", "NotAllowedError"))
    engine.loadDeck("a", track("refused"), {autoplay})
    if (!autoplay) engine.playPause("a")
    await Promise.resolve()
    assert.deepEqual(reports, [["refused", "a"], ["idle"]])
    assert.equal(engine.decks.a.wantsPlayback, false)
    assert.equal(engine.sessionDeck(), null)
  })
}

test("a refusal after a newer PLAY cannot release that session", async t => {
  let refuse
  const reports = []
  const {engine, track, a} = await engineRig(t, {
    playRefused: () => reports.push("refused"), deckFreed: () => reports.push("idle"),
  })
  const play = a.play.bind(a)
  a.play = () => new Promise((_, reject) => { refuse = reject })
  engine.loadDeck("a", track("first"), {autoplay: true})
  a.play = play
  engine.playPause("a")
  refuse(new DOMException("Gesture required", "NotAllowedError"))
  await Promise.resolve()
  assert.deepEqual(reports, [])
  assert.equal(engine.sessionDeck(), "a")
  assert.equal(engine.decks.a.wantsPlayback, true)
})

test("a second deck denied PLAY leaves the sounding record in charge", async t => {
  const events = []
  const {engine, b} = await onAir(t, 9, {
    deckStarted: e => events.push(e.trackId),
    deckFreed: () => { if (!engine.sessionDeck()) events.push("idle") },
  })
  b.play = () => Promise.reject(new DOMException("Gesture required", "NotAllowedError"))
  engine.playPause("b")
  await Promise.resolve()
  assert.equal(engine.snapshot().activeDeck, "a")
  assert.deepEqual(events, ["one", "two", "one"])
})

// The DJ starts the next record behind the closed fader and the one the room hears is over first.
for (const [auto, what, on] of [[true, "pause ended", "b"], [true, "ended", "b"], [false, "pause ended", null], [false, "error", "b"]]) {
  test(`the record the room heard is over (${what.replace(" ", ", ")}, Auto ${auto ? "on" : "off"}): the one behind the fader ${on ? "is heard" : "waits for the hand"}`, async t => {
    const {engine, a, run} = await onAir(t)
    engine.setAuto(auto)
    engine.setCrossfader(0)
    engine.playPause("b")
    await Promise.resolve()
    run(500)
    assert.deepEqual([engine.programDeck(), engine.snapshot().activeDeck], ["a", "b"])
    if (what === "error") a.error = {code: 3}
    else Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
    for (const said of what.split(" ")) a.dispatchEvent(new Event(said)) // a decoded copy ends with no pause
    run(500)
    assert.equal(engine.programDeck(), on)
    assert.equal(engine.sessionDeck(), "b")
  })
}

// The next record already plays behind the fader when the DJ stops and starts the one the room
// hears, which so goes back on air. It is the last of the set.
async function behindTheLastOne(t, callbacks) {
  const rig = await onAir(t, 9, callbacks)
  const {engine, run} = rig
  engine.setAuto(true)
  engine.setCrossfader(0)
  engine.playPause("b")
  await Promise.resolve()
  run(500)
  engine.playPause("a")
  run(300)
  engine.playPause("a")
  await Promise.resolve()
  run(300)
  assert.deepEqual([engine.programDeck(), engine.snapshot().activeDeck], ["a", "a"])
  return {...rig, finish(el = rig.a) {
    Object.assign(el, {ended: true, paused: true, currentTime: el.duration})
    el.dispatchEvent(new Event("pause"))
    el.dispatchEvent(new Event("ended"))
    run(500)
  }}
}

for (const [what, act, fader, heard] of [
  ["it is heard", () => {}, 1, "b"],
  ["a resting MIDI fader does not hold it back", e => { for (const step of [1, 0, 1]) e.setCrossfader(step / 127, 1 / 127) }, 1, "b"],
  ["it was heard and the DJ closed the fader on it", (e, slide) => slide(1, 0), 0, null],
  ["the DJ closed the fader on it little by little", (e, slide) => slide(.5, .3, .1, .02, 0), 0, null],
  ["it was heard and the sharp curve closed on it", (e, slide, run) => { slide(.25); e.setCrossfaderCurve("sharp"); run(200); slide(0) }, 0, null],
  ["the DJ had closed the level of the one that ran out", e => e.setDeckLevel("a", 0), 0, null],
  ["Auto is off", e => e.setAuto(false), 0, null],
]) {
  test(`nothing follows the last record and another runs behind the fader: ${what}`, async t => {
    const {engine, run, finish} = await behindTheLastOne(t)
    act(engine, (...way) => { for (const at of way) { engine.setCrossfader(at); run(200) } }, run)
    run(300)
    finish()
    engine.setCrossfaderCurve("smooth")
    assert.deepEqual([engine.snapshot().xfadePos, engine.programDeck(), engine.sessionDeck()], [fader, heard, "b"])
  })
}

test("nothing follows the last record: one whose level the DJ closed stays down, and the fader stays for the next", async t => {
  const {engine, a, run, track, finish} = await behindTheLastOne(t)
  engine.setDeckLevel("b", 0)
  run(300)
  finish()
  assert.deepEqual([engine.decks.b.controls.level, engine.programDeck()], [0, null])
  a.ended = false
  engine.loadDeck("a", track("three"))
  engine.playPause("a")
  await Promise.resolve()
  run(500)
  assert.equal(engine.programDeck(), "a")
})

for (const taken of [false, true]) {
  test(`the last record ends in its decoded copy before its media element does: ${taken ? "one the DJ took out stays out" : "the one behind the fader is heard"}`, async t => {
    const {engine, a, b, ctx, run} = await engineRig(t)
    decode(t, ctx)
    a.duration = b.duration = 30
    const name = `ends decoded ${taken}`
    for (const [id, src] of [["a", "r1"], ["b", "r2"]]) {
      const record = {id: `${name} ${id}`, src, duration_ms: 30_000, bpm: 100}
      engine.loadDeck(id, record)
      await loadPeaks(record.id, src, ctx)
    }
    engine.setAuto(true)
    engine.setCrossfader(0)
    for (const id of ["b", "a"]) {
      engine.playPause(id)
      await Promise.resolve()
      run(300)
    }
    if (taken) for (const at of [1, 0]) { engine.setCrossfader(at); run(200) }
    assert.deepEqual([engine.programDeck(), engine.snapshot().activeDeck, !!engine.decks.a.entry], ["a", "a", true])
    engine.cueTo("a", 28_000)
    for (let ms = 0; engine.decks.a.entry && ms < 4_000; ms += 10) { run(10); await Promise.resolve() }
    assert.equal(engine.decks.a.entry, null)
    for (const said of ["pause", "ended"]) { // as a browser reports it, after the voice
      Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
      a.dispatchEvent(new Event(said))
    }
    run(300)
    assert.deepEqual([engine.snapshot().xfadePos, engine.programDeck()], taken ? [0, null] : [1, "b"])
  })
}

// The decoded copy of the record on air runs out, and its media element has not stopped yet.
async function endedInItsCopy(t, name, {callbacks, saysEnded = false, before = () => {}} = {}) {
  const rig = await engineRig(t, callbacks), {engine, a, b, ctx, run} = rig
  decode(t, ctx)
  a.duration = b.duration = 30
  for (const [id, src] of [["a", "r1"], ["b", "r2"]]) {
    const record = {id: `${name} ${id}`, src, duration_ms: 30_000, bpm: 100}
    engine.loadDeck(id, record)
    await loadPeaks(record.id, src, ctx)
  }
  engine.setCrossfader(0)
  await before(rig)
  engine.playPause("a")
  await Promise.resolve()
  run(300)
  engine.cueTo("a", 27_000)
  engine.loopControl("a", "in")
  run(500)
  engine.loopControl("a", "out")
  engine.loopControl("a", "toggle")
  const untilTheCopyEnds = async () => {
    for (let ms = 0; engine.decks.a.entry && ms < 4_000; ms += 10) { run(10); await Promise.resolve() }
    assert.deepEqual([engine.decks.a.entry, a.ended], [null, false])
  }
  await untilTheCopyEnds()
  if (saysEnded) { // as WebKit does for some 35 ms, while it is not paused yet
    let ended = true, at = a.currentTime
    Object.defineProperties(a, {
      ended: {configurable: true, get: () => ended, set: value => { ended = value }},
      currentTime: {configurable: true, get: () => at, set: value => { at = value; ended = false }},
    })
  }
  const finish = async () => {
    await untilTheCopyEnds()
    for (const said of ["pause", "ended"]) {
      Object.assign(a, {currentTime: a.duration, ended: true, paused: true})
      a.dispatchEvent(new Event(said))
    }
    await Promise.resolve()
    run(300)
  }
  return {...rig, finish}
}

const RETURNS = [["a hot cue", ({engine}) => engine.cueTo("a", 28_000)], ["the last loop", ({engine, run}) => {
  engine.loopControl("a", "reloop")
  run(600) // one lap of its half second
  engine.loopControl("a", "toggle")
}]]

for (const saysEnded of [false, true]) for (const [gesture, jump] of RETURNS) {
  test(`${gesture} brings a record back before its media element ends${saysEnded ? ", though it says it has" : ""}: the one started behind the fader is heard when it is over`, async t => {
    const rig = await endedInItsCopy(t, `back by ${gesture} ${saysEnded}`, {saysEnded}), {engine, run, finish} = rig
    engine.setAuto(true)
    jump(rig)
    run(300)
    assert.equal(engine.programDeck(), "a", "the room still hears it")
    engine.playPause("b")
    await Promise.resolve()
    run(300)
    assert.deepEqual([engine.snapshot().activeDeck, engine.programDeck()], ["b", "a"])
    await finish()
    assert.deepEqual([engine.snapshot().xfadePos, engine.programDeck()], [1, "b"])
  })
}

for (const [gesture, jump] of RETURNS) {
  test(`${gesture} brings a record back before its media element ends: the one the DJ took out stays out when it is over`, async t => {
    const rig = await endedInItsCopy(t, `out, back by ${gesture}`, {before: async ({engine, run}) => {
      engine.setAuto(true)
      engine.playPause("b")
      await Promise.resolve()
      run(300)
      for (const at of [1, 0]) { engine.setCrossfader(at); run(200) }
    }}), {engine, run, finish} = rig
    assert.deepEqual([engine.decks.b.takenOut, engine.snapshot().activeDeck], [true, "b"])
    jump(rig)
    run(300)
    assert.equal(engine.programDeck(), "a")
    await finish()
    assert.deepEqual([engine.snapshot().xfadePos, engine.programDeck()], [0, null])
  })
}

for (const broke of [false, true]) {
  test(`the last loop asked back before the media element ends, and the ${broke ? "file broke" : "browser stops the file all the same"}: the record is over`, async t => {
    const {engine, a, run} = await endedInItsCopy(t, `loop, broke ${broke}`, {saysEnded: !broke})
    if (broke) a.error = {code: 3}
    engine.loopControl("a", "reloop")
    if (!broke) for (const said of ["pause", "ended"]) {
      Object.assign(a, {ended: true, paused: true})
      a.dispatchEvent(new Event(said))
    }
    run(600)
    assert.deepEqual([engine.decks.a.wantsPlayback, engine.programDeck(), engine.sessionDeck()], [false, null, null])
  })
}

test("a hot cue on a record that has ended only places it", async t => {
  const {engine, a, run} = await endedInItsCopy(t, "over")
  for (const said of ["pause", "ended"]) {
    Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
    a.dispatchEvent(new Event(said))
  }
  engine.cueTo("a", 28_000)
  a.ended = false // the seek took it from the end
  run(300)
  assert.deepEqual([engine.decks.a.wantsPlayback, engine.decks.a.audible(), engine.decks.a.positionMs()], [false, false, 28_000])
})

test("a hot cue brings a record back before its media element ends: Auto goes on to the next one when it is over", async t => {
  const over = []
  const {engine, ctx, run, finish} = await endedInItsCopy(t, "back with a next", {callbacks: {trackEnded: e => over.push(e.trackId)}})
  const next = {id: "back with a next, the next", src: "r3", duration_ms: 30_000, bpm: 100}
  engine.cueTo("a", 28_000)
  engine.armHint({track: next, source_track_id: "back with a next a"})
  await loadPeaks(next.id, next.src, ctx)
  engine.setAuto(true)
  run(300)
  assert.equal(engine.programDeck(), "a")
  await finish()
  assert.deepEqual([engine.programDeck(), over], ["b", ["back with a next a"]])
})

test("the DJ mixed out of a record and left it running: it does not come back when the last one ends", async t => {
  const {engine, b, run} = await onAir(t)
  engine.setAuto(true)
  engine.setCrossfader(0)
  engine.playPause("b")
  await Promise.resolve()
  run(500)
  engine.setCrossfader(1)
  run(500)
  assert.equal(engine.programDeck(), "b")
  Object.assign(b, {ended: true, paused: true, currentTime: b.duration})
  b.dispatchEvent(new Event("ended"))
  run(500)
  assert.deepEqual([engine.snapshot().xfadePos, engine.programDeck()], [1, null])
})

test("a record the DJ closed and started again behind the fader is heard when the last one ends", async t => {
  const {engine, run, finish} = await behindTheLastOne(t)
  for (const at of [1, 0]) { engine.setCrossfader(at); run(200) }
  engine.playPause("b")
  engine.playPause("b")
  await Promise.resolve()
  for (let i = 0; i < 2; i++) engine.playPause("a")
  await Promise.resolve()
  run(300)
  assert.equal(engine.snapshot().activeDeck, "a")
  finish()
  assert.equal(engine.programDeck(), "b")
})

test("the last record's media element had stopped before its decoded copy ran out: its deck is free for the next one", async t => {
  const freed = []
  const {engine, a, b, ctx, run} = await engineRig(t, {deckFreed: e => freed.push(e.deck)})
  decode(t, ctx)
  a.duration = b.duration = 30
  for (const [id, src] of [["a", "r1"], ["b", "r2"]]) {
    engine.loadDeck(id, {id: `stalled ${id}`, src, duration_ms: 30_000, bpm: 100})
    await loadPeaks(`stalled ${id}`, src, ctx)
  }
  engine.setAuto(true)
  engine.setCrossfader(0)
  for (const id of ["b", "a"]) { engine.playPause(id); await Promise.resolve(); run(300) }
  engine.cueTo("a", 28_000)
  a.paused = true
  a.dispatchEvent(new Event("pause"))
  assert.equal(engine.programDeck(), "a")
  freed.length = 0
  for (let ms = 0; engine.decks.a.entry && ms < 4_000; ms += 10) { run(10); await Promise.resolve() }
  Object.assign(a, {ended: true, currentTime: a.duration})
  a.dispatchEvent(new Event("ended"))
  assert.deepEqual([engine.programDeck(), freed], ["b", ["a"]])
})

for (const auto of [true, false]) {
  test(`two decoded records run out almost together, before either media element says so (Auto ${auto ? "on" : "off"}): the set is over`, async t => {
    const over = []
    const {engine, a, b, ctx, run} = await engineRig(t, {trackEnded: e => over.push(e.trackId)})
    decode(t, ctx)
    a.duration = b.duration = 30
    const ids = {a: `twin ${auto} a`, b: `twin ${auto} b`}
    for (const [id, src] of [["a", "r1"], ["b", "r2"]]) {
      engine.loadDeck(id, {id: ids[id], src, duration_ms: 30_000, bpm: 100})
      await loadPeaks(ids[id], src, ctx)
    }
    engine.setAuto(auto)
    engine.setCrossfader(0)
    for (const id of ["b", "a"]) { engine.playPause(id); await Promise.resolve(); run(300) }
    engine.cueTo("b", 27_950)
    engine.cueTo("a", 28_000)
    for (const id of ["a", "b"]) {
      for (let ms = 0; engine.decks[id].entry && ms < 4_000; ms += 5) { run(5); await Promise.resolve() }
    }
    for (const el of [a, b]) for (const said of ["pause", "ended"]) {
      Object.assign(el, {ended: true, paused: true, currentTime: el.duration})
      el.dispatchEvent(new Event(said))
    }
    run(300)
    assert.deepEqual(over, [ids.b])
    assert.equal(engine.sessionDeck(), null)
  })
}

test("a record the DJ cut away from in the middle of a blend stays out when the last one ends", async t => {
  const {engine, b, run} = await onAir(t)
  engine.setAuto(true)
  assert.ok(engine.fireManual("crossfade").ok)
  await Promise.resolve()
  run(1500)
  engine.setCrossfader(1)
  run(300)
  for (let i = 0; i < 2; i++) engine.playPause("b")
  await Promise.resolve()
  run(300)
  assert.deepEqual([engine.programDeck(), engine.decks.a.audible()], ["b", true])
  Object.assign(b, {ended: true, paused: true, currentTime: b.duration})
  b.dispatchEvent(new Event("ended"))
  run(500)
  assert.deepEqual([engine.snapshot().xfadePos, engine.programDeck()], [1, null])
})

for (const hand of [false, true]) {
  test(`a scratch pad opened the fader on a record nobody had taken out: ${hand ? "the DJ closing it" : "giving the fader back"} ${hand ? "takes it out" : "does not"}`, async t => {
    globalThis.AudioWorkletNode = class extends SimNode {
      constructor(context) { super(context, "worklet"); this.port = {close() {}, postMessage() {}} }
    }
    t.after(() => { delete globalThis.AudioWorkletNode })
    const {engine, a, b, ctx, run} = await engineRig(t)
    decode(t, ctx)
    a.duration = b.duration = 30
    for (const [id, src] of [["a", "r1"], ["b", "r2"]]) {
      const record = {id: `pad ${hand} ${id}`, src, duration_ms: 30_000, bpm: 100}
      engine.loadDeck(id, record)
      await loadPeaks(record.id, src, ctx)
    }
    engine.setAuto(true)
    engine.setCrossfader(0)
    for (const id of ["b", "a"]) { engine.playPause(id); await Promise.resolve(); run(300) }
    assert.ok(engine.startAutoScratch("b", "baby").ok)
    for (let ms = 0; engine.snapshot().xfadePos !== .5 && ms < 2_000; ms += 10) run(10)
    assert.equal(engine.snapshot().xfadePos, .5)
    run(100)
    if (hand) engine.setCrossfader(0)
    engine.stopAutoScratch("b")
    await Promise.resolve()
    run(300)
    assert.deepEqual([engine.programDeck(), engine.snapshot().activeDeck, engine.snapshot().xfadePos], ["a", "a", 0])
    engine.cueTo("a", 28_000)
    for (let ms = 0; engine.decks.a.entry && ms < 4_000; ms += 10) { run(10); await Promise.resolve() }
    for (const said of ["pause", "ended"]) {
      Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
      a.dispatchEvent(new Event(said))
    }
    run(300)
    assert.deepEqual([engine.snapshot().xfadePos, engine.programDeck()], hand ? [0, null] : [1, "b"])
  })
}

test("the last record ends with the hand on the platter of the one behind the fader: letting go is heard", async t => {
  const moves = []
  const {engine, run, finish} = await behindTheLastOne(t, {xfadePos: e => moves.push(e)})
  engine.jogTouch("b", true)
  moves.length = 0
  finish()
  assert.deepEqual(moves, [], "the fader never moves under a hand on the platter")
  engine.jogTouch("b", false)
  await Promise.resolve()
  run(500)
  assert.equal(engine.programDeck(), "b")
})

// The hand is still placing the record behind the fader when the one the room hears is over.
for (const [auto, what, on] of [[true, "pause ended", "b"], [true, "ended", "b"], [false, "pause ended", null], [false, "error", "b"]]) {
  test(`the record the room heard is over under the hand on the next one (${what.replace(" ", ", ")}, Auto ${auto ? "on" : "off"}): letting go ${on ? "is heard" : "leaves the fader to the hand"}`, async t => {
    const moves = []
    const {engine, a, run} = await onAir(t, 9, {xfadePos: e => moves.push(e)})
    engine.setAuto(auto)
    engine.setCrossfader(0)
    engine.playPause("b")
    await Promise.resolve()
    run(500)
    engine.jogTouch("b", true)
    run(200)
    moves.length = 0
    if (what === "error") a.error = {code: 3}
    else Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
    for (const said of what.split(" ")) a.dispatchEvent(new Event(said))
    run(500)
    assert.deepEqual(moves, [], "the fader never moves under a hand on the platter")
    engine.jogTouch("b", false)
    await Promise.resolve()
    run(500)
    assert.equal(engine.programDeck(), on)
    assert.equal(engine.sessionDeck(), "b")
  })
}

for (const [what, act, held] of [
  ["the DJ moved the fader before letting go", e => { e.setCrossfader(.4); e.setCrossfader(0) }],
  ["PLAY started the other record again", e => e.playPause("a")],
  ["another player paused the booth under the hand", e => e.pauseAll()],
  ["the DJ had closed the level of the one that ran out", () => {}, e => e.setDeckLevel("a", 0)],
]) {
  test(`letting go of the platter leaves the fader where the DJ left it: ${what}`, async t => {
    const {engine, a, run} = await onAir(t)
    engine.setAuto(true)
    engine.setCrossfader(0)
    engine.playPause("b")
    await Promise.resolve()
    run(500)
    held?.(engine)
    engine.jogTouch("b", true)
    Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
    a.dispatchEvent(new Event("pause"))
    a.dispatchEvent(new Event("ended"))
    act(engine)
    engine.jogTouch("b", false)
    run(300)
    assert.equal(engine.snapshot().xfadePos, 0)
  })
}

test("the next record is still loading when the one the room hears is over: it starts with the fader open", async t => {
  const {engine, a, b, run} = await onAir(t)
  engine.setAuto(true)
  engine.setCrossfader(0)
  b.readyState = 0
  engine.playPause("b")
  run(200)
  Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
  a.dispatchEvent(new Event("pause"))
  a.dispatchEvent(new Event("ended"))
  b.readyState = 4
  b.dispatchEvent(new Event("canplay"))
  await Promise.resolve()
  run(500)
  assert.equal(engine.programDeck(), "b")
})

// The record the DJ asked for is still loading when the one the room hears is over.
async function loadingAtTheEnd(t, callbacks) {
  const rig = await onAir(t, 9, callbacks)
  const {engine, a, b, run} = rig
  engine.setAuto(true)
  engine.setCrossfader(0)
  b.readyState = 0
  engine.playPause("b")
  run(200)
  Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
  a.dispatchEvent(new Event("pause"))
  a.dispatchEvent(new Event("ended"))
  run(300)
  return {...rig, async arrive() {
    b.readyState = 4
    b.dispatchEvent(new Event("canplay"))
    await Promise.resolve()
    run(500)
  }, async goBack() { // the only record that works, on the side where the DJ left the fader
    a.ended = false
    a.currentTime = 0
    engine.playPause("a")
    await Promise.resolve()
    run(500)
  }}
}

for (const [what, fail] of [
  ["hangs", () => {}],
  ["breaks", ({b}) => { b.error = {code: 2}; b.dispatchEvent(new Event("error")) }],
  ["is refused by the browser", async ({b, arrive}) => { b.play = () => Promise.reject(new Error("refused")); await arrive(); await null }],
  ["is stopped by the DJ", ({engine}) => engine.playPause("b")],
  ["hangs under the DJ's hand on the platter", ({engine}) => { engine.jogTouch("b", true); engine.jogTouch("b", false) }],
]) {
  test(`a record that ${what} before its first sound leaves the fader where the DJ had it`, async t => {
    const rig = await loadingAtTheEnd(t), {engine} = rig
    await fail(rig)
    assert.equal(engine.snapshot().xfadePos, 0)
    await rig.goBack()
    assert.equal(engine.programDeck(), "a", "PLAY on the other record is heard")
  })
}

test("a record that arrives after the DJ went back to the other one stays behind the fader", async t => {
  const {engine, arrive, goBack} = await loadingAtTheEnd(t)
  await goBack()
  await arrive()
  assert.deepEqual([engine.snapshot().xfadePos, engine.programDeck()], [0, "a"])
})

const another = {id: "another", src: "r3", title: "another", duration_ms: 30_000, bpm: 100, markers: []}
for (const [what, meanwhile] of [
  ["PLAY twice on the record that is loading", ({engine}) => { engine.playPause("b"); engine.playPause("b") }],
  ["CUE on it, then PLAY", ({engine}) => { engine.cueButton("b", true); engine.cueButton("b", false); engine.playPause("b") }],
  ["CUE held on it, and PLAY keeps it going", ({engine}) => {
    for (const pressed of [true, false, true]) engine.cueButton("b", pressed)
    engine.playPause("b")
  }],
  ["another record in its place", ({engine}) => { engine.playPause("b"); engine.loadDeck("b", another); engine.playPause("b") }],
  ["it breaks, and the DJ plays another", ({engine, b}) => {
    b.error = {code: 2}
    b.dispatchEvent(new Event("error"))
    b.error = null
    engine.loadDeck("b", another)
    engine.playPause("b")
  }],
  ["CUE held on the other one", async ({engine, a, run}) => {
    a.ended = false
    a.currentTime = engine.decks.a.cueMs / 1000
    engine.cueButton("a", true)
    await Promise.resolve()
    assert.equal(engine.decks.a.cueState, "preview")
  }],
  ["the other one again, to its end", async ({a, goBack}) => {
    await goBack()
    Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
    for (const said of ["pause", "ended"]) a.dispatchEvent(new Event(said))
  }],
]) {
  test(`the room is empty and the next record is loading: ${what}. The first to sound is heard`, async t => {
    const rig = await loadingAtTheEnd(t), {engine} = rig
    await meanwhile(rig)
    rig.run(100)
    assert.equal(engine.snapshot().xfadePos, 0)
    await rig.arrive()
    assert.deepEqual([engine.snapshot().xfadePos, engine.programDeck()], [1, "b"])
  })
}

for (const [what, hand] of [
  ["stopped it", ({engine}) => engine.playPause("a")],
  ["holds its platter", ({engine}) => engine.jogTouch("a", true)],
  ["stopped it, and stopped the one loading before that", ({engine}) => { for (const id of ["b", "a", "b"]) engine.playPause(id) }],
]) {
  test(`the DJ went back to the other record and ${what}: a record that arrives then stays behind the fader`, async t => {
    const rig = await loadingAtTheEnd(t), {engine} = rig
    await rig.goBack()
    hand(rig)
    await rig.arrive()
    assert.deepEqual([engine.decks.b.audible(), engine.snapshot().xfadePos], [true, 0])
  })
}

test("CUE held on the record that arrived, and PLAY keeps it going: the room hears it", async t => {
  const {engine, b, run} = await loadingAtTheEnd(t)
  engine.playPause("b")
  b.readyState = 4
  engine.cueButton("b", true)
  await Promise.resolve()
  assert.deepEqual([engine.decks.b.cueState, engine.decks.b.audible(), engine.snapshot().xfadePos], ["preview", true, 0])
  engine.playPause("b")
  run(300)
  assert.equal(engine.programDeck(), "b")
})

for (const closed of [false, true]) {
  test(`the last record ends while another, asked for before its last PLAY, still loads: ${closed ? "the DJ closed that one, and it stays out" : "the room hears it when it arrives"}`, async t => {
    const over = [], {engine, a, b, run} = await onAir(t, 9, {trackEnded: e => over.push(e.trackId)})
    engine.setAuto(true)
    engine.setCrossfader(0)
    b.readyState = 0
    engine.playPause("b")
    for (let i = 0; i < 2; i++) engine.playPause("a")
    await Promise.resolve()
    if (closed) for (const at of [1, 0]) engine.setCrossfader(at)
    run(200)
    assert.equal(engine.snapshot().activeDeck, "a")
    Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
    for (const said of ["pause", "ended"]) a.dispatchEvent(new Event(said))
    assert.deepEqual([engine.snapshot().xfadePos, engine.snapshot().activeDeck, over], [0, "b", []])
    b.readyState = 4
    b.dispatchEvent(new Event("canplay"))
    await Promise.resolve()
    run(300)
    assert.deepEqual([engine.snapshot().xfadePos, engine.programDeck()], closed ? [0, null] : [1, "b"])
  })
}

for (const [arrives, first] of [[false, false], [true, false], [true, true]]) {
  test(`a scratch pad on a record that is loading, pressed ${first ? "before" : "after"} the other ends: ${arrives ? "it is heard when it arrives" : "the fader goes back, and the other record can be heard"}`, async t => {
    globalThis.AudioWorkletNode = class extends SimNode {
      constructor(context) { super(context, "worklet"); this.port = {close() {}, postMessage() {}} }
    }
    t.after(() => { delete globalThis.AudioWorkletNode })
    const rig = await loadingAtTheEnd(t), {engine, a, ctx, run} = rig
    const own = {...another, id: `under the pad ${arrives} ${first}`} // the page keeps what it decodes
    if (first) await rig.goBack()
    engine.playPause("b")
    engine.loadDeck("b", own)
    engine.playPause("b")
    decode(t, ctx)
    await loadPeaks(own.id, own.src, ctx)
    assert.ok(engine.startAutoScratch("b", "baby").ok)
    run(100)
    if (first) {
      Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
      for (const said of ["pause", "ended"]) a.dispatchEvent(new Event(said))
    }
    engine.stopAutoScratch("b")
    run(100)
    assert.equal(engine.snapshot().xfadePos, 0)
    await (arrives ? rig.arrive() : rig.goBack())
    assert.equal(engine.programDeck(), arrives ? "b" : "a")
  })
}

test("a record that arrives after the DJ moved the fader leaves it there", async t => {
  const {engine, arrive} = await loadingAtTheEnd(t)
  engine.setCrossfader(.4)
  engine.setCrossfader(0)
  await arrive()
  assert.equal(engine.snapshot().xfadePos, 0)
})

test("a resting MIDI fader does not take the opening from a record that is loading", async t => {
  const {engine, arrive} = await loadingAtTheEnd(t)
  engine.setCrossfader(1 / 127, 1 / 127)
  await arrive()
  assert.deepEqual([engine.snapshot().xfadePos, engine.programDeck()], [1, "b"])
})

test("CUE on a record that was loading does not open the fader to the preview", async t => {
  const {engine, b, run} = await loadingAtTheEnd(t)
  engine.cueButton("b", true)
  engine.cueButton("b", false)
  b.readyState = 4
  b.dispatchEvent(new Event("canplay"))
  engine.cueButton("b", true)
  await Promise.resolve()
  run(300)
  assert.deepEqual([engine.decks.b.cueState, engine.decks.b.audible(), engine.snapshot().xfadePos], ["preview", true, 0])
})

test("a hand on the platter of a record that is loading: it is heard once it plays", async t => {
  const {engine, arrive} = await loadingAtTheEnd(t)
  engine.jogTouch("b", true)
  engine.jogTouch("b", false)
  await arrive()
  assert.equal(engine.programDeck(), "b")
})

test("a record prepared from its waveform opens the fader when it sounds, not before", async t => {
  const {engine, a, b, ctx, run, track} = await onAir(t)
  engine.loadDeck("b", track("read from its waveform")) // the page keeps what it decodes
  engine.setAuto(true)
  engine.setCrossfader(0)
  let decoded
  ctx.decodeAudioData = () => new Promise(resolve => { decoded = resolve })
  t.after(() => { delete ctx.decodeAudioData })
  t.mock.method(globalThis, "fetch", async () => new Response(new ArrayBuffer(8)))
  engine.cueTo("b", 5_000)
  engine.playPause("b")
  run(100)
  Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
  a.dispatchEvent(new Event("ended"))
  for (let i = 0; i < 9; i++) await null
  run(300)
  assert.equal(engine.snapshot().xfadePos, 0)
  assert.ok(decoded, "the waveform is being read")
  decoded(stereoRecord())
  for (let i = 0; i < 9; i++) await null
  run(300)
  assert.ok(engine.decks.b.entry)
  assert.equal(engine.programDeck(), "b")
  assert.equal(b.error, null)
})

test("a fader the DJ moved after the end answers every MIDI step while the hand holds the platter", async t => {
  const {engine, a, run} = await onAir(t)
  engine.setAuto(true)
  engine.setCrossfader(0)
  engine.playPause("b")
  await Promise.resolve()
  run(500)
  engine.jogTouch("b", true)
  Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
  a.dispatchEvent(new Event("ended"))
  const seen = [1, 2, 1].map(step => {
    engine.setCrossfader(step / 127, 1 / 127)
    return Math.round(engine.snapshot().xfadePos * 127)
  })
  assert.deepEqual(seen, [0, 2, 1])
})

test("a record that breaks while it loads behind the fader does not move it", async t => {
  const {engine, b, run} = await onAir(t)
  engine.playPause("a")
  engine.setCrossfader(0)
  b.readyState = 0
  engine.playPause("b")
  run(100)
  b.error = {code: 3}
  b.dispatchEvent(new Event("error"))
  assert.equal(engine.snapshot().xfadePos, 0)
})

test("a resting MIDI fader does not take the opening from the hand on the platter", async t => {
  const {engine, a, run} = await onAir(t)
  engine.setAuto(true)
  engine.setCrossfader(0)
  engine.playPause("b")
  await Promise.resolve()
  run(500)
  engine.jogTouch("b", true)
  Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
  a.dispatchEvent(new Event("ended"))
  engine.setCrossfader(1 / 127, 1 / 127)
  engine.jogTouch("b", false)
  run(300)
  assert.equal(engine.snapshot().xfadePos, 1)
  engine.setCrossfader(1 - 1 / 127, 1 / 127)
  assert.notEqual(engine.snapshot().xfadePos, 1, "the fader answers every step again")
})

test("a touch that opened nothing leaves no order behind for the next one", async t => {
  const {engine, a, run} = await onAir(t)
  engine.setAuto(true)
  engine.setCrossfader(0)
  engine.playPause("b")
  await Promise.resolve()
  run(500)
  engine.jogTouch("b", true)
  Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
  a.dispatchEvent(new Event("ended"))
  a.currentTime = 5
  engine.playPause("a")
  engine.jogTouch("b", false)
  for (let i = 0; i < 2; i++) engine.playPause("b") // stops it, then starts it behind the fader again
  await Promise.resolve()
  run(300)
  assert.deepEqual([engine.snapshot().activeDeck, engine.programDeck()], ["b", "a"])
  engine.jogTouch("b", true)
  engine.jogTouch("b", false)
  run(300)
  assert.equal(engine.programDeck(), "a")
})

test("a later touch of the platter does not open a fader the DJ closed since", async t => {
  const {engine, a, run} = await onAir(t)
  engine.setAuto(true)
  engine.setCrossfader(0)
  engine.playPause("b")
  await Promise.resolve()
  run(500)
  engine.jogTouch("b", true)
  Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
  a.dispatchEvent(new Event("ended"))
  engine.jogTouch("b", false)
  run(300)
  assert.equal(engine.snapshot().xfadePos, 1)
  engine.setCrossfader(0)
  engine.jogTouch("b", true)
  engine.jogTouch("b", false)
  run(300)
  assert.equal(engine.snapshot().xfadePos, 0)
})

test("a record that runs out inside its own passage leaves the fader to the passage", async t => {
  const moves = []
  const {engine, a, run} = await onAir(t, 9, {xfadePos: e => moves.push(e)})
  engine.setAuto(true)
  assert.ok(engine.fireManual("fade").ok)
  await Promise.resolve()
  run(300)
  const before = moves.length
  Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
  a.dispatchEvent(new Event("ended"))
  assert.equal(moves.length, before)
  run(3000)
  assert.equal(engine.programDeck(), "b")
})

for (const [what, hold, event] of [
  ["the record on air is stopped", e => e.playPause("b"), "ended"],
  ["CUE holds the record on air", e => e.cueButton("b", true), "ended"],
  ["the one that breaks was already stopped", e => e.playPause("a"), "error"],
]) {
  test(`the fader stays where the DJ left it: ${what}`, async t => {
    const moves = []
    const {engine, a, run} = await onAir(t, 9, {xfadePos: e => moves.push(e)})
    engine.setAuto(true)
    engine.setCrossfader(0)
    engine.playPause("b")
    await Promise.resolve()
    run(500)
    hold(engine)
    run(100)
    moves.length = 0
    if (event === "error") a.error = {code: 3}
    else Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
    a.dispatchEvent(new Event(event))
    run(200)
    assert.deepEqual(moves, [])
  })
}

test("the next record waiting for a deck does not call off the DJ's drop between two playing records", async t => {
  const started = []
  const {engine, run, track} = await onAir(t, 9, {transitionStarted: e => started.push([e.type, e.toTrackId])})
  let paint
  t.mock.method(globalThis, "requestAnimationFrame", fn => { paint = fn; return 1 })
  assert.ok(engine.fireManual("fade").ok)
  await Promise.resolve()
  run(1300)
  paint(performance.now())
  assert.equal(engine.fireManual("brake").to, "a")
  await Promise.resolve()
  // console.js asks again on every frame until the deck is free.
  for (let i = 0; i < 30; i++) {
    engine.armHint({track: track("three"), source_track_id: engine.decks[engine.snapshot().activeDeck].trackId})
    run(100)
    await Promise.resolve()
    paint(performance.now())
  }
  assert.deepEqual(started, [["fade", "two"], ["brake", "one"]])
  assert.equal(engine.programDeck(), "a")
})

test("a drop between two records leaves nothing behind: a breather's next record can still be changed", async t => {
  const {engine, a, b, run, track} = await onAir(t)
  let paint
  t.mock.method(globalThis, "requestAnimationFrame", fn => { paint = fn; return 1 })
  engine.setAuto(true)
  assert.ok(engine.fireManual("fade").ok)
  await Promise.resolve()
  run(1300)
  paint(performance.now())
  assert.ok(engine.fireManual("brake").ok)
  await Promise.resolve()
  run(3000)
  assert.equal(engine.programDeck(), "a")
  engine.armHint({track: track("three"), transition: {type: "echo", breather: true, gap_ms: 1000}, source_track_id: "one"})
  Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
  a.dispatchEvent(new Event("ended"))
  let land
  b.play = () => new Promise(resolve => { b.paused = false; land = resolve })
  run(1500)
  assert.ok(land, "the next record is starting")
  engine.armHint({track: track("four"), transition: null, source_track_id: "one"})
  assert.equal(engine.decks.b.trackId, "four")
})

test("a drop back to a record that runs out first leaves the other one playing", async t => {
  const {engine, a, b, run} = await onAir(t)
  let paint
  t.mock.method(globalThis, "requestAnimationFrame", fn => { paint = fn; return 1 })
  assert.ok(engine.fireManual("fade").ok)
  await Promise.resolve()
  run(1600)
  paint(performance.now())
  assert.ok(engine.fireManual("brake").ok)
  await Promise.resolve()
  run(200)
  Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
  a.dispatchEvent(new Event("ended"))
  for (let i = 0; i < 40; i++) { run(100); await Promise.resolve() }
  assert.equal(engine.programDeck(), "b")
  assert.ok(!b.paused)
})

// A blend on its way, the brake fired to finish it, and a pause on the record that leaves.
async function stopDuringBrake(t, first, {before = () => {}, after = () => {}} = {}) {
  const said = [], tell = name => e => said.push([name, e.type ?? e.trackId ?? e.kind])
  const rig = await onAir(t, 9, {deckStarted: tell("started"), transitionStarted: tell("passed"),
    transitionCancelled: tell("cancelled"), programScore: tell("score")})
  const {engine, run} = rig
  assert.ok(engine.fireManual(first).ok)
  await Promise.resolve()
  run(700)
  assert.deepEqual(engine.fireManual("brake"), {ok: true, from: "a", to: "b", type: "brake"})
  await Promise.resolve()
  run(200)
  before(rig)
  said.length = 0
  engine.playPause("a")
  await Promise.resolve()
  run(300)
  after(rig)
  run(2700)
  return {...rig, said}
}

for (const first of ["crossfade", "echo"]) {
  test(`stopping the record a brake leaves lands it on the one that already plays, after ${first}`, async t => {
    const {engine, a, said} = await stopDuringBrake(t, first), {a: left, b: stays} = engine.decks
    assert.equal(a.paused, true)
    assert.equal(engine.programDeck(), "b")
    assert.equal(engine.snapshot().xfadePos, 1)
    assert.ok(stays.gain.gain.value > 0.99, `B stays at ${stays.gain.gain.value.toFixed(2)} of its level`)
    assert.deepEqual(said, [["passed", "brake"]])
    assert.deepEqual([left.dry.gain.value, left.echoSend.gain.value, left.playbackRate].map(v => +v.toFixed(2)), [1, 0, 1])
  })
}

test("stopping the record a brake leaves keeps the level the DJ gave the other one", async t => {
  const {engine} = await stopDuringBrake(t, "crossfade", {before: ({engine}) => engine.setDeckLevel("b", 0.3)})
  assert.ok(Math.abs(engine.decks.b.gain.gain.value - 0.3) < 0.01, `B is at ${engine.decks.b.gain.gain.value.toFixed(2)}`)
})

test("what the DJ sets on the record stopped during a brake stays", async t => {
  const {engine} = await stopDuringBrake(t, "crossfade", {after: ({engine}) => {
    engine.setRate("a", 1.04)
    engine.setDeckLevel("a", 0.5)
  }})
  assert.deepEqual([engine.decks.a.playbackRate, engine.decks.a.controls.level], [1.04, 0.5])
})

test("stopping a record during a brake into one that ran out is still a pause", async t => {
  const {engine, a, b, said} = await stopDuringBrake(t, "crossfade", {before: ({b}) => {
    Object.assign(b, {ended: true, paused: true, currentTime: b.duration})
    b.play = () => assert.fail("nothing starts over the DJ's pause")
  }})
  assert.deepEqual([a.paused, b.paused, engine.programDeck()], [true, true, null])
  assert.deepEqual(said, [["cancelled", "one"]])
})

test("X after stopping the record a brake was leaving brings it back whole", async t => {
  const {engine, run} = await stopDuringBrake(t, "crossfade")
  assert.equal(engine.cancelTransition().ok, true)
  await Promise.resolve()
  run(1000)
  assert.equal(engine.programDeck(), "a")
  assert.equal(engine.decks.a.playbackRate, 1)
  assert.equal(engine.decks.b.audible(), false)
})

test("stopping the record a brake leaves for one that has not started is still a pause", async t => {
  const passed = [], {ctx, engine, a, b, run, track} = await engineRig(t, {transitionStarted: e => passed.push(e.type)})
  decode(t, ctx)
  await loadPeaks("r2", "r2", ctx)
  engine.loadDeck("a", track("r1"), {autoplay: true})
  engine.loadDeck("b", track("r2"))
  await Promise.resolve()
  a.currentTime = 9
  run(1)
  assert.ok(engine.fireManual("brake").ok)
  await Promise.resolve()
  run(200)
  assert.deepEqual(passed, [], "the brake is still on its way")
  engine.playPause("a")
  await Promise.resolve()
  run(3000)
  assert.deepEqual([a.paused, b.paused, engine.programDeck()], [true, true, null])
  assert.deepEqual(passed, [])
})

// Deck A holds a decoded record that ran out, and B plays.
async function besideEndedRecord(t, name) {
  const rig = await engineRig(t), {ctx, engine, a, b, run, track} = rig
  decode(t, ctx)
  for (const el of [a, b]) {
    el.duration = 30
    // As in the HTML spec: PLAY on an element that reached its end starts it over.
    const play = el.play
    el.play = () => { if (el.ended) el.currentTime = 0; return play.call(el) }
  }
  const [over, live] = ["r1", "r2"].map(src => ({...track(`${src}-${name}`), src, duration_ms: 30_000}))
  for (const record of [over, live]) await loadPeaks(record.id, record.src, ctx)
  engine.loadDeck("a", over, {autoplay: true})
  await Promise.resolve()
  Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
  a.dispatchEvent(new Event("ended"))
  engine.loadDeck("b", live, {autoplay: true})
  await Promise.resolve()
  run(2000)
  assert.equal(engine.programDeck(), "b")
  return {...rig, over, play: async ms => { for (let at = 0; at < ms; at += 100) { await Promise.resolve(); run(100) } }}
}

for (const type of ["cut", "fade", "brake"]) {
  test(`a ${type} into a record left at its end starts it over`, async t => {
    const {engine, play} = await besideEndedRecord(t, type)
    assert.ok(engine.fireManual(type).ok)
    await play(9000)
    assert.equal(engine.programDeck(), "a")
    assert.ok(engine.decks.a.positionMs() > 5000 && engine.decks.a.positionMs() < 10_000, `A is at ${engine.decks.a.positionMs()} ms`)
  })
}

test("a passage into an ended record, called off before it starts, leaves the queue's entry point alone", async t => {
  const {engine, a, over, play} = await besideEndedRecord(t, "called-off")
  const starts = a.play
  a.play = () => new Promise(() => Object.assign(a, {paused: false, ended: false, currentTime: 0}))
  assert.ok(engine.fireManual("fade").ok)
  assert.equal(engine.cancelTransition().ok, true)
  a.play = starts
  await play(500)
  engine.armHint({track: over, source_track_id: engine.decks.b.trackId, transition: {type: "cut", to_ms: 12_000}})
  assert.ok(engine.fireHint().ok)
  await play(1000)
  assert.equal(engine.programDeck(), "a")
  assert.ok(Math.abs(engine.decks.a.positionMs() - 13_000) < 200, `A is at ${engine.decks.a.positionMs()} ms`)
})

test("the fader opens before the next record of the set takes the deck that ran out", async t => {
  let next = null
  const {engine, a, run, track} = await onAir(t, 9, {deckFreed: ({deck}) => deck === "a" && next && engine.armHint(next)})
  engine.setAuto(true)
  engine.setCrossfader(0)
  engine.playPause("b")
  await Promise.resolve()
  run(500)
  next = {track: track("three"), transition: null, source_track_id: "two"}
  Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
  a.dispatchEvent(new Event("pause")) // a browser says this first, and the deck is free by then
  Object.assign(a, {ended: false})
  a.dispatchEvent(new Event("ended"))
  run(500)
  assert.equal(engine.decks.a.trackId, "three")
  assert.equal(engine.programDeck(), "b")
})

for (const [what, hold] of [
  ["the DJ had closed the level of the one that ran out", e => e.setDeckLevel("a", 0)],
  ["a drop into the record on air is still landing", e => e.fireManual("brake")],
  ["the one that ran out repeats a loop", e => e.beatLoop("a", 4)],
]) {
  test(`the fader stays where the DJ left it: ${what}`, async t => {
    const moves = []
    const {engine, a, run} = await onAir(t, 9, {xfadePos: e => moves.push(e)})
    engine.setAuto(true)
    engine.setCrossfader(0)
    engine.playPause("b")
    await Promise.resolve()
    run(500)
    hold(engine)
    await Promise.resolve()
    run(200)
    moves.length = 0
    Object.assign(a, {ended: true, paused: true, currentTime: a.duration})
    a.dispatchEvent(new Event("pause"))
    assert.deepEqual(moves, [])
    a.dispatchEvent(new Event("ended"))
    assert.deepEqual(moves, [])
  })
}

test("a pause the browser made on its own does not move the fader", async t => {
  const moves = []
  const {engine, a, run} = await onAir(t, 9, {xfadePos: e => moves.push(e)})
  engine.setAuto(true)
  engine.setCrossfader(0)
  engine.playPause("b")
  await Promise.resolve()
  run(500)
  moves.length = 0
  a.paused = true
  a.dispatchEvent(new Event("pause"))
  assert.deepEqual(moves, [])
})

test("a record already open on the deck starts without opening it again, from where the server says", async t => {
  const {engine, b, run} = await onAir(t)
  const next = {...{id: "two", src: "two", duration_ms: 60_000, bpm: 120}}
  let opened = 0
  const {load} = b
  b.load = () => { opened++; load.call(b) }
  engine.setRate("b", 1.04)
  engine.cueTo("b", 3_000)
  assert.ok(engine.loadDeck("b", next, {autoplay: true, atMs: 3_000}))
  await Promise.resolve()
  run(500)
  assert.equal(opened, 0)
  assert.ok(Math.abs(b.currentTime - 3.5) < .05, `${b.currentTime}`)
  assert.equal(b.playbackRate, 1)
  assert.equal(engine.programDeck(), "b")
})

for (const [why, spoil, other] of [["broke", b => { b.error = {code: 3} }], ["is still opening", b => { b.readyState = 0 }],
  ["rests somewhere else", b => { b.currentTime = 20 }], ["is still on its way there", b => { b.seeking = true }],
  ["is parked elsewhere, with a clock that does not say so yet", (b, engine) => { engine.decks.b._pendingSeekMs = 20_000 }],
  ["comes from another file", () => {}, {src: "two again"}], ["is not the one on the deck", () => {}, {id: "three"}]]) {
  test(`a record that ${why} is opened again`, async t => {
    const {engine, b, track} = await onAir(t)
    let opened = 0
    const {load} = b
    b.load = () => { opened++; b.error = null; load.call(b) }
    spoil(b, engine)
    engine.loadDeck("b", {...track("two"), ...other}, {autoplay: true})
    assert.equal(opened, 1)
  })
}

// The DJ brings the next record in by hand and leaves the first one running, closed by the
// crossfader or by its own level. The one after it waits for that deck.
async function leftRunning(t, close, callbacks) {
  const rig = await onAir(t, 9, callbacks), {engine, run, track} = rig
  engine.playPause("b")
  await Promise.resolve()
  engine.setCrossfader(.5)
  close(engine)
  run(500)
  assert.equal(engine.snapshot().activeDeck, "b")
  assert.ok(engine.decks.a.audible(), "the first record still runs")
  // console.js asks again on every frame.
  const ask = () => engine.armHint({track: track("three"), transition: null, source_track_id: "two"})
  return {...rig, ask}
}

const CLOSED = {fader: engine => engine.setCrossfader(1), level: engine => engine.setDeckLevel("a", 0)}

const ends = el => { Object.assign(el, {ended: true, paused: true, currentTime: el.duration}); el.dispatchEvent(new Event("ended")) }

const fails = el => { el.error = {code: 3}; el.dispatchEvent(new Event("error")); el.error = null }

for (const [by, close] of Object.entries(CLOSED)) {
  test(`the record on air ends over one closed by its ${by}: Auto goes on to the one that waits`, async t => {
    const started = []
    const {engine, b, ask, run} = await leftRunning(t, close, {transitionStarted: e => started.push(e.toTrackId)})
    engine.setAuto(true)
    assert.equal(ask(), false, "its deck is busy")
    ends(b)
    assert.equal(ask(), "a")
    await Promise.resolve()
    run(500)
    assert.deepEqual(started, ["three"])
    assert.equal(engine.programDeck(), "a")
  })

  test(`the record on air ends over one closed by its ${by}, with nothing after it: the DJ can still open it`, async t => {
    const {engine, b, run} = await leftRunning(t, close)
    engine.setAuto(true)
    ends(b)
    assert.ok(engine.decks.a.audible(), "it was not stopped")
    engine.setDeckLevel("a", 1)
    engine.setCrossfader(0)
    run(200)
    assert.equal(engine.programDeck(), "a")
  })
}

test("the next record gave up waiting before the one on air ended: the queue is asked at once", async t => {
  const ended = []
  const {engine, a, b, ask} = await leftRunning(t, CLOSED.fader, {trackEnded: e => ended.push(e.trackId)})
  engine.setAuto(true)
  ask()
  ends(b)
  a.dispatchEvent(new Event("pause")) // nobody asks for the deck again
  assert.deepEqual(ended, ["two"])
  assert.equal(engine.sessionDeck(), null)
})

for (const [why, change] of [
  ["left the queue", ({engine}) => engine.clearHint()],
  ["follows another record", ({engine, track}) => engine.armHint({track: track("four"), source_track_id: null})],
]) {
  test(`the hidden record keeps its deck when the one that waited ${why}`, async t => {
    const rig = await leftRunning(t, CLOSED.fader)
    rig.engine.setAuto(true)
    rig.ask()
    change(rig)
    ends(rig.b)
    assert.equal(rig.a.paused, false)
  })
}

test("a first record closed by its level, with nothing after it, outlives the blend that was taking it out", async t => {
  const {engine, b, run} = await onAir(t)
  assert.ok(engine.fireManual("crossfade").ok)
  await Promise.resolve()
  run(1000)
  engine.setDeckLevel("a", 0)
  run(200)
  fails(b)
  run(12_000)
  engine.setDeckLevel("a", 1)
  run(500)
  assert.equal(engine.programDeck(), "a", "the DJ opens it again")
})

test("PLAY on a broken file over a record closed by its level: the replacement starts at once", async t => {
  const errors = []
  const {engine, b, run, track} = await onAir(t, 9, {deckError: e => errors.push(e.wasPlaying)})
  engine.setDeckLevel("a", 0)
  run(200)
  b.play = () => new Promise(() => {})
  engine.playPause("b")
  engine.armHint({track: track("three"), source_track_id: "two"})
  fails(b)
  assert.deepEqual(errors, [true])
  assert.ok(engine.loadDeck("a", track("three"), {autoplay: true}))
})

test("the record on air ends over one still in the mix: that one has the floor", async t => {
  const {engine, b, ask} = await leftRunning(t, () => {})
  engine.setAuto(true)
  ask()
  ends(b)
  assert.equal(engine.programDeck(), "a")
})

for (const auto of [false, true]) {
  test(`the hidden record keeps its deck ${auto ? "while the DJ previews it" : "when Auto is off"}`, async t => {
    const {engine, a, b, ask, run} = await leftRunning(t, CLOSED.fader)
    engine.setAuto(auto)
    if (auto) {
      engine.playPause("a")
      for (const pressed of [true, false, true]) engine.cueButton("a", pressed)
      await Promise.resolve()
      run(100)
    }
    assert.equal(ask(), false, "its deck is busy")
    ends(b)
    assert.equal(a.paused, false)
  })
}

test("a record that runs out while it blends in does not stop the one going out", async t => {
  const {engine, b, run, track} = await onAir(t)
  engine.setAuto(true)
  engine.setTransitionLength(8)
  assert.ok(engine.fireManual("fade").ok)
  await Promise.resolve()
  engine.armHint({track: track("three"), source_track_id: "two"})
  run(2150) // the fade is almost over: the fader hides the first record
  ends(b)
  run(500)
  assert.equal(engine.programDeck(), "a")
})

test("a record that runs out while it blends in gives the fader back to the one going out", async t => {
  const {engine, b, run} = await onAir(t)
  engine.setAuto(true)
  engine.setTransitionLength(12)
  assert.ok(engine.fireManual("crossfade").ok)
  await Promise.resolve()
  run(2000)
  engine.setCrossfader(1)
  run(200)
  ends(b)
  run(500)
  assert.equal(engine.programDeck(), "a")
})

test("the record on air fails over one closed by its level: the replacement starts at once", async t => {
  const errors = []
  const {engine, b, track, ask} = await leftRunning(t, CLOSED.level, {deckError: e => errors.push(e)})
  ask()
  fails(b)
  assert.deepEqual(errors, [{deck: "b", trackId: "two", wasPlaying: true}])
  assert.ok(engine.loadDeck("a", track("three"), {autoplay: true}))
})

for (const [where, close] of [["during the blend", null], ["behind the closed fader too", CLOSED.fader]]) {
  test(`a first record closed by its level ${where} does not come back unheard`, async t => {
    const errors = [], rig = close ? await leftRunning(t, close, {deckError: e => errors.push(e)}) : await onAir(t, 9, {deckError: e => errors.push(e)})
    const {engine, b, run, track} = rig
    if (!close) {
      assert.ok(engine.fireManual("crossfade").ok)
      await Promise.resolve()
      run(1000)
    }
    engine.setDeckLevel("a", 0)
    run(200)
    engine.armHint({track: track("three"), source_track_id: "two"})
    fails(b)
    assert.deepEqual(errors, [{deck: "b", trackId: "two", wasPlaying: true}])
    assert.ok(engine.loadDeck("a", track("three"), {autoplay: true}))
  })
}

test("the record on air fails under the hand on its platter: the hidden one is heard again", async t => {
  const {engine, b, run} = await leftRunning(t, CLOSED.fader)
  engine.jogTouch("b", true)
  run(100)
  fails(b)
  engine.jogTouch("b", false)
  run(500)
  assert.equal(engine.programDeck(), "a")
})

for (const refused of [false, true]) {
  test(`PLAY under a fader already moved across ${refused ? "is refused" : "opens a broken file"}: the first record is heard again`, async t => {
    const {engine, b, run} = await onAir(t)
    engine.setCrossfader(1)
    run(100)
    let settle
    b.play = () => new Promise((_, reject) => { settle = reject })
    engine.playPause("b")
    if (refused) settle(new DOMException("refused", "NotAllowedError"))
    else fails(b)
    for (let i = 0; i < 6; i++) await null
    run(500)
    assert.equal(engine.programDeck(), "a")
  })
}

// The file of the record on air broke, and the room goes on hearing its decoded copy.
// Browsers differ: the error may leave the element paused or not.
async function brokenOnAir(t, name, {copy = true, paused = true, readyState = 4} = {}) {
  const said = [], rig = await engineRig(t, {
    transitionCancelled: e => said.push(["cancelled", e.trackId]),
    deckError: e => said.push(["error", e.trackId, e.wasPlaying]),
  })
  const {ctx, engine, a, b, run, track} = rig
  decode(t, ctx)
  const [on, next] = [["r1", 95], ["r2", 100]].map(([src, bpm]) => ({...track(`${src}-${name}`), src, bpm}))
  if (copy) for (const record of [on, next]) await loadPeaks(record.id, record.src, ctx)
  engine.loadDeck("a", on, {autoplay: true})
  engine.loadDeck("b", next)
  await Promise.resolve()
  a.currentTime = 9
  run(1)
  const breaks = () => {
    a.play = () => Promise.reject(Object.assign(new Error("broken"), {name: "NotSupportedError"}))
    Object.assign(a, {error: {code: 3}, paused, readyState})
    a.dispatchEvent(new Event("error"))
  }
  const wait = async ms => { for (let at = 0; at < ms; at += 100) { await Promise.resolve(); run(100) } }
  return {...rig, on, said, breaks, wait}
}

for (const [when, ms] of [["during the passage", 1_000], ["after the passage", 12_000]]) {
  test(`X ${when} brings back a record whose file broke on air`, async t => {
    const {engine, on, said, breaks, wait} = await brokenOnAir(t, `x-${ms}`)
    breaks()
    await wait(1_000)
    assert.equal(engine.programDeck(), "a", "its copy plays on")
    assert.ok(engine.fireManual("crossfade").ok)
    await wait(ms)
    const left = engine.decks.a.positionMs()
    assert.ok(engine.cancelTransition().ok)
    await wait(1_000)
    assert.equal(engine.programDeck(), "a")
    assert.ok(Math.abs(engine.decks.a.positionMs() - left - 1_000) < 200, `A went from ${left} to ${engine.decks.a.positionMs()} ms`)
    assert.ok(engine.decks.a.gain.gain.value > .9)
    assert.deepEqual(said, [["cancelled", on.id]])
  })
}

for (const [playing, type] of [["copy", "crossfade"], ["file", "crossfade"], ["copy", "spinback"]]) {
  test(`X after a ${type} brings back a good record, playing from its ${playing}, that WebKit has not buffered again`, async t => {
    globalThis.AudioWorkletNode = class extends SimNode { port = {postMessage() {}, close() {}} }
    t.after(() => { delete globalThis.AudioWorkletNode })
    const {engine, a, on, said, wait} = await brokenOnAir(t, `x-stalled-${playing}-${type}`)
    if (playing === "copy") engine.cueTo("a", 9_000) // a positioned start plays from the decoded copy
    await wait(1_000)
    assert.equal(!!engine.decks.a.entry, playing === "copy")
    assert.ok(engine.fireManual(type).ok)
    await wait(12_000)
    assert.equal(engine.programDeck(), "b")
    a.readyState = 2 // the media waits for a canplay that does not come
    const left = engine.decks.a.platterTime() * 1000
    assert.ok(engine.cancelTransition().ok)
    await wait(1_000)
    assert.equal(engine.programDeck(), "a")
    assert.ok(Math.abs(engine.decks.a.positionMs() - left - 1_000) < 200, `A went from ${left} to ${engine.decks.a.positionMs()} ms`)
    assert.deepEqual(said, [["cancelled", on.id]])
  })
}

test("X on a broken record with no copy says that it cannot play", async t => {
  const {engine, on, said, breaks, wait} = await brokenOnAir(t, "x-none", {copy: false})
  assert.ok(engine.fireManual("crossfade").ok)
  await wait(1_000)
  breaks()
  await wait(500)
  said.length = 0
  assert.ok(engine.cancelTransition().ok)
  await wait(500)
  assert.equal(engine.sessionDeck(), null)
  assert.deepEqual(said, [["cancelled", on.id], ["error", on.id, true]])
})

for (const paused of [true, false]) {
  test(`X in a breather starts a broken record over, ${paused ? "paused" : "not paused"} by the error`, async t => {
    const {engine, a, on, said, track, breaks, wait} = await brokenOnAir(t, `x-gap-${paused}`, {paused})
    engine.setAuto(true)
    Object.assign(a, {duration: 30, currentTime: 28})
    breaks()
    await wait(100)
    engine.armHint({track: {...track(`next-gap-${paused}`), src: "r2"},
      transition: {type: "echo", breather: true, from_ms: 29_000, to_ms: 0, gap_ms: 4_000}})
    await wait(3_000)
    assert.equal(engine.decks.a.audible(), false, "the copy is over and the room rests")
    assert.ok(engine.cancelTransition().ok)
    await wait(1_000)
    assert.equal(engine.programDeck(), "a")
    assert.ok(Math.abs(engine.decks.a.positionMs() - 1_000) < 200, `A is at ${engine.decks.a.positionMs()} ms`)
    assert.deepEqual(said, [["cancelled", on.id]])
  })
}

test("X during a scratch out of a broken record leaves its playhead moving", async t => {
  globalThis.AudioWorkletNode = class extends SimNode { port = {postMessage() {}, close() {}} }
  t.after(() => { delete globalThis.AudioWorkletNode })
  const {engine, breaks, wait} = await brokenOnAir(t, "x-scratch", {readyState: 1})
  breaks()
  await wait(1_000)
  assert.ok(engine.fireManual("spinback").ok)
  await wait(300)
  assert.ok(engine.cancelTransition().ok)
  await wait(3_000)
  const {a} = engine.decks
  assert.equal(engine.programDeck(), "a")
  assert.equal(a.playPending, false)
  assert.ok(Math.abs(a.platterTime() * 1000 - a.positionMs()) < 50, `the platter is at ${a.platterTime()} s and the sound at ${a.positionMs()} ms`)
})
