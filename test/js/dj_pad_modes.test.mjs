import assert from "node:assert/strict"
import test from "node:test"
import {PAD_MODES, mountPadModes} from "../../assets/js/dj/pad_modes.js"

class El extends EventTarget {
  constructor(attrs = {}) {
    super()
    this.attrs = {...attrs}
    this.hidden = false
    this.tabIndex = 0
    this.focused = false
  }
  getAttribute(name) { return this.attrs[name] }
  setAttribute(name, value) { this.attrs[name] = value }
  focus() { this.focused = true }
}

function booth(storage = new Map()) {
  const ids = {}
  for (const d of ["a", "b"]) {
    ids[`dj-pads-client-${d}`] = new El()
    for (const mode of PAD_MODES) {
      const panelId = mode === "loop" ? `dj-loops-${d}` : `dj-padpanel-${d}-${mode}`
      ids[`dj-padmode-${d}-${mode}`] = new El({"aria-controls": panelId})
      ids[panelId] = new El()
    }
  }
  const pads = mountPadModes({doc: {getElementById: id => ids[id] || null},
    storage: {getItem: k => storage.get(k) ?? null, setItem: (k, v) => storage.set(k, v)}})
  return {ids, pads, storage}
}

const visible = (ids, d) => PAD_MODES.filter(m => !ids[m === "loop" ? `dj-loops-${d}` : `dj-padpanel-${d}-${m}`].hidden)

test("the pads open on the FX bank, one tab in the Tab order", () => {
  const {ids} = booth()
  assert.deepEqual(visible(ids, "a"), ["fx"])
  assert.equal(ids["dj-padmode-a-fx"].getAttribute("aria-selected"), "true")
  assert.deepEqual(PAD_MODES.map(m => ids[`dj-padmode-a-${m}`].tabIndex), [-1, -1, 0])
  assert.equal(ids["dj-pads-client-a"].getAttribute("data-mode"), "fx")
})

test("a click shows its bank on that deck only and is remembered", () => {
  const {ids, storage} = booth()
  ids["dj-padmode-b-cues"].dispatchEvent(new Event("click"))
  assert.deepEqual(visible(ids, "b"), ["cues"])
  assert.deepEqual(visible(ids, "a"), ["fx"])
  assert.equal(storage.get("beatgrid:pad-mode:b"), "cues")
  const again = booth(storage)
  assert.deepEqual(visible(again.ids, "b"), ["cues"])
})

test("arrows move between banks and wrap; Home and End jump; focus follows", () => {
  const {ids} = booth()
  const key = (el, k) => el.dispatchEvent(Object.assign(new Event("keydown"), {key: k, preventDefault() {}}))
  key(ids["dj-padmode-a-fx"], "ArrowRight")
  assert.deepEqual(visible(ids, "a"), ["cues"])
  assert.equal(ids["dj-padmode-a-cues"].focused, true)
  key(ids["dj-padmode-a-cues"], "ArrowLeft")
  assert.deepEqual(visible(ids, "a"), ["fx"])
  key(ids["dj-padmode-a-fx"], "Home")
  assert.deepEqual(visible(ids, "a"), ["cues"])
  key(ids["dj-padmode-a-cues"], "End")
  assert.deepEqual(visible(ids, "a"), ["fx"])
})

test("a stored value that is not a bank falls back to FX", () => {
  const {ids} = booth(new Map([["beatgrid:pad-mode:a", "scratch"]]))
  assert.deepEqual(visible(ids, "a"), ["fx"])
})
