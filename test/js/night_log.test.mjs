import assert from "node:assert/strict"
import test from "node:test"
import {createNightLog, comparePlan, readNights, forgetNight} from "../../assets/js/night_log.js"

const a = {id: "song--slot-1", title: "Xote", artist: "Trio"}
const b = {...a, id: "song--slot-2"}
const c = {...a, id: "free", path: "private"}
const score = {at: 17, where: "Xote → Xote", reason: "Silêncio", points: -5}
function booth(t) {
  const data = new Map([["other", "keep"]])
  const storage = {
    get length() { return data.size },
    key: i => [...data.keys()][i],
    getItem: key => data.get(key) ?? null,
    setItem: (key, value) => data.set(key, value),
    removeItem: key => data.delete(key),
  }
  const timers = []
  let at = 0
  const plan = [a, b]
  const log = createNightLog({
    storage, now: () => ++at, defer: callback => timers.push(callback),
    queue: name => ({name, plan: plan.slice()}),
  })
  t.after(() => assert.equal(data.get("other"), "keep"))
  function sample(track, {id = track.id, deck = "a", playing = true, set = "set"} = {}) {
    log.observe(set, deck, {a: {playing, trackId: id}}, {a: track})
  }
  return {log, storage, plan, sample, save: () => timers.splice(0).forEach(fn => fn())}
}

test("only a playing program leader with a matching load counts; another deck or return counts again", t => {
  const {log, storage, sample, save} = booth(t)
  sample(c, {deck: null}) // PFL only
  sample(c, {playing: false})
  sample(c, {id: "stale"})
  log.score("set", score)
  save()
  assert.deepEqual(readNights(storage), [])
  sample(a)
  sample(a, {playing: false})
  sample(a)
  log.observe("set", "b", {b: {trackId: a.id, playing: true}}, {b: a})
  sample(b)
  sample(a)
  log.score("set", null)
  log.score("set", score)
  assert.deepEqual(readNights(storage), [], "storage work deferred off the callback")
  save()
  const [night] = readNights(storage)
  assert.deepEqual(night.plays.map(p => p.id), [a.id, a.id, b.id, a.id])
  assert.deepEqual(night.scores, [score])
})

test("compare the initial queue, even after edits, by occurrence rather than title or recording", t => {
  const {storage, sample, plan, save} = booth(t)
  sample(b)
  plan.splice(0, 1, c)
  sample(c)
  sample(b)
  save()
  const [night] = readNights(storage)
  assert.doesNotMatch(JSON.stringify(night), /private/)
  const {rows, missing} = comparePlan(night)
  assert.deepEqual(rows.map(row => row.position), [2, null, null])
  assert.deepEqual(rows.map(row => row.again), [false, false, true])
  assert.deepEqual(missing, [{...a, position: 1}])
  assert.deepEqual(comparePlan({...night, plan: null}).missing, [])
})

test("changing sets cannot transfer an already sounding track or its previous score", t => {
  const {log, storage, sample, save} = booth(t)
  sample(a)
  sample(a, {set: "next"})
  log.score("next", score)
  sample(b, {set: "next"})
  log.score("set", score)
  save()
  assert.deepEqual(readNights(storage).map(n => [n.name, n.plays.length, n.scores.length]),
    [["next", 1, 0], ["set", 1, 0]])
})

test("forgetting a night from another window survives the next write", t => {
  const {log, storage, sample, save} = booth(t)
  sample(a)
  save()
  assert.equal(forgetNight(readNights(storage)[0].key, storage), true)
  assert.equal(forgetNight("other", storage), false)
  sample(b)
  save()
  log.flush()
  assert.deepEqual(readNights(storage), [])
})

test("quota errors and invalid data never block the booth, only the latest six runs stay", t => {
  const {log, storage, sample, save} = booth(t)
  storage.setItem("beatgrid:after:v1:x", "{")
  storage.setItem("beatgrid:after:v1:y", '{"plays":[null],"scores":[]}')
  for (let i = 1; i <= 8; i++) sample(i % 2 ? a : b, {set: String(i)})
  save()
  assert.deepEqual(readNights(storage).map(n => n.name), ["8","7","6","5","4","3"])
  storage.setItem = () => { throw Error("quota") }
  log.score("8", score)
  save()
  assert.equal(readNights(storage)[0].scores.length, 0)
  assert.deepEqual(readNights(null), [])
})

test("storage can refuse enumeration and an invalid date cannot break the review", t => {
  const {storage} = booth(t)
  storage.setItem("beatgrid:after:v1:broken", JSON.stringify({
    at: 1e20, name: "Set", plays: [{...a, at: 1}], scores: [], plan: null,
  }))
  assert.deepEqual(readNights(storage), [])
  assert.deepEqual(readNights({get length() { throw Error("denied") }}), [])
})

test("a long night exposes its limit and never drops the initial order silently", t => {
  const {sample, save, storage} = booth(t)
  for (let n = 0; n < 361; n++) sample(n % 2 ? a : b)
  save()
  const [night] = readNights(storage)
  assert.equal(night.plays.length, 360)
  assert.equal(night.partial, true)
  assert.deepEqual(night.plan, [a, b])
})
