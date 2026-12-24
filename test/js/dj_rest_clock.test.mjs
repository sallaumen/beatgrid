import assert from "node:assert/strict"
import test from "node:test"
import {createRestClock} from "../../assets/js/dj/rest_clock.js"

// A three-second rest whose next record opens with `opening` ms of silence, on a clock moved by hand.
function rest(t, {durationMs = 3000, opening = 0} = {}) {
  t.mock.timers.enable({apis: ["setTimeout", "Date"], now: 1000})
  t.mock.method(performance, "now", () => Date.now())
  const next = {standing: true, opening}
  const entries = []
  const clock = createRestClock(durationMs, {
    isOpen: () => next.standing,
    openingMs: () => next.opening,
    enter: how => entries.push({...how, atMs: Date.now() - 1000}),
  })
  const begin = (facts = {}) => clock.begin({heardMs: 0, releaseMs: 0, creditMs: 0, ...facts})
  // One long tick would run a late timer with the clock already at the end of the tick.
  const tick = ms => { for (let i = 0; i < ms; i++) t.mock.timers.tick(1) }
  return {clock, next, entries, begin, tick}
}
const onTime = {byHand: false, credited: false}

test("the next record enters once, when the whole rest has passed", t => {
  const {clock, entries, begin, tick} = rest(t)
  assert.deepEqual([clock.begun, clock.overdue], [false, false], "the outgoing record still plays")
  begin()
  assert.deepEqual([clock.begun, clock.overdue, clock.remainingMs()], [true, false, 3000])
  tick(2999)
  assert.deepEqual([entries.length, clock.remainingMs()], [0, 1])
  tick(1)
  assert.deepEqual(entries, [{...onTime, atMs: 3000}])
  assert.deepEqual([clock.overdue, clock.remainingMs()], [true, 0])
  tick(10_000)
  assert.equal(entries.length, 1)
  assert.equal(clock.remainingMs(), 0, "an expired rest never counts below zero")
})

test("silence the room already heard shortens the rest, and an echo still ringing lengthens it", t => {
  const {clock, begin} = rest(t)
  begin({heardMs: 800})
  assert.equal(clock.remainingMs(), 2200)
  begin({heardMs: 5000, releaseMs: 350})
  assert.equal(clock.remainingMs(), 350, "the release is still to come")
  const none = createRestClock(0, {isOpen: () => true, openingMs: () => 0, enter() {}})
  none.begin({heardMs: 0, releaseMs: 350, creditMs: 0})
  assert.equal(none.remainingMs(), 0, "no rest asked, none given")
  none.stop()
})

test("W before the rest stretches its length, and during it what is left", t => {
  const {clock, entries, begin, tick} = rest(t)
  assert.equal(clock.extend(2000), 5000)
  begin()
  tick(4000)
  assert.equal(clock.extend(2000), 3000)
  tick(2999)
  assert.equal(entries.length, 0)
  tick(1)
  assert.deepEqual(entries, [{...onTime, atMs: 7000}])
})

test("W after the rest ran out counts from now, not from the missed deadline", t => {
  const {clock, entries, begin, tick} = rest(t)
  begin()
  tick(13_000)
  assert.equal(entries.length, 1, "the record was not ready, so the silence goes on")
  assert.equal(clock.extend(2000), 2000)
  assert.equal(clock.overdue, false)
  tick(1999)
  assert.equal(entries.length, 1)
  tick(1)
  assert.equal(entries.length, 2)
})

test("the next record's own silence is part of the rest", t => {
  const {entries, begin, tick} = rest(t, {opening: 400})
  begin({creditMs: 400})
  tick(2600)
  assert.deepEqual(entries, [{byHand: false, credited: true, atMs: 2600}])
})

test("a credit withdrawn before the end gives the room its silence back", t => {
  const {next, entries, begin, tick} = rest(t, {opening: 400})
  begin({creditMs: 400})
  next.opening = 150
  tick(2600)
  assert.equal(entries.length, 0)
  next.opening = 0
  tick(250)
  assert.equal(entries.length, 0)
  tick(150)
  assert.deepEqual(entries, [{...onTime, atMs: 3000}])
})

test("a credit never grows after the rest began, nor exceeds the rest", t => {
  const {next, clock, entries, begin, tick} = rest(t, {opening: 400})
  begin({creditMs: 400})
  next.opening = 900
  tick(2600)
  assert.deepEqual(entries.map(entry => entry.atMs), [2600])
  begin({creditMs: 9000})
  assert.equal(clock.remainingMs(), 0)
})

test("T ends the rest now, withdrawn credit or not, and leaves no second entry", t => {
  const {next, clock, entries, begin, tick} = rest(t, {opening: 400})
  begin({creditMs: 400})
  next.opening = 0
  tick(1000)
  clock.end(true)
  assert.deepEqual(entries, [{byHand: true, credited: true, atMs: 1000}])
  assert.equal(clock.overdue, true, "a refused entry may be asked for again")
  tick(10_000)
  assert.equal(entries.length, 1)
  clock.end()
  assert.equal(entries.length, 2)
})

test("a pause that no longer stands lets nothing in", t => {
  const {next, clock, entries, begin, tick} = rest(t)
  begin()
  next.standing = false
  clock.end(true)
  tick(3000)
  assert.equal(entries.length, 0)
  assert.equal(clock.overdue, true, "the deadline stays for whoever reopens it")
  next.standing = true
  clock.end()
  assert.equal(entries.length, 1)
})

test("the phrase before the rest shares its timer", t => {
  const {clock, entries, begin, tick} = rest(t)
  const heard = []
  clock.later(4000, () => clock.later(350, () => heard.push("phrase over")))
  tick(4349)
  assert.deepEqual([heard.length, clock.begun], [0, false])
  tick(1)
  assert.deepEqual(heard, ["phrase over"])
  clock.later(4000, () => heard.push("late"))
  begin()
  tick(10_000)
  assert.deepEqual([heard.length, entries.length], [1, 1], "a record that really ended needs no cut phrase")
})

test("stop leaves no timer, whichever part was waiting", t => {
  const {clock, next, entries, begin, tick} = rest(t, {opening: 400})
  const heard = []
  const stopped = part => {
    clock.stop()
    tick(10_000)
    assert.deepEqual([heard, entries], [[], []], part)
  }
  clock.later(4000, () => heard.push("fade"))
  stopped("the phrase")
  clock.later(4000, () => clock.later(350, () => heard.push("pause")))
  tick(4100)
  stopped("the end of the phrase")
  begin({creditMs: 400})
  stopped("the rest")
  clock.extend(2000)
  stopped("a stretched rest")
  begin({creditMs: 400})
  next.opening = 0
  tick(2700)
  stopped("a rest whose credit was withdrawn")
})
