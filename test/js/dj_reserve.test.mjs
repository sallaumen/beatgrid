import assert from "node:assert/strict"
import test from "node:test"
import {createReserve} from "../../assets/js/dj/reserve.js"

const hint = (from, to) => ({source_track_id: from, planned_track_id: to, set_id: "baile",
  transition: {type: "echo", from_ms: 170_000, to_ms: 5_000},
  track: {id: to, title: to, src: `/audio/${to}`, duration_ms: 180_000}})
const settle = () => new Promise(resolve => setImmediate(resolve))

function shelf({missing = [], inUse} = {}) {
  const asked = [], revoked = []
  const reserve = createReserve({
    download: async src => {
      asked.push(src)
      if (missing.includes(src)) throw new Error("404")
      return src
    },
    urls: {createObjectURL: blob => `blob:${blob}`, revokeObjectURL: url => revoked.push(url)},
    inUse,
  })
  return {reserve, asked, revoked}
}

test("the queue goes on record by record from this browser's copies", async () => {
  const {reserve} = shelf()
  reserve.set([hint("a", "b"), hint("b", "c")])
  assert.equal(reserve.after("a"), null, "a record still downloading is no promise")
  await settle()
  assert.equal(reserve.after("a").track.src, "blob:/audio/b")
  assert.deepEqual(reserve.after("b").transition, {type: "echo", from_ms: 170_000, to_ms: 5_000})
  assert.equal(reserve.after("c"), null)
  assert.deepEqual(reserve.ahead("a"), {records: 2, ms: 360_000})
})

test("a record that could not be downloaded is skipped, with an exit that fits the one on air", async () => {
  const {reserve, asked} = shelf({missing: ["/audio/b"]})
  reserve.set([hint("a", "b"), hint("b", "c")])
  await settle()
  const next = reserve.after("a")
  assert.equal(next.track.id, "c")
  assert.equal(next.source_track_id, "a", "the engine only arms what follows the record on air")
  assert.deepEqual(next.transition, {type: "crossfade", to_ms: 5_000})
  assert.deepEqual(asked, ["/audio/b", "/audio/c"], "asked once each, not in a loop")
  reserve.set([hint("a", "b"), hint("b", "c")])
  await settle()
  assert.deepEqual(asked, ["/audio/b", "/audio/c", "/audio/b"], "a new plan tries the missing one again")
})

test("a copy the browser cannot open is skipped until the next plan", async () => {
  const {reserve, asked, revoked} = shelf()
  reserve.set([hint("a", "b"), hint("b", "c")])
  await settle()
  reserve.drop("b")
  await settle()
  assert.equal(reserve.after("a").track.id, "c")
  assert.equal(reserve.after("a").source_track_id, "a")
  assert.deepEqual(revoked, ["blob:/audio/b"])
  assert.deepEqual(asked, ["/audio/b", "/audio/c"], "not downloaded again in this plan")
})

test("a set on repeat never runs out and never loops here forever", async () => {
  const {reserve} = shelf()
  reserve.set([hint("a", "b"), hint("b", "a")])
  await settle()
  assert.equal(reserve.after("b").track.id, "a")
  assert.equal(reserve.ahead("a").records, 2)
})

test("the record on air, loaded on both decks, is not what follows itself", async () => {
  const {reserve} = shelf()
  reserve.set([hint("a", "a"), hint("a", "b"), hint("b", "a")])
  await settle()
  assert.equal(reserve.after("a").track.id, "b")
  assert.equal(reserve.after("b").track.id, "a")
})

test("a copy leaves with its record, unless a deck still plays from it", async () => {
  let playing = "blob:/audio/b"
  const {reserve, revoked} = shelf({inUse: url => url === playing})
  reserve.set([hint("a", "b"), hint("b", "c")])
  await settle()
  reserve.set([hint("c", "d")])
  await settle()
  assert.deepEqual(revoked, ["blob:/audio/c"])
  playing = null
  reserve.set([hint("d", "e")])
  assert.deepEqual(revoked.slice(1), ["blob:/audio/b", "blob:/audio/d"])
})
