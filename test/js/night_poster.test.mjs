import assert from "node:assert/strict"
import test from "node:test"
import {posterPages, recordAt} from "../../assets/js/night_poster.js"

function pageAt(pages, start, time) {
  const track = recordAt(pages, start, time)
  return pages.findIndex(page => page.tracks.includes(track))
}

const night = Array.from({length: 85}, (_, i) => ({
  i, ms: 180000, at: i * 180, dur: 180, block: i % 5 ? null : "Parte " + i / 5,
}))

test("a long group keeps each set intact and in order even with repeated titles", () => {
  const pages = posterPages(night)
  assert.equal(pages.length, 17)
  assert.deepEqual(pages.flatMap(p => p.tracks), night)
  for (const page of pages) assert.equal(page.tracks[0].block, page.name)
})

test("balance a long standalone set without leaving an orphan", () => {
  const pages = posterPages(night.slice(0, 17).map(t => ({...t, block: null})))
  assert.deepEqual(pages.map(p => p.tracks.length), [6, 6, 5])
  assert.deepEqual(posterPages([]), [])
})

test("find the planned page after midnight, without inventing times beyond a missing duration", () => {
  const pages = posterPages(night)
  assert.equal(pageAt(pages, 22 * 3600, "00:06"), 8)
  assert.equal(pageAt(pages, 22 * 3600, "22:15"), 1)
  assert.equal(pageAt(pages, 22 * 3600, "21:59"), -1)
  assert.equal(pageAt(pages, 22 * 3600, ""), -1)
  const uncertain = posterPages(night.map(t => t.i === 6 ? {...t, ms: null} : t))
  assert.equal(pageAt(uncertain, 22 * 3600, "00:06"), -1)
  assert.equal(pageAt(uncertain, 22 * 3600, "22:12"), 0)
})

test("the highlighted row agrees with the printed minute across midnight", () => {
  const pages = posterPages([{at: 0, ms: 385000, dur: 385}, {at: 385, ms: 200000, dur: 200}])
  assert.equal(recordAt(pages, 23 * 3600 + 58 * 60, "00:04"), pages[0].tracks[1])
  assert.equal(recordAt(pages, 23 * 3600 + 58 * 60, "00:03"), pages[0].tracks[0])
  assert.equal(recordAt(pages, 23 * 3600 + 58 * 60, "00:12"), undefined)
})
