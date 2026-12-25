import assert from "node:assert/strict"
import test from "node:test"
import {mountKnobs} from "../../assets/js/dj/knobs.js"

// One bipolar tone knob (-100..100) and one punch knob (0..100), without their dials.
function rig() {
  const driven = [], inputs = {}
  const knobs = [["tone", -100, "true"], ["punch", 0, "false"]].map(([id, min, bipolar]) => {
    const input = Object.assign(new EventTarget(), {
      id, min: String(min), max: "100", setPointerCapture() {},
      getAttribute: name => name === "aria-keyshortcuts" ? "0" : null, closest: () => knob
    })
    let value = "0"
    Object.defineProperty(input, "value", {get: () => value, set: v => { value = String(v) }})
    const parts = {".dj-knob-native": input, ".dj-knob-rotor": {style: {}}, ".dj-knob-num": {}}
    const knob = {dataset: {bipolar}, querySelector: selector => parts[selector] ?? null, parts}
    inputs[id] = input
    return knob
  })
  const desk = mountKnobs({
    doc: {getElementById: id => inputs[id]}, root: {querySelectorAll: () => knobs},
    drive: {tone: v => driven.push(["tone", v]), punch: v => driven.push(["punch", v])}
  })
  const send = (id, type, fields = {}) => inputs[id].dispatchEvent(Object.assign(new Event(type, {cancelable: true}), fields))
  return {desk, driven, inputs, send, angle: id => knobs[id === "tone" ? 0 : 1].parts[".dj-knob-rotor"].style.transform}
}

test("a value the engine reports redraws the dial without driving the sound again", () => {
  const {desk, driven, inputs, angle} = rig()
  desk.show("tone", 50)
  assert.equal(inputs.tone.value, "50")
  assert.equal(angle("tone"), "rotate(67.5deg)")
  assert.deepEqual(driven, [])
})

test("a physical knob covers the whole range once and zero returns to neutral", () => {
  const {desk, driven, inputs} = rig()
  desk.turn("tone", 0.5)
  desk.turn("tone", 0.25)
  desk.turn("punch", 0)
  desk.turn("punch", 0.25)
  desk.zero("tone")
  assert.deepEqual(driven, [["tone", 0], ["tone", -0.5], ["punch", 0], ["punch", 0.25], ["tone", 0]])
  assert.equal(inputs.tone.value, "0")
})

test("a physical knob resting elsewhere takes the sound only on reaching the value on screen", () => {
  const {desk, driven} = rig()
  assert.equal(desk.turn("tone", 1), "away")
  assert.equal(desk.turn("tone", 0.9), "rest", "said once")
  assert.deepEqual(driven, [])
  assert.equal(desk.turn("tone", 0.4), "takes")
  assert.deepEqual(driven, [["tone", -0.2]])

  desk.show("tone", 0) // a new record came in neutral
  assert.notEqual(desk.turn("tone", 0.408), "takes", "one step of noise moves nothing")
  assert.equal(driven.length, 1)

  desk.letGo() // the knob now stands for another deck, and moves meanwhile
  assert.equal(desk.turn("punch", 0.6), "away")
  assert.equal(driven.length, 1)
})

test("a drag follows only the pointer that grabbed the knob and stays in range", () => {
  const {driven, inputs, send} = rig()
  send("tone", "pointerdown", {button: 0, pointerId: 1, clientY: 100})
  send("tone", "pointermove", {pointerId: 2, clientY: 0})
  assert.deepEqual(driven, [])
  send("tone", "pointermove", {pointerId: 1, clientY: 25})
  assert.equal(inputs.tone.value, "100")
  send("tone", "pointermove", {pointerId: 1, clientY: -500})
  assert.deepEqual(driven, [["tone", 1]])
  send("tone", "pointerup", {pointerId: 1})
  send("tone", "pointermove", {pointerId: 1, clientY: 100})
  assert.equal(inputs.tone.value, "100")
})

test("double click finds the middle of a bipolar knob and the floor of a plain one", () => {
  const {desk, inputs, send} = rig()
  desk.show("tone", 40); desk.show("punch", 40)
  send("tone", "dblclick"); send("punch", "dblclick")
  assert.deepEqual([inputs.tone.value, inputs.punch.value], ["0", "0"])
})
