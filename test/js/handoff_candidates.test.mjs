// Copy beside the engine rig of the reference revision. See docs/ensaio-de-passagem.md.
import assert from "node:assert/strict"
import test from "node:test"
import {writeFileSync} from "node:fs"
import {engineRig} from "./support/sim_rig.mjs"

// Signal on the dry path only. No claim about wet tails, filtering or speakers.
function gain(deck) {
  if (!deck.audible()) return 0
  const [side] = deck.gain.outputs
  return deck.mediaGain.gain.value * deck.dry.gain.value * deck.gain.gain.value * side.gain.value
}

const trials = process.env.HANDOFF_BASELINE ? ["retry", "cut", "fader", "undo"] : ["candidate"]
for (const effect of ["crossfade", "fade", "bass_swap", "filter", "echo"]) {
  for (const strategy of trials) {
    for (const lag of [10, 350, 5000]) {
      test(`${effect} ${strategy} ${lag}ms`, async t => {
        const events = []
        const {engine, track, run, b} = await engineRig(t, {
          deckError: e => events.push(e.wasPlaying ? "skip" : "failed"),
          transitionCancelled: e => events.push(e.deck, e.failedTrackId),
        })
        const signal = []
        const sample = () => signal.push(Math.hypot(gain(engine.decks.a), gain(engine.decks.b)))
        engine.setTransitionLength(8)
        engine.loadDeck("a", track("original"), {autoplay: true})
        await Promise.resolve()
        engine.loadDeck("b", track("broken"))
        for (let i = 0; i < 100; i++) { run(10); sample() }
        assert.ok(engine.fireManual(effect).ok)
        await Promise.resolve()
        for (let i = 0; i < 50; i++) { run(10); sample() }
        b.error = {code: 3}
        b.dispatchEvent(new Event("error"))
        if (strategy === "undo") assert.ok(engine.cancelTransition().ok)
        if (strategy === "fader") engine.setCrossfader(0)
        b.error = null // the replacement is healthy (SimMedia.load does not clear errors)
        const keep = ["undo", "candidate", "fader"].includes(strategy)
        const target = keep || strategy === "cut" ? "b" : "a"
        let gap = 0, longest = 0, low = 0, quiet = 0, loaded = null
        for (let ms = 10; ms <= 10000; ms += 10) {
          run(10)
          const ready = strategy !== "fader" || events.includes("a")
          if (!loaded && ready && ms >= lag && engine.loadDeck(target, track("spare"), {autoplay: !keep})) {
            loaded = ms
            await Promise.resolve()
          }
          sample()
          gap = engine.programDeck() ? 0 : gap + 10
          low = signal.at(-1) < .01 ? low + 10 : 0
          longest = Math.max(longest, gap)
          quiet = Math.max(quiet, low)
        }
        assert.ok(loaded)
        const floor = engine.decks[engine.programDeck()]?.trackId ?? "none"
        t.diagnostic(`HANDOFF ${effect} ${strategy} ${lag} gap=${longest} quiet=${quiet} loaded=${loaded} floor=${floor}`)
        if (effect === "echo" && lag === 10 && process.env.HANDOFF_TRACE) {
          writeFileSync(`${process.env.HANDOFF_TRACE}/${strategy}.json`, JSON.stringify(signal))
        }
        if (strategy === "candidate") {
          assert.deepEqual(events, ["a", "broken"])
          assert.equal(floor, "original")
          assert.equal(longest, 0)
          assert.equal(quiet, 0)
          assert.equal(loaded, lag)
        }
      })
    }
  }
}
