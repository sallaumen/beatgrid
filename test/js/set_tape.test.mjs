import test from "node:test"
import assert from "node:assert/strict"
import {tempoScale} from "../../assets/js/set_tape.js"

test("the tape spans whole tens around the set's tempos", () => {
  assert.deepEqual(tempoScale([92, 100, 131]), {low: 80, high: 140, ticks: [80, 90, 100, 110, 120, 130, 140]})
  assert.equal(tempoScale([]), null)
})

test("a set at one tempo still has room to show a jump", () => {
  const {low, high} = tempoScale([100, 101])
  assert(high - low === 40 && low < 100 && high > 101)
})

test("a wide set gets fewer marks", () => {
  assert.deepEqual(tempoScale([70, 170]).ticks, [60, 80, 100, 120, 140, 160, 180])
})
