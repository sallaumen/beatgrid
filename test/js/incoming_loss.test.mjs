// Program routing on a simulated clock. Wet tails and a stalled device can sound different.
import assert from "node:assert/strict"
import test from "node:test"
import {loadPeaks} from "../../assets/js/dj/waveform.js"
import {engineRig, stereoRecord} from "./support/sim_rig.mjs"

for (const type of ["crossfade", "fade", "bass_swap", "filter", "echo", "lowpass"]) {
  for (const decoded of [false, true]) {
    for (const from of ["a", "b"]) {
      const into = from === "a" ? "b" : "a"
      test(`${type} into ${into} fails, ${decoded ? "decoded" : "media only"}`, async t => {
        const events = [], starts = []
        const {engine, track, run} = await engineRig(t, {
          transitionStarted: event => starts.push(event.type),
          deckError: event => events.push(event),
          transitionCancelled: event => {
            events.push(event)
            // A synchronous offline reserve must survive the rest of the error handler.
            assert.ok(engine.loadDeck(into, track("next")))
          },
        })
        const incoming = track(`in-${from}-${type}-${decoded}`)
        engine.setTransitionLength(8)
        engine.loadDeck(from, track("out"), {autoplay: true})
        await Promise.resolve()
        engine.loadDeck(into, incoming)
        assert.equal(engine.fireManual(type).ok, true)
        await Promise.resolve()
        run(500)
        assert.deepEqual(starts, [type])
        const receiver = engine.decks[into].el
        assert.equal(receiver.paused, false)
        if (decoded) {
          t.mock.method(globalThis, "fetch", async () => new Response(new ArrayBuffer(0)))
          await loadPeaks(incoming.id, incoming.src, {decodeAudioData: async () => stereoRecord()})
        }
        receiver.error = {code: 3}
        receiver.dispatchEvent(new Event("error"))
        assert.deepEqual(events, decoded ? [] : [{deck: from, trackId: "out", failedTrackId: incoming.id}])
        for (let ms = 0; ms < 10_000; ms += 10) {
          run(10)
          assert.ok(engine.programDeck(), `no program deck after ${ms + 10} ms`)
        }
        assert.equal(engine.programDeck(), decoded ? into : from)
        assert.equal(engine.decks[into].trackId, decoded ? incoming.id : "next")
      })
    }
  }
}

for (const scenario of ["manual fader", "outgoing ended", "decoded outgoing"]) {
  test(`echo loss with ${scenario}`, async t => {
    const events = []
    const {engine, track, a, b, run} = await engineRig(t, {
      transitionCancelled: e => events.push(e),
      deckError: e => events.push(e),
    })
    engine.loadDeck("a", track("first"), {autoplay: true})
    await Promise.resolve()
    engine.loadDeck("b", track("broken"))
    assert.ok(engine.fireManual("echo").ok)
    await Promise.resolve()
    run(500)
    if (scenario === "manual fader") engine.setCrossfader(.4)
    if (scenario === "outgoing ended") a.ended = true
    if (scenario === "decoded outgoing") {
      engine.decks.a.playDecoded(stereoRecord(), a.currentTime)
      a.pause()
    }
    const copy = engine.decks.a.entry
    b.error = {code: 3}
    b.dispatchEvent(new Event("error"))
    run(9000)
    if (scenario === "outgoing ended") {
      assert.deepEqual(events, [{deck: "b", trackId: "broken", wasPlaying: true}])
      assert.equal(engine.programDeck(), null)
    } else {
      assert.deepEqual(events, [{deck: "a", trackId: "first", failedTrackId: "broken"}])
      assert.equal(engine.programDeck(), "a")
      if (scenario === "manual fader") assert.equal(engine.snapshot().xfadePos, .4)
      else {
        assert.ok(copy)
        assert.equal(engine.decks.a.entry, copy)
      }
    }
  })
}

const settle = async () => { for (let i = 0; i < 10; i++) await null }

async function silentMs(rig, seconds) {
  let silent = 0
  for (let ms = 0; ms < seconds * 1000; ms += 100) {
    rig.run(100)
    await settle()
    if (!rig.engine.programDeck()) silent += 100
  }
  return silent
}

