import assert from "node:assert/strict"
import test from "node:test"
import {recordMotion} from "../../assets/js/dj/source_motion.js"

test("the library respects reduced motion even between the capture and the patch", t => {
  let reduced = false, reads = 0
  const panel = {getPropertyValue: () => "120ms"}
  const list = {
    closest: () => panel, clientHeight: 80, children: [],
    getBoundingClientRect() { reads++; return {top: 0, bottom: 80} },
  }
  // A retained query can still reflect the previous preference until the
  // next browser notification. The current document already reports it.
  globalThis.window = {matchMedia: query => ({matches: query.includes("no-preference") !== reduced})}
  globalThis.getComputedStyle = node => node
  t.after(() => { delete globalThis.window; delete globalThis.getComputedStyle })
  const motion = recordMotion(list)
  motion.capture()
  assert.equal(reads, 1)
  reduced = true
  motion.update()
  motion.capture()
  assert.equal(reads, 1, "skip both the animation and the next snapshot")
  reduced = false
  motion.update()
  assert.equal(reads, 1, "never replay an old snapshot")
  motion.capture()
  assert.equal(reads, 2)
})
