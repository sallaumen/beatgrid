// Guards of the one-click effects that had no test able to fail: what takes an effect off a
// deck, what keeps a throw off a second singer, what keeps added sound under full scale, and
// whether the newer effects open at all. On the simulated audio clock (support/sim_audio.mjs):
// params keep their automation and nodes keep their wiring, so a test reads what a gain is
// worth while the record plays, not which calls were made.
import assert from "node:assert/strict"
import test from "node:test"
import {SimContext, SimNode} from "./support/sim_audio.mjs"
import {engineRig, fxRig} from "./support/sim_rig.mjs"
import {bandPhrase} from "../../assets/js/dj/fx_band.js"
import {harmonicLayer, harmonicRateSafe, prepareHarmonic} from "../../assets/js/dj/fx_harmonic.js"
import {nextProfileBoundary} from "../../assets/js/dj/fx_profile_switch.js"
import {planRoteiro} from "../../assets/js/dj/fx_roteiro.js"
import {suspensionProfile} from "../../assets/js/dj/fx_tonal.js"
import {finaleSpot} from "../../assets/js/dj/fx_visuals.js"
import {createRemixHeadroom} from "../../assets/js/dj/remix_headroom.js"

// 120 BPM everywhere: a beat is 500 ms, a bar 2 s.
const block = (fromMs, landMs) => ({move: {id: `m@${landMs}`, fromMs, landMs, label: null}})
const peakOf = samples => samples.reduce((max, x) => Math.max(max, Math.abs(x)), 0)
const record = (rate, seconds, fn, channels = 1) => {
  const pcm = Float32Array.from({length: rate * seconds}, (_, i) => fn(i / rate))
  return {sampleRate: rate, length: pcm.length, duration: seconds, numberOfChannels: channels, getChannelData: () => pcm}
}
const tone = (rate, seconds, level) => record(rate, seconds, t => level * Math.sin(2 * Math.PI * 440 * t))
// Plays until the needle is at `ms` of the record.
const playTo = ({at, deck}, ms) => at(Math.round(ms - deck.position))
const created = (ctx, type) => [...ctx.nodes].filter(node => node.type === type)
// Wiring is compared by node id: a failed deep comparison of whole nodes would print the graph.
const ids = nodes => [...nodes].map(node => node.id)

// ── The engine takes the deck back ───────────────────────────────────────────────────────

async function onAir(t, atS = 9) {
  const rig = await engineRig(t)
  const {engine, track, run, a} = rig
  engine.loadDeck("a", track("one"), {autoplay: true})
  await Promise.resolve()
  engine.loadDeck("b", track("two"))
  a.currentTime = atS
  run(1)
  return rig
}

// A hand's effect on deck A, played until it sounds.
function sounding({engine, reports, run, a}, kind) {
  assert.equal(engine.oneClickFx("a", kind, {}).ok, true)
  const armed = reports.at(-1)
  run(Math.round((armed.startMs + armed.endMs) / 2 - a.currentTime * 1000))
  assert.equal(engine.decks.a.fx.state(kind), "on")
  return armed
}

test("the filter knob takes the low-pass back from a sounding Rádio", async t => {
  const rig = await onAir(t)
  const {engine, reports, run} = rig, deck = engine.decks.a
  sounding(rig, "radio")
  assert.ok(deck.lpf.frequency.value < 10_000, "the Rádio holds the low-pass closed")
  engine.setFilter("a", 0)
  assert.equal(deck.fx.state("radio"), "off")
  assert.deepEqual([reports.at(-1).kind, reports.at(-1).state, reports.at(-1).reason], ["radio", "off", "filter"])
  run(500)
  assert.ok(Math.abs(deck.lpf.frequency.value - 20_000) < 200, `the low-pass is at ${deck.lpf.frequency.value} Hz half a second later`)
})

