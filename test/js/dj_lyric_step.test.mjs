import assert from "node:assert/strict"
import test from "node:test"
import {lyricStepDeck, needleMs, stepLine} from "../../assets/js/dj/lyric_step.js"

const lines = [{ms: 4_000}, {ms: 9_000}, {ms: 20_000}]

test("stepping lands on the neighbouring sung line and treats the needle's own line as here", () => {
  assert.equal(stepLine(lines, 0, 1).ms, 4_000)
  assert.equal(stepLine(lines, 9_000, 1).ms, 20_000)
  assert.equal(stepLine(lines, 9_040, -1).ms, 4_000, "a cue read back a few ms late is still that line")
  assert.equal(stepLine(lines, 12_000, -1).ms, 9_000, "mid-line, back returns to the start of the line")
  assert.equal(stepLine(lines, 20_000, 1), null)
  assert.equal(stepLine(lines, 4_000, -1), null)
  assert.equal(stepLine([], 0, 1), null)
})

test("the keys pick the stopped deck that has lyrics, or say why they cannot", () => {
  const deck = (id, over = {}) => ({id, lines, audible: false, open: false, ...over})
  assert.deepEqual(lyricStepDeck([deck("a", {audible: true}), deck("b")]), {deck: "b"})
  assert.deepEqual(lyricStepDeck([deck("a", {lines: []}), deck("b")]), {deck: "b"})
  assert.deepEqual(lyricStepDeck([deck("a"), deck("b", {open: true})]), {deck: "b"})
  assert.deepEqual(lyricStepDeck([deck("a"), deck("b")]), {refusal: "both"})
  assert.deepEqual(lyricStepDeck([deck("a", {open: true}), deck("b", {open: true})]), {refusal: "both"})
  assert.deepEqual(lyricStepDeck([deck("a", {audible: true}), deck("b", {lines: []})]), {refusal: "on_air", deck: "a"})
  assert.deepEqual(lyricStepDeck([deck("a", {lines: []}), deck("b", {lines: []})]), {refusal: "none"})
})

test("the step starts from where the platter is parked, not from the media element", () => {
  // A decoded-only deck (its <audio> errored) keeps a cue as a pending seek.
  const deck = {positionMs: () => 0, platterTime: () => 9}
  assert.equal(stepLine(lines, needleMs(deck), 1).ms, 20_000)
})
