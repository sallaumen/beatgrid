import assert from "node:assert/strict"
import test from "node:test"
import {followLyricRow, followScroll, lineLevel, lyricInk} from "../../assets/js/dj/lyrics_motion.js"

test("a band line is fully lit on its first syllable and out by its last", () => {
  assert.equal(lineLevel(3.8, 4, 7), 0)
  assert.equal(lineLevel(4, 4, 7), 1) // a deck cued on the line reads it lit
  assert.equal(lineLevel(6.5, 4, 7), 1)
  assert.equal(lineLevel(7, 4, 7), 0)
  const rising = [3.9, 3.93, 3.96, 3.99].map(s => lineLevel(s, 4, 7))
  assert.deepEqual(rising, [...rising].sort((a, b) => a - b))
  assert.ok(rising[0] > 0 && rising[3] < 1)
})

test("the handoff depends on the needle alone, so a parked picture repeats", () => {
  assert.equal(lineLevel(3.95, 4, 7), lineLevel(3.95, 4, 7))
  // A line shorter than two ramps still peaks and never overshoots.
  assert.ok(lineLevel(4.05, 4, 4.1) <= 1 && lineLevel(4.05, 4, 4.1) > 0.8)
})

test("reduced motion cuts the band line on and off at its sung span", t => {
  globalThis.matchMedia = () => ({matches: true})
  t.after(() => delete globalThis.matchMedia)
  assert.deepEqual([3.95, 4, 6.95, 7].map(s => lineLevel(s, 4, 7)), [0, 1, 1, 0])
})

test("the ink ramp ends on the DESIGN.md colours", () => {
  assert.equal(lyricInk(0), "rgb(148,152,166)")
  assert.equal(lyricInk(1), "rgb(238,240,245)")
})

test("the list glides to a neighbouring row, cuts on a seek and rests when the row shows", () => {
  const box = {scrollTop: 0, boxHeight: 144}
  assert.equal(followScroll({rowTop: 48, rowHeight: 24, ...box}), null)
  assert.deepEqual(followScroll({rowTop: 144, rowHeight: 24, ...box}), {top: 96, smooth: true})
  assert.deepEqual(followScroll({rowTop: 960, rowHeight: 24, ...box}), {top: 912, smooth: false})
  assert.deepEqual(followScroll({rowTop: 0, rowHeight: 24, scrollTop: 30, boxHeight: 144}), {top: 0, smooth: true})
})

test("a DJ walking the lines from the keyboard takes focus and the list along", () => {
  const scrolls = []
  const list = ({hover = false, focused = null}) => ({scrollTop: 0, clientHeight: 144,
    matches: () => hover, querySelector: () => focused, scrollTo: to => scrolls.push(to.top)})
  const row = box => ({offsetTop: 960, offsetHeight: 24, focused: false, closest: () => box,
    focus() { this.focused = true }})

  // Focus rests on the line that was current: it travels to the new one, even under the pointer.
  const previous = {}
  const walked = row(list({hover: true, focused: previous}))
  followLyricRow(walked, previous)
  assert.equal(walked.focused, true)
  assert.deepEqual(scrolls, [912])

  // A LiveView patch dropped the mark (no previous row): focus on a line still travels.
  const patched = row(list({focused: {dataset: {lyricMs: "4000"}}}))
  followLyricRow(patched, null)
  assert.equal(patched.focused, true)
  scrolls.length = 1

  // Focus anywhere else in the list means the DJ is reading it: hold still.
  const reading = row(list({focused: {}}))
  followLyricRow(reading, previous)
  assert.equal(reading.focused, false)
  assert.equal(scrolls.length, 1)
})