for (const [curve, type, hand] of [
  ["smooth", "crossfade", 1], ["smooth", "echo", 1], ["smooth", "filter", 1], ["sharp", "crossfade", .92],
]) {
  test(`${type} fails with the ${curve} fader already at ${hand}: the old record is heard again`, async t => {
    const events = []
    const rig = await engineRig(t, {transitionCancelled: e => events.push(e), deckError: e => events.push(e)})
    const {engine, track, b, run} = rig
    engine.setCrossfaderCurve(curve)
    engine.setTransitionLength(8)
    engine.loadDeck("a", track("first"), {autoplay: true})
    await settle()
    engine.loadDeck("b", track("broken"))
    assert.ok(engine.fireManual(type).ok)
    await settle()
    run(1500)
    engine.setCrossfader(hand)
    run(300)
    b.error = {code: 3}
    b.dispatchEvent(new Event("error"))
    assert.equal(await silentMs(rig, 10), 0)
    assert.deepEqual(events, [{deck: "a", trackId: "first", failedTrackId: "broken"}])
    assert.equal(engine.programDeck(), "a")
  })
}

test("the new record breaks under the hand nudging it: the old one goes on", async t => {
  const events = []
  const rig = await engineRig(t, {transitionCancelled: e => events.push(e), deckError: e => events.push(e)})
  const {engine, track, b, run} = rig
  engine.setTransitionLength(8)
  engine.loadDeck("a", track("first"), {autoplay: true})
  await settle()
  engine.loadDeck("b", track("broken"))
  assert.ok(engine.fireManual("crossfade").ok)
  await settle()
  run(1500)
  engine.jogTouch("b", true)
  run(200)
  b.error = {code: 3}
  b.dispatchEvent(new Event("error"))
  run(300)
  engine.jogTouch("b", false)
  assert.equal(await silentMs(rig, 10), 0)
  assert.deepEqual(events, [{deck: "a", trackId: "first", failedTrackId: "broken"}])
})

test("a hand mix whose new record breaks goes back to the one still running behind the fader", async t => {
  const events = []
  const rig = await engineRig(t, {deckError: e => events.push(["error", e.deck, e.wasPlaying]),
    deckStarted: e => events.push(["started", e.deck])})
  const {engine, track, b, run} = rig
  engine.loadDeck("a", track("first"), {autoplay: true})
  await settle()
  engine.setCrossfader(0)
  engine.loadDeck("b", track("broken"))
  engine.playPause("b")
  await settle()
  run(2000)
  engine.setCrossfader(1)
  run(2000)
  assert.equal(engine.programDeck(), "b")
  events.length = 0
  b.error = {code: 3}
  b.dispatchEvent(new Event("error"))
  assert.equal(await silentMs(rig, 10), 0)
  assert.equal(engine.programDeck(), "a")
  assert.deepEqual(events, [["started", "a"], ["error", "b", false]])
})

test("a PLAY refused as the hand lets go in the overlap cancels the old fade too", async t => {
  const events = []
  const rig = await engineRig(t, {playRefused: e => events.push(["refused", e.deck]),
    transitionCancelled: e => events.push(["cancelled", e.deck])})
  const {engine, track, b, run} = rig
  engine.setTransitionLength(8)
  engine.loadDeck("a", track("first"), {autoplay: true})
  await settle()
  engine.loadDeck("b", track("second"))
  assert.ok(engine.fireManual("crossfade").ok)
  await settle()
  run(1500)
  engine.jogTouch("b", true)
  run(200)
  b.play = () => Promise.reject(new DOMException("refused", "NotAllowedError"))
  engine.jogTouch("b", false)
  await settle()
  assert.equal(await silentMs(rig, 15), 0)
  assert.equal(engine.programDeck(), "a")
  assert.deepEqual(events, [["cancelled", "a"], ["refused", "b"]])
})

