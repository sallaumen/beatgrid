import {test} from "node:test"
import assert from "node:assert/strict"
import {softTakeover} from "../../assets/js/dj/soft_takeover.js"

const STEP = 1 / 127
const at = code => code / 127

test("a fader that owns the control moves it freely", () => {
  const fader = softTakeover()
  assert.equal(fader(at(0), STEP, 0), "takes")
  assert.equal(fader(at(40), STEP, at(0)), "takes")
  assert.equal(fader(at(127), STEP, at(40)), "takes")
})

test("after AUTO moves the control, noise at rest and a bump change nothing", () => {
  const fader = softTakeover()
  fader(at(0), STEP, 0)
  for (const code of [1, 0, 1]) assert.equal(fader(at(code), STEP, 1), "rest")
  assert.equal(fader(at(9), STEP, 1), "away", "the DJ hears once why the fader does not answer")
  assert.equal(fader(at(14), STEP, 1), "rest")
})

test("a glide owns the control before its first frame is painted", () => {
  const fader = softTakeover()
  fader(at(0), STEP, 0)
  assert.equal(fader(at(1), STEP, 0, 1), "rest")
})

test("the hand takes the control back on reaching or crossing it", () => {
  const slow = softTakeover()
  slow(at(0), STEP, 0)
  slow(at(100), STEP, 1)
  assert.equal(slow(at(127), STEP, 1), "takes")
  assert.equal(slow(at(60), STEP, 1), "takes")

  const fast = softTakeover()
  fast(at(0), STEP, 0)
  assert.equal(fast(at(20), STEP, at(50)), "away")
  assert.equal(fast(at(90), STEP, at(50)), "takes", "a fast throw jumps over the exact position")
})
