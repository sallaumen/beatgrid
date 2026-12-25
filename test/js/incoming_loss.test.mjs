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