test("a transition stops a Dub ringing on the outgoing deck and an effect waiting on the incoming one", async t => {
  const rig = await onAir(t)
  const {engine, reports, b, run} = rig
  sounding(rig, "dub") // not one of a transition's own tools: only the reset stops it
  engine.playPause("b") // the next record already turns in the headphones
  b.currentTime = 9
  assert.equal(engine.decks.b.fx.fire("jato", {}).ok, true)
  assert.equal(engine.decks.b.fx.state("jato"), "armed")
  assert.equal(engine.fireManual("crossfade").ok, true)
  await Promise.resolve()
  assert.equal(engine.decks.a.fx.state("dub"), "off")
  assert.equal(engine.decks.b.fx.state("jato"), "off")
  assert.deepEqual(reports.filter(r => r.state === "off").map(r => [r.deck, r.kind, r.reason]).sort(),
    [["a", "dub", "reset"], ["b", "jato", "reset"]])
  run(200)
  assert.ok(engine.decks.a.fx.rack().dub.send.gain.value < 0.01, "the Dub's send is shut")
})

test("a rehearsed passage starting stops the effect sounding on its outgoing deck", async t => {
  const rig = await onAir(t, 46)
  const {engine, reports, track, a, run} = rig
  engine.setAuto(true)
  engine.armHint({track: track("two"), transition: {type: "echo", from_ms: 52_000, to_ms: 0}})
  const pair = {from: "a", to: "b", fromLoad: engine.decks.a.loadToken, toLoad: engine.decks.b.loadToken}
  const audio = {duration: 60, sampleRate: engine.ctx.sampleRate, length: 60 * engine.ctx.sampleRate}
  assert.equal(engine.armPassage(pair, {outgoing: audio, incoming: audio, outStart: 45, lead: 3, inStart: 2.5, blend: 2, fullBlend: true}, "cut").ok, true)
  assert.equal(engine.confirmPassage().ok, true)
  sounding(rig, "dub")
  run(Math.round(48_050 - a.currentTime * 1000))
  await Promise.resolve()
  assert.equal(engine.decks.a.fx.state("dub"), "off")
  assert.deepEqual([reports.at(-1).kind, reports.at(-1).state, reports.at(-1).reason], ["dub", "off", "reset"])
})

// ── The planner and the pilot keep the voice ─────────────────────────────────────────────

test("no throw answers a line while a harmony that started before it is still singing", () => {
  const line = (ms, gapMs, label) => ({ms, end_ms: ms + 1_500, voice_end_ms: ms + 1_500, gap_ms: gapMs, label})
  // The harmony comes first and carries on to 18 s; "primeira" stops at 16.5 s with 2 s of measured rest.
  const voices = [{...line(14_500, 1_800, "harmonia"), end_ms: 18_000, voice_end_ms: 18_000}, line(15_000, 2_000, "primeira")]
  for (let seed = 0; seed < 8; seed++) {
    const decisions = []
    const plan = planRoteiro({lines: voices, bpm: 120, durationMs: 40_000, level: "alta", seed, decisions})
    assert.deepEqual(plan.filter(move => move.label === "primeira" && move.rest), [], `seed ${seed}: nothing rings under the harmony`)
    assert.ok(decisions.some(row => row.id === "voz@1" && row.status === "rejected" && /outra voz/.test(row.reason)))
  }
  // The same line alone, with the same rest, does get its answer: the harmony is what refuses it.
  const alone = planRoteiro({lines: [voices[1]], bpm: 120, durationMs: 40_000, level: "alta", seed: 0})
  assert.equal(alone.filter(move => move.label === "primeira" && move.rest).length, 1)
})

test("a profile change is never offered a boundary inside a protected vocal window", () => {
  const deck = {bpm: 120, durationMs: 60_000, positionMs: () => 5_000}
  const cue = ms => ({type: "cue", ms})
  const boundary = (markers, windows) => nextProfileBoundary({lyrics: [], markers, beats: null}, deck, 0, windows)
  assert.equal(boundary([cue(10_000)], []), 10_000, "a free marker is a boundary")
  assert.equal(boundary([cue(10_000)], [[9_800, 12_000, true]]), Infinity, "inside the chorus: none")
  assert.equal(boundary([cue(10_000), cue(20_000)], [[9_800, 12_000, true]]), 20_000, "the next free one")
  assert.equal(boundary([cue(10_000)], [[10_300, 12_000, false]]), Infinity, "a pickup within the beat after it protects it too")
  assert.equal(boundary([cue(4_000)], []), Infinity, "never behind the needle")
})

