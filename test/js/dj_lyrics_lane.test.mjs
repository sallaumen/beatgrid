import assert from "node:assert/strict"
import test from "node:test"
import {visibleLyrics} from "../../assets/js/dj/lyrics_lane.js"

const lines = [
  {ms: 2_000, end_ms: 4_000, label: "Vem dançar"},
  {ms: 3_500, end_ms: 9_000, label: "Olha pro céu"},
  {ms: 20_000, label: "Sem fim marcado"},
]

test("a line is cut where the next one starts and only lines inside the window are kept", () => {
  const shown = visibleLyrics(lines, 0, 10, 3)
  assert.deepEqual(shown.map(l => [l.label, l.fromS, l.toS, l.current]), [
    ["Vem dançar", 2, 3.5, true],
    ["Olha pro céu", 3.5, 9, false],
  ])
})

test("the playhead marks the line being sung and a last line without an end still gets a span", () => {
  assert.equal(visibleLyrics(lines, 0, 10, 5).find(l => l.current).label, "Olha pro céu")
  assert.deepEqual(visibleLyrics(lines, 15, 10, 21).map(l => [l.label, l.toS, l.current]), [
    ["Sem fim marcado", 25, true],
  ])
  assert.deepEqual(visibleLyrics(undefined, 0, 10, 0), [])
})

test("text may run on through the silence until the next line starts", () => {
  const [first, second] = visibleLyrics(lines, 0, 30, 0)
  assert.equal(first.textToS, 3.5)
  assert.equal(second.toS, 9)
  assert.equal(second.textToS, 20)
})
