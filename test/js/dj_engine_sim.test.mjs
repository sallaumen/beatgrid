// The seam between the effect controller and the engine, on params that keep their
// automation (support/sim_audio.mjs): what a deck's chain is worth AFTER something
// interrupted an effect, not which calls were made.
import assert from "node:assert/strict"
import test from "node:test"
import {engineRig, fxRig, stereoRecord} from "./support/sim_rig.mjs"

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

test("pauseAll during a Repete leaves the deck audible on its next CUE preview", async t => {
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