test("the breather's own echo covers a voice in the last four seconds, and only those", () => {
  const last = endMs => [{ms: endMs - 2_000, end_ms: endMs, voice_end_ms: endMs, gap_ms: 60_000 - endMs, label: "até amanhã"}]
  assert.equal(finaleSpot({lines: last(57_000), bpm: 120, durationMs: 60_000}), null, "three seconds from the end")
  assert.equal(finaleSpot({lines: last(55_000), bpm: 120, durationMs: 60_000})?.landMs, 55_000, "five seconds from the end: the finale is its own")
})

test("a measured band phrase needs a ninth of contrast, and only a fifth more level is a rise", () => {
  // Two bars of a 500 Hz tone; the second bar `gain` times as loud as the first.
  const bars = gain => bandPhrase(record(8_000, 4, t => 0.2 * Math.sin(2 * Math.PI * 500 * t) * (t < 2 ? 1 : gain)), 0, 4_000)
  assert.equal(bars(1.05), null, "5% is the same bar again")
  assert.deepEqual([bars(1.15).rising, bars(1.15).easing], [false, false], "15% is a change, not an arrival")
  assert.equal(bars(1.3).rising, true)
  assert.deepEqual([bars(0.85).rising, bars(0.85).easing], [false, true])
})

// ── Added sound stays under full scale ───────────────────────────────────────────────────

test("the remix headroom correction holds any peak under full scale and leaves the record alone below its knee", () => {
  const ctx = new SimContext()
  const guard = createRemixHeadroom(ctx, new SimNode(ctx, "bus"), new SimNode(ctx, "out"))
  guard.protect(ctx.currentTime + 1, ctx.currentTime + 3)
  const [shaper] = created(ctx, "shaper"), [scale] = [...shaper.inputs]
  const curve = shaper.curve, range = 1 / scale.gain.value
  // What the bus is worth with the correction mixed in, for a sample `x` of the bus.
  const corrected = x => x + curve[Math.round((x / range + 1) / 2 * (curve.length - 1))]
  for (const x of [0, 0.25, 0.5, 0.79]) assert.ok(Math.abs(corrected(x) - x) < 1e-6, `${x} is under the knee: untouched`)
  let previous = 0
  for (let x = 0.8; x <= range; x += 0.01) {
    assert.ok(corrected(x) < 1 && corrected(-x) > -1, `a peak of ${x.toFixed(2)} leaves the bus at ${corrected(x).toFixed(3)}`)
    assert.ok(corrected(x) >= previous - 1e-6, "louder in is never quieter out")
    previous = corrected(x)
  }
})

test("the headroom guard is on through a peak effect's block and through a Dub's ringing tail, and off after", async t => {
  const rig = await fxRig(t), {fx, events, ctx} = rig
  assert.equal(created(ctx, "shaper").length, 0, "no guard before a peak effect lands")
  assert.equal(fx.fire("jato", block(10_000, 12_000)).ok, true)
  playTo(rig, 11_000)
  const [shaper] = created(ctx, "shaper"), [mix] = [...shaper.outputs]
  assert.ok(Math.abs(mix.gain.value - 1) < 1e-6, "the correction is fully in at the middle of the Jato")
  playTo(rig, 12_200)
  assert.ok(mix.gain.value < 1e-6, "and out once the block is over")

  assert.equal(fx.fire("dub", {}).ok, true)
  const dub = events.at(-1)
  assert.ok(dub.plan.tailEndMs > dub.endMs + 1_000, "the Dub rings well past its send")
  playTo(rig, (dub.endMs + dub.plan.tailEndMs) / 2)
  assert.ok(Math.abs(mix.gain.value - 1) < 1e-6, "the guard stays while the repeats ring")
  playTo(rig, dub.plan.tailEndMs + 200)
  assert.ok(mix.gain.value < 1e-6)
})