test("a refused PLAY keeps the decoded voice that still sounds, when its backup would be refused too", async t => {
  const rig = await engineRig(t)
  const {engine, track, a, b, run} = rig
  engine.setTransitionLength(8)
  engine.loadDeck("a", track("first"), {autoplay: true})
  await settle()
  engine.loadDeck("b", track("second"))
  assert.ok(engine.fireManual("crossfade").ok)
  await settle()
  run(1500)
  engine.decks.a.playDecoded(stereoRecord(), a.currentTime)
  a.pause()
  const voice = engine.decks.a.entry
  engine.jogTouch("b", true)
  run(200)
  for (const media of [a, b]) media.play = () => Promise.reject(new DOMException("refused", "NotAllowedError"))
  engine.jogTouch("b", false)
  await settle()
  assert.equal(await silentMs(rig, 10), 0)
  assert.equal(engine.decks.a.entry, voice)
})

// Trace 151, playLive2. A normal cancellation retains its original media handback.
test("manual cancellation still resumes a paused receiver from the decoded position", async t => {
  const {engine, track, a, run} = await engineRig(t)
  engine.loadDeck("a", track("manual-a"), {autoplay: true})
  await Promise.resolve()
  engine.loadDeck("b", track("manual-b"))
  assert.ok(engine.fireManual("crossfade").ok)
  await Promise.resolve()
  run(500)
  engine.decks.a.playDecoded(stereoRecord(), 12)
  a.pause()
  run(200)
  const position = engine.decks.a.positionMs()
  assert.ok(position > 12000)
  engine.playPause("b")
  await Promise.resolve()
  assert.equal(engine.programDeck(), "a")
  assert.equal(a.paused, false)
  assert.ok(Math.abs(a.currentTime * 1000 - position) < 2)
})

for (const [when, wait, to, told] of [
  ["while the blend before it still ran says which record is back on air", 400, "b", [["back", "one", "a"]]],
  ["back to the record that was going out has nothing to tell", 1600, "a", []],
]) {
  test(`a drop called off ${when}`, async t => {
    const said = []
    const {engine, a, b, run, track} = await engineRig(t, {
      transitionStarted: e => said.push(["on air", e.toTrackId]),
      transitionCancelled: e => said.push(["back", e.trackId, e.deck]),
    })
    let paint
    t.mock.method(globalThis, "requestAnimationFrame", fn => { paint = fn; return 1 })
    engine.loadDeck("a", track("one"), {autoplay: true})
    await Promise.resolve()
    engine.loadDeck("b", track("two"))
    a.currentTime = 9
    run(1)
    assert.ok(engine.fireManual("fade").ok)
    await Promise.resolve()
    run(wait)
    paint(performance.now())
    assert.equal(engine.fireManual("brake").to, to)
    await Promise.resolve()
    run(100)
    assert.ok(engine.snapshot().transitioning)
    engine.setCrossfader(.2)
    run(500)
    assert.equal(engine.snapshot().activeDeck, to === "b" ? "a" : "b")
    assert.ok(!a.paused && !b.paused, "both still play")
    assert.deepEqual(said, [["on air", "two"], ...told])
  })
}

test("the record a drop leaves from breaks before it lands: the other one keeps the floor", async t => {
  const said = [], failed = []
  const {engine, a, b, run, track} = await engineRig(t, {
    transitionCancelled: e => said.push(e), deckError: e => failed.push([e.trackId, e.wasPlaying]),
  })
  let paint
  t.mock.method(globalThis, "requestAnimationFrame", fn => { paint = fn; return 1 })
  engine.loadDeck("a", track("one"), {autoplay: true})
  await Promise.resolve()
  engine.loadDeck("b", track("two"))
  a.currentTime = 9
  run(1)
  assert.ok(engine.fireManual("fade").ok)
  await Promise.resolve()
  run(400)
  paint(performance.now())
  assert.equal(engine.fireManual("brake").to, "b")
  await Promise.resolve()
  run(100)
  a.error = {code: 3}
  a.dispatchEvent(new Event("error"))
  run(500)
  assert.equal(engine.snapshot().activeDeck, "b")
  assert.ok(!b.paused)
  assert.deepEqual(said, [], "a broken record is not back on air")
  assert.deepEqual(failed, [["one", false]])
})
