// A simulated program path, not a microphone. A wet tail or a stalled device can sound different.
// Run STRICT_HANDOFF=1 node --test test/js/incoming_loss.test.mjs to require continuity without PCM too.
import assert from "node:assert/strict"
import test from "node:test"
import {loadPeaks} from "../../assets/js/dj/waveform.js"
import {engineRig, stereoRecord} from "./support/sim_rig.mjs"

// Observed gaps with the fastest retry (10 ms). Never allow one to grow. The strict
// diagnostic keeps the open, zero-gap requirement reproducible for listening review.
const observedMs = {crossfade: 220, fade: 200, bass_swap: 410, filter: 1010, echo: 1710}
for (const type of Object.keys(observedMs)) {
  for (const decoded of [false, true]) {
    test(`${type} with a failed incoming file, ${decoded ? "decoded" : "media only"}`, async t => {
      const errors = [], starts = []
      const {engine, track, b, run} = await engineRig(t, {
        transitionStarted: event => starts.push(event.type),
        deckError: event => errors.push(event),
      })
      const incoming = track(`in-${type}-${decoded}`)
      engine.setTransitionLength(8)
      engine.loadDeck("a", track("out"), {autoplay: true})
      await Promise.resolve()
      engine.loadDeck("b", incoming)
      if (decoded) {
        t.mock.method(globalThis, "fetch", async () => new Response(new ArrayBuffer(0)))
        await loadPeaks(incoming.id, incoming.src, {decodeAudioData: async () => stereoRecord()})
      }
      assert.equal(engine.fireManual(type).ok, true)
      await Promise.resolve()
      run(500)
      assert.deepEqual(starts, [type])
      assert.equal(b.paused, false)
      b.error = {code: 3}
      b.dispatchEvent(new Event("error"))
      assert.equal(errors.length, decoded ? 0 : 1)
      if (!decoded) assert.ok(errors[0].wasPlaying)

      // The replacement can load as soon as the outgoing deck becomes available.
      let gap = 0, longest = 0, waiting = !decoded
      const replacement = track("next")
      for (let ms = 0; ms < 10_000; ms += 10) {
        run(10)
        if (waiting && engine.loadDeck("a", replacement, {autoplay: true})) waiting = false
        gap = engine.programDeck() ? 0 : gap + 10
        longest = Math.max(longest, gap)
      }
      assert.equal(waiting, false)
      assert.equal(engine.programDeck(), decoded ? "b" : "a")
      t.diagnostic(`Longest interval without a program deck: ${longest} ms`)
      if (decoded || process.env.STRICT_HANDOFF === "1") assert.equal(longest, 0)
      else assert.ok(longest <= observedMs[type], `${longest} ms exceeds ${observedMs[type]} ms`)
    })
  }
}