test("the headroom guard is whole from Queda's first filtered sample to its last, and gone on the one", async t => {
  const rig = await fxRig(t), {fx, ctx} = rig
  assert.equal(fx.fire("queda", block(10_000, 12_000)).ok, true)
  playTo(rig, 10_001)
  assert.equal(created(ctx, "shaper").length, 1, "the Queda is guarded")
  const [mix] = [...created(ctx, "shaper")[0].outputs]
  for (const ms of [10_001, 11_000, 11_996]) {
    playTo(rig, ms)
    assert.ok(Math.abs(mix.gain.value - 1) < 1e-6, `the correction is at ${mix.gain.value.toFixed(2)} at ${ms} ms`)
  }
  playTo(rig, 12_001)
  assert.ok(mix.gain.value < 1e-6, "the one is the record's own")
})

test("the headroom guard covers a plain Salão through its rest, and through the room a cancel leaves ringing", async t => {
  const rig = await fxRig(t), {fx, events, ctx} = rig
  const line = {ms: 12_000, voice_end_ms: 13_000, gap_ms: 3_000, label: "Uma frase"}
  assert.equal(fx.fire("salao", {lyrics: [line], move: {id: "room", fromMs: 12_750, landMs: 13_000, rest: {fromMs: 13_000, toMs: 16_000}}}).ok, true)
  playTo(rig, 14_500)
  assert.ok(Math.abs(fx.rack().room.ret.gain.value - events.at(-1).plan.returnLevel) < 1e-6, "the room is fully open")
  assert.equal(created(ctx, "shaper").length, 1, "the Salão is guarded")
  const [mix] = [...created(ctx, "shaper")[0].outputs]
  assert.ok(Math.abs(mix.gain.value - 1) < 1e-6)
  playTo(rig, 16_200)
  assert.ok(mix.gain.value < 1e-6, "and the record is let go with the rest")

  // No measured rest: a cancel shuts the send and the room empties by itself.
  assert.equal(fx.fire("salao", {}).ok, true)
  const room = events.at(-1)
  playTo(rig, room.startMs + 600)
  fx.fire("salao")
  assert.equal(fx.state("salao"), "off")
  playTo(rig, room.startMs + 2_000)
  assert.ok(Math.abs(mix.gain.value - 1) < 1e-6, "the guard stays while the room empties")
  playTo(rig, room.plan.tailEndMs + 200)
  assert.ok(mix.gain.value < 1e-6)
})

test("Suspensão declines a passage with no peak headroom and never adds more than the passage has left", () => {
  assert.equal(suspensionProfile(tone(44_100, 4, 0.85), 0, 4_000), null, "a peak at 0.85 leaves no room for added partials")
  for (const level of [0.3, 0.6, 0.78]) {
    const profile = suspensionProfile(tone(44_100, 4, level), 0, 4_000)
    assert.ok(profile, `a note at ${level} is accepted`)
    const added = profile.partials.reduce((sum, partial) => sum + partial.gain, 0)
    assert.ok(added > 0 && level + added <= 0.95 + 1e-6, `${level} + ${added.toFixed(3)} of partials`)
  }
})

test("a tonal layer is refused on a hot source and otherwise fits in the headroom the source leaves", () => {
  const sampleRate = 16_000
  const source = level => Float32Array.from({length: sampleRate}, (_, i) => level * Math.sin(2 * Math.PI * 440 * i / sampleRate))
  assert.equal(harmonicLayer({sampleRate, channels: [source(0.82)]}), null, "a source that peaks at 0.82 is left alone")
  for (const mode of ["foco", "oitava"]) {
    const layer = harmonicLayer({sampleRate, channels: [source(0.7)], mode})
    assert.ok(layer, mode)
    assert.ok(peakOf(layer.channels[0]) > 0.05, `${mode}: the layer is audible`)
    assert.ok(0.7 + peakOf(layer.channels[0]) <= 0.95 + 1e-3, `${mode}: 0.7 + ${peakOf(layer.channels[0]).toFixed(3)}`)
  }
})

