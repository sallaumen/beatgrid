import test from "node:test"
import assert from "node:assert/strict"
import {mountSetTape, tempoScale} from "../../assets/js/set_tape.js"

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

test("only a new relative order moves the visible records around the focused one", t => {
  const motion = []
  let reduced = false
  class Observer { disconnect() {} }
  const browser = {
    window: new EventTarget(), document: {getElementById: () => null},
    ResizeObserver: Observer, IntersectionObserver: Observer,
    matchMedia: () => ({matches: reduced}), requestAnimationFrame: fn => fn(),
  }
  for (const [key, value] of Object.entries(browser)) {
    const old = Object.getOwnPropertyDescriptor(globalThis, key)
    Object.defineProperty(globalThis, key, {configurable: true, value})
    t.after(() => old ? Object.defineProperty(globalThis, key, old) : delete globalThis[key])
  }

  const row = id => ({
    id, contains: el => el === id,
    animate: frames => motion.push([id, frames[0].transform ?? "raised"]),
  })
  const [a, b, c] = ["a", "b", "c"].map(row)
  let visible
  function show(...rows) {
    visible = rows
    rows.forEach((record, i) => { record.offsetTop = i * 60 })
  }
  show(a, b, c)
  browser.document.activeElement = "b"
  const tape = mountSetTape({
    clientHeight: 300, scrollTop: 0, querySelector: () => null,
    querySelectorAll: selector => selector.startsWith("li") ? visible : [],
  })
  t.after(() => tape.destroy())
  const patch = (...rows) => {
    tape.remember()
    show(...rows)
    tape.updated()
    return motion.splice(0)
  }
  assert.deepEqual(patch(b, c), [], "filtering is not reordering")
  assert.deepEqual(patch(c, b).sort(), [["b", "raised"], ["c", "translateY(60px)"]])
  reduced = true
  assert.deepEqual(patch(b, c), [])
  reduced = false
  tape.dropped()
  assert.deepEqual(patch(c, b), [])
})
