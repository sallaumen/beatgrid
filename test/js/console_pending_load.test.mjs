import assert from "node:assert/strict"
import test from "node:test"
import {DjConsole} from "../../assets/js/dj/console.js"

function booth() {
  const loads = []
  const hook = Object.assign(Object.create(DjConsole), {
    setId: "baile", lastPlayedId: null, played: new Set(),
    pendingLoad: {deck: "b", track: {id: "two"}, autoplay: true, set_id: "baile"},
    applyLoad: load => { loads.push(load.track.id); return true },
  })
  return {hook, loads}
}

test("a load queued over a failed record starts when its deck is free", () => {
  const {hook, loads} = booth()
  hook.retryPendingLoad()
  assert.deepEqual(loads, ["two"])
})

test("a record the DJ put on the floor withdraws the queued load", () => {
  const {hook, loads} = booth()
  hook.onAir("two")
  assert.equal(hook.lastPlayedId, "two")
  assert.deepEqual([...hook.played], ["two"], "a reconnect reports what already played")
  hook.retryPendingLoad()
  assert.deepEqual(loads, [], "it would restart an old song one transition later")
})