test("a prepared tonal layer is only safe at the record's own speed, or in vinyl mode", () => {
  assert.equal(harmonicRateSafe({playbackRate: 1}), true)
  assert.equal(harmonicRateSafe({}), true)
  assert.equal(harmonicRateSafe({playbackRate: 1.04}), false, "key-locked at +4%: the layer was rendered at the record's pitch")
  assert.equal(harmonicRateSafe({playbackRate: 0.97}), false)
  assert.equal(harmonicRateSafe({playbackRate: 1.04, vinylMode: true}), true)
})

// ── The effects open, at their level, and let go of what they made ───────────────────────

test("Jato's comb reaches its return only through both 260 Hz high-passes", async t => {
  const {fx} = await fxRig(t)
  assert.equal(fx.fire("jato", block(10_000, 14_000)).ok, true)
  const {delay, low, low2, ret} = fx.rack().jato
  assert.deepEqual([ids(delay.outputs), ids(low.outputs), ids(low2.outputs)], [[low.id], [low2.id], [ret.id]])
  assert.deepEqual(ids(ret.inputs), [low2.id], "nothing unfiltered reaches the return")
  for (const node of [low, low2]) assert.deepEqual([node.type, node.frequency.value], ["highpass", 260])
})

test("a planned echo's return is open in its measured rest and shut where the rest ends", async t => {
  const rig = await fxRig(t), {fx, events} = rig
  const line = {ms: 12_000, voice_end_ms: 13_000, gap_ms: 2_000, label: "Uma frase"}
  const rest = {fromMs: 13_000, toMs: 15_000} // no next entrance to bridge to
  assert.equal(fx.fire("eco", {lyrics: [line], move: {id: "answer", fromMs: 12_000, landMs: 13_000, rest}}).ok, true)
  const {plan} = events.at(-1), ret = fx.rack().echo.ret.gain
  assert.equal(plan.tailEndMs, 15_000)
  playTo(rig, 12_900)
  assert.ok(ret.value < 1e-6, "silent while the words are caught")
  playTo(rig, 14_000)
  assert.ok(Math.abs(ret.value - plan.returnLevel) < 1e-6, "the repeats sound in the rest")
  playTo(rig, 15_000)
  assert.ok(ret.value < 0.02 * plan.returnLevel, `the return is at ${ret.value} where the voice may come back`)
  playTo(rig, 15_300)
  assert.ok(ret.value < 1e-6)
})

// A steady A with its octave: a harmony Suspensão can hold.
const chord = () => record(22_050, 14, t => 0.21 * Math.sin(2 * Math.PI * 440 * t) + 0.08 * Math.sin(2 * Math.PI * 880 * t))

test("a hand's Suspensão is refused when a sung line crosses its block", async t => {
  const {fx, events} = await fxRig(t, {audio: chord(), sampleRate: 22_050})
  const armed = fx.fire("suspensao", {lyrics: []}) // from 9 s a hand's block is 10-12 s
  assert.equal(armed.ok, true, "the band alone: the passage has a harmony to hold")
  assert.deepEqual([armed.spot.startMs, armed.spot.endMs], [10_000, 12_000])
  fx.fire("suspensao", {})
  assert.deepEqual(fx.fire("suspensao", {lyrics: [{ms: 10_500, end_ms: 11_500, label: "canta aqui"}]}), {ok: false, reason: "sem-harmonia"})
  assert.deepEqual([events.at(-1).state, events.at(-1).reason], ["off", "sem-harmonia"])
})

test("Suspensão raises its halo, holds it, and its oscillators start and stop with the block", async t => {
  const rig = await fxRig(t, {audio: chord(), sampleRate: 22_050}), {fx, events, ctx} = rig
  assert.equal(fx.fire("suspensao", block(10_000, 12_000)).ok, true)
  playTo(rig, 10_000)
  const blockStart = ctx.currentTime, send = fx.rack().suspensao.send.gain
  const oscillators = created(ctx, "oscillator")
  assert.equal(oscillators.length, events.at(-1).plan.partials.length)
  assert.ok(oscillators.length > 0)
  playTo(rig, 11_000)
  assert.ok(Math.abs(send.value - 1) < 1e-6, "the halo is whole in the middle of the block")
  for (const oscillator of oscillators) {
    assert.ok(Math.abs(oscillator.startAt - blockStart) < 0.002, "starts on the block")
    assert.ok(Math.abs(oscillator.stopAt - (blockStart + 2)) < 0.002, "and is stopped at its end")
  }
  playTo(rig, 12_100)
  assert.ok(send.value < 1e-6)
  assert.ok(oscillators.every(oscillator => oscillator.ended && oscillator.outputs.size === 0), "nothing keeps running or connected")
  assert.deepEqual([events.at(-1).state, events.at(-1).reason], ["off", "done"])
})

