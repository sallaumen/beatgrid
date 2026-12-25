import assert from "node:assert/strict"
import test from "node:test"
import {nightEnd, packLines, passageIn, suggestedDeadline, widthOf} from "../../assets/js/dj/night_clock.js"

const minute = 60_000
const record = (id, ms, options = {}) => Object.freeze({
  id, ms, inMs: 0, restMs: 0, blocked: false, jump: null, ...options
})

test("the night folds without changing order, identity or scale between lines", () => {
  const records = Array.from({length: 44}, (_, i) =>
    record(i, (150 + (i * 17 % 72)) * 1000, {trackId: i % 5}))
  const {lines, pxPerMs} = packLines(records, 1190, 640)
  assert.ok(lines.length <= Math.floor(640 / 58))
  const flat = lines.flat()
  assert.equal(flat.length, records.length)
  flat.forEach((song, i) => assert.equal(song, records[i]))
  for (const line of lines) {
    const size = line.reduce((total, song) => total + widthOf(song, pxPerMs), 0)
    assert.ok(size <= 1190)
    for (const song of line) assert.equal(widthOf(song, pxPerMs), song.ms * pxPerMs)
  }
})

test("the scale grows to fill the tightest line, leaving the last one short", () => {
  const records = [1, 2, 3].map(i => record(i, 3 * minute))
  const {lines, pxPerMs} = packLines(records, 900, 116)
  assert.deepEqual(lines, [records.slice(0, 2), records.slice(2)])
  assert.ok(Math.abs(widthOf(records[2], pxPerMs) - 450) < 0.01)
})

test("a long queue scrolls vertically instead of squeezing every record", () => {
  const records = Array.from({length: 100}, (_, i) => record(i, 4 * minute))
  const {lines, pxPerMs} = packLines(records, 1190, 640)
  assert.ok(lines.length > Math.floor(640 / 58))
  assert.ok(pxPerMs >= 44 / minute)
  assert.equal(widthOf(record(101, null), pxPerMs), widthOf(record(102, 3 * minute), pxPerMs))
  assert.ok(widthOf(record(103, 4000), pxPerMs) >= 44)
  assert.deepEqual(packLines([], 0, 0).lines, [])
})

test("the current cue, upcoming rest and scheduled exit span midnight", () => {
  const now = new Date(2026, 11, 25, 23, 59, 30).getTime()
  const records = [
    record("earlier", 2 * minute),
    record("now", minute, {inMs: 12_000, restMs: 5000}),
    record("after", 2 * minute, {restMs: 8000, jump: 20}),
    record("last", minute, {jump: -14})
  ]
  const timing = nightEnd(now, records, 1, 30_000)
  assert.deepEqual(timing.starts, [now - 155_000, now - 30_000, now + 38_000, now + 158_000])
  assert.equal(timing.endMs, new Date(2026, 11, 26, 0, 3, 8).getTime())
  assert.equal(timing.nextRest, 2)
  assert.equal(timing.nextRisk, 3)
  assert.equal(timing.approximate, false)
})

test("a missing file occupies the map but neither it nor its pause uses floor time", () => {
  const blocked = record("gone", null, {blocked: true, restMs: 6000})
  assert.equal(widthOf(blocked, 44 / minute), 132)
  const records = [record("live", minute), blocked, record("last", 2 * minute, {jump: 20})]
  assert.deepEqual(nightEnd(0, records, 0), {
    starts: [0, minute, minute], endMs: 3 * minute, nextRest: -1, nextRisk: 1, approximate: false
  })
})

test("a duration estimate only affects the end while that record is still ahead or playing", () => {
  const records = [record("estimated", null), record("last", minute)]
  assert.equal(nightEnd(0, records, 0).endMs, 4 * minute)
  assert.ok(nightEnd(0, records, 0).approximate)
  assert.equal(nightEnd(0, records, 1).approximate, false)
  assert.equal(nightEnd(0, records, 1, 2 * minute).endMs, 0)
  assert.equal(nightEnd(0, records, records.length).endMs, 0)
  assert.deepEqual(nightEnd(1000, [], 0), {
    endMs: 1000, starts: [], nextRisk: -1, nextRest: -1, approximate: false
  })
})

test("the agreed time is local, wrapping to the next calendar day only when earlier", () => {
  const start = new Date(2026, 11, 31, 21, 15).getTime()
  assert.equal(suggestedDeadline(start, "00:00"), new Date(2027, 0, 1, 0, 0).getTime())
  assert.equal(suggestedDeadline(start, "23:59"), new Date(2026, 11, 31, 23, 59).getTime())
  assert.equal(suggestedDeadline(start, "21:15"), start)
  for (const bad of ["", "3:2", "24:00", "00:60", "23:05:00", null, ["09:13"]]) {
    assert.equal(suggestedDeadline(start, bad), null)
  }
})

test("asking for an earlier occurrence keeps the one on air as anchor even at the end", async () => {
  const {nextPosition} = await import("../../assets/js/dj/night_clock.js")
  const order = ["A", "B", "A2", "D"].map(id => ({id}))
  assert.equal(nextPosition(order, "A", "B"), 2)
  assert.equal(nextPosition(order, "A", "D"), 4)
  assert.equal(nextPosition(order, "D", "A"), 2)
  assert.equal(nextPosition(order, "A2", null), 1)
  assert.equal(nextPosition(order, "A", "A"), null)
  assert.equal(nextPosition(order, "gone", "A"), null)
})

test("deadline balance agrees with the two displayed minute clocks", async () => {
  const {minutesPast} = await import("../../assets/js/dj/night_clock.js")
  const limit = new Date(2026, 0, 1, 1, 45).getTime()
  assert.equal(minutesPast(limit + 60 * minute + 59_999, limit), 60)
  assert.equal(minutesPast(limit - 1, limit), -1)
})

test("the passage is counted in the room's time, and a loop holds it", () => {
  const deck = (rate, on = false) => ({playbackRate: rate, loop: {on}})
  assert.deepEqual(passageIn(deck(1), 60_000), ["1:00", "Passagem em"])
  assert.deepEqual(passageIn(deck(1.2), 60_000), ["0:50", "Passagem em"])
  assert.deepEqual(passageIn(deck(1), 59_100), ["1:00", "Passagem em"], "rounds up like the Próxima card")
  assert.deepEqual(passageIn(deck(1), -500), ["0:00", "Passagem em"])
  assert.deepEqual(passageIn(deck(1, true), 60_000), ["espera", "Loop ligado"])
})