// The browser renders the tonal layer in a Worker. Here the same DSP answers on the next
// microtask, so Foco and Oitava can arm and land.
function inlineHarmonicWorker(t, answer = harmonicLayer) {
  const original = globalThis.Worker
  globalThis.Worker = class {
    postMessage(data) { queueMicrotask(() => this.onmessage?.({data: answer(data)})) }
    terminate() {}
  }
  t.after(() => { globalThis.Worker = original })
}
const rendered = async () => { for (let i = 0; i < 4; i++) await Promise.resolve() }

for (const kind of ["foco", "oitava"]) {
  test(`${kind} plays its prepared layer for the block: the source starts and stops with it and the send opens`, async t => {
    inlineHarmonicWorker(t)
    const rig = await fxRig(t, {audio: tone(16_000, 14, 0.3), sampleRate: 16_000}), {fx, events, ctx} = rig
    assert.equal(fx.fire(kind, block(10_000, 12_000)).ok, true)
    await rendered()
    playTo(rig, 10_000)
    assert.equal(events.at(-1).state, "on")
    const blockStart = ctx.currentTime, [source] = created(ctx, "bufferSource"), send = fx.rack()[kind].send.gain
    assert.equal(source.buffer.duration, 2, "the layer is as long as its block")
    assert.ok(peakOf(source.buffer.getChannelData(0)) > 0.05, "and carries the note")
    assert.ok(Math.abs(source.startAt - blockStart) < 0.002 && Math.abs(source.stopAt - (blockStart + 2)) < 0.002)
    assert.deepEqual(ids(source.outputs), [fx.rack()[kind].send.id])
    playTo(rig, 11_000)
    assert.ok(Math.abs(send.value - 1) < 0.01, `the send is at ${send.value} in the middle of the block`)
    playTo(rig, 12_100)
    assert.ok(send.value < 1e-6)
    assert.ok(source.ended && source.outputs.size === 0, "the source is over and let go")
    assert.deepEqual([events.at(-1).state, events.at(-1).reason], ["off", "done"])
  })
}

test("a loop wrap takes Foco's layer off the deck: it was rendered from the bars the record just left", async t => {
  inlineHarmonicWorker(t)
  const rig = await fxRig(t, {audio: tone(16_000, 16, 0.3), sampleRate: 16_000}), {fx, events, ctx, deck, at} = rig
  assert.equal(fx.fire("foco", block(10_000, 14_000)).ok, true)
  await rendered()
  playTo(rig, 11_500)
  const send = fx.rack().foco.send.gain, [source] = created(ctx, "bufferSource")
  assert.ok(send.value > 0.5, "the layer is up in the middle of its block")
  deck.position -= 1_000
  fx.moved({loopWrap: true})
  at(100)
  assert.ok(send.value < 0.01, `the record is back at ${deck.position} ms and the layer still plays at ${send.value}`)
  assert.ok(source.ended && source.outputs.size === 0, "the source is over and let go")
  assert.deepEqual([events.at(-1).state, events.at(-1).reason], ["off", "moved"])
})

test("Foco is refused over a sung line and on a deck playing off its own pitch", async t => {
  inlineHarmonicWorker(t)
  const {fx, deck} = await fxRig(t, {audio: tone(16_000, 14, 0.3), sampleRate: 16_000})
  assert.deepEqual(fx.fire("foco", {...block(10_000, 12_000), lyrics: [{ms: 10_500, end_ms: 11_500, label: "canta aqui"}]}),
    {ok: false, reason: "sem-textura"})
  deck.playbackRate = 1.04
  assert.deepEqual(fx.fire("foco", block(10_000, 12_000)), {ok: false, reason: "sem-textura"})
  deck.vinylMode = true // the record's pitch moves with it: the layer's does too
  assert.equal(fx.fire("foco", block(10_000, 12_000)).ok, true)
})

test("a tonal window the DSP declined keeps none of the record's twelve layers: a thirteenth window still gets its own", async t => {
  let declines = true
  inlineHarmonicWorker(t, data => declines ? null : harmonicLayer(data))
  const rig = await fxRig(t, {audio: tone(16_000, 40, 0.3), sampleRate: 16_000}), {fx, events} = rig
  for (let i = 1; i <= 12; i++) {
    const later = block(10_000 + i * 2_000, 12_000 + i * 2_000)
    assert.equal(fx.fire("foco", later).ok, true, "armed while its layer is being prepared")
    await rendered()
    fx.reset()
    assert.deepEqual(fx.fire("foco", later), {ok: false, reason: "sem-textura"}, "a declined window is not asked again")
  }
  declines = false
  assert.equal(fx.fire("foco", block(10_000, 12_000)).ok, true, "the thirteenth window of this record")
  await rendered()
  playTo(rig, 10_000)
  assert.deepEqual([events.at(-1).kind, events.at(-1).state], ["foco", "on"])
})

test("a record keeps twelve prepared tonal layers for each effect, and another record has its own twelve", async t => {
  inlineHarmonicWorker(t, () => ({channels: [new Float32Array(8)], sampleRate: 16_000}))
  const one = tone(16_000, 40, 0.3), other = tone(16_000, 40, 0.3)
  for (let i = 0; i < 12; i++) {
    assert.equal(prepareHarmonic(one, i * 2_000, (i + 1) * 2_000, "foco").status, "pending")
    await rendered()
  }
  assert.equal(prepareHarmonic(one, 24_000, 26_000, "foco"), null, "a thirteenth layer would be held as long as the record is")
  assert.equal(prepareHarmonic(one, 0, 2_000, "foco").status, "ready", "the twelve it has stay ready")
  assert.equal(prepareHarmonic(one, 24_000, 26_000, "oitava").status, "pending", "Oitava's layers are counted apart")
  await rendered()
  assert.equal(prepareHarmonic(other, 24_000, 26_000, "foco").status, "pending", "the next record starts from none")
  await rendered()
})

// Two decaying 600 Hz strokes at 10.5 s and 11.5 s, 0.24 at their loudest.
function strokes() {
  const sampleRate = 8_000, data = new Float32Array(sampleRate * 18)
  for (const ms of [10_500, 11_500]) for (let i = 0; i < 800; i++) {
    data[Math.round(ms * sampleRate / 1000) + i] = 0.24 * Math.sin(2 * Math.PI * 600 * i / sampleRate) * Math.exp(-i / 300)
  }
  return {sampleRate, length: data.length, numberOfChannels: 2, getChannelData: () => data}
}

test("Acento opens its send on each attack by 0.85 at most, and is shut between and after them", async t => {
  const rig = await fxRig(t, {audio: strokes(), sampleRate: 8_000}), {fx, events, deck, at} = rig
  assert.equal(fx.fire("acento", block(10_000, 12_000)).ok, true)
  const {accents} = events.at(-1).plan
  assert.deepEqual(accents.map(accent => accent.gain), [0.85, 0.85], "a quiet stroke takes the whole lift and no more")
  const send = () => fx.rack().acento.send.gain.value
  for (const accent of accents) {
    playTo(rig, accent.fromMs - 20)
    assert.ok(send() < 1e-6, "shut before the stroke")
    let loudest = 0
    while (deck.position < accent.toMs) { at(1); loudest = Math.max(loudest, send()) }
    assert.ok(loudest > 0.8 && loudest <= 0.85 + 1e-9, `the send reaches ${loudest.toFixed(3)} on the stroke at ${Math.round(accent.attackMs)} ms`)
  }
  playTo(rig, 12_100)
  assert.ok(send() < 1e-6)
})

// A decaying 880 Hz note over a 60 Hz pulse, twice a second: room for colour, little air.
const warm = () => record(22_050, 15, t => (0.32 * Math.sin(2 * Math.PI * 880 * t) + 0.16 * Math.sin(2 * Math.PI * 60 * t)) * Math.exp(-(t % 0.5) * 20))

// What Calor returns of its colour on that record: the residual it adds sits 0.48 of the band's level.
const CALOR_RETURN = 2.716

test("Calor brings its colour in to the measured level at the middle of the block and takes it out", async t => {
  const rig = await fxRig(t, {audio: warm(), sampleRate: 22_050}), {fx, events} = rig
  assert.equal(fx.fire("calor", block(10_000, 14_000)).ok, true)
  const {plan} = events.at(-1), send = fx.rack().calor.send.gain
  assert.ok(Math.abs(plan.returnGain - CALOR_RETURN) < 0.02 * CALOR_RETURN, `returnGain ${plan.returnGain}`)
  playTo(rig, 10_000)
  assert.ok(send.value < 1e-6)
  playTo(rig, 12_000)
  assert.ok(Math.abs(send.value - plan.returnGain) < 0.01 * plan.returnGain, `the send is at ${send.value} on the crest`)
  playTo(rig, 13_000)
  assert.ok(send.value > 0.4 * plan.returnGain && send.value < 0.6 * plan.returnGain, "half way down a beat before the end")
  playTo(rig, 14_100)
  assert.ok(send.value < 1e-6)
})

test("destroy leaves no effect node feeding anything, tracked throws included, and gives the deck its own chain back", async t => {
  const {fx, ctx, deck} = await fxRig(t)
  const lyrics = [{ms: 13_200, end_ms: 16_600, voice_end_ms: 16_400, gap_ms: 1_600, label: "que a lua já vem"}]
  const beatTimes = Array.from({length: 121}, (_, i) => i * 500) // tracked beats: each repeat is its own delay
  for (const kind of ["eco", "pingpong"]) assert.equal(fx.fire(kind, {lyrics, beatTimes}).ok, true, kind)
  assert.equal(fx.fire("jato", block(10_000, 12_000)).ok, true)
  assert.ok(created(ctx, "panner").some(node => node.outputs.size > 0), "the tracked Ping-pong built its own taps")
  fx.destroy()
  const own = new Set([deck.hpf, deck.lpf, deck.voice, deck.toneTreble, deck.dry])
  const feeding = [...ctx.nodes].filter(node => !own.has(node) && node.outputs.size)
  assert.deepEqual(feeding.map(node => node.type), [], "no effect node still has an output")
  assert.ok(created(ctx, "panner").every(node => node.inputs.size === 0), "the tracked taps are taken apart")
  assert.deepEqual([ids(deck.hpf.outputs), ids(deck.lpf.outputs)], [[deck.lpf.id], [deck.voice.id]])
})

test("destroy takes every effect send off the deck's EQ", async t => {
  const {fx, ctx, deck} = await fxRig(t)
  const sends = {eco: "echo", dub: "dub", salao: "room", pingpong: "pingpong", jato: "jato", phaser: "phaser", repete: "repete"}
  for (const kind of Object.keys(sends)) assert.equal(fx.fire(kind, {}).ok, true, kind)
  assert.equal(fx.fire("radio", {}).ok, true)
  const fed = Object.values(sends).map(bus => fx.rack()[bus].send.id)
  assert.deepEqual(fed.filter(id => !ids(deck.toneTreble.outputs).includes(id)), [], "each bus is fed from the EQ while the deck lives")
  fx.destroy()
  assert.deepEqual(ids(deck.toneTreble.outputs), [deck.dry.id], "only the record's own path leaves the EQ")
  const own = new Set([deck.hpf, deck.lpf, deck.voice, deck.toneTreble, deck.dry, deck.input, deck.remixOutput, deck.analyser])
  const reached = [...own].flatMap(node => [...node.outputs, ...node.inputs]).filter(node => !own.has(node))
  assert.deepEqual(reached.map(node => node.type), [], "no effect node is reachable from the deck's chain")
  assert.ok(ctx.nodes.size > own.size, "the rack was built")
})
