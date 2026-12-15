import assert from "node:assert/strict"
import test from "node:test"
import {mountBoothKeyboard} from "../../assets/js/dj/booth_keyboard.js"

function fixture() {
  const doc = new EventTarget()
  doc.defaultView = new EventTarget()
  const surface = {contains: el => !el.outside}
  const rehearsal = {ownerDocument: doc, open: true, closest: () => surface}
  const calls = []
  const booth = {
    actFire: () => calls.push("fire"), actPostpone: ms => calls.push(ms),
    actCancel: () => calls.push("cancel"), actAuto: () => calls.push("auto"),
    actThrow: (kind, other) => calls.push(`${kind}${other ? "+shift" : ""}`),
    actLyricStep: dir => calls.push(`lyric${dir}`),
    actSkipFx: other => calls.push(`skip${other ? "+shift" : ""}`),
    engine: {snapshot: () => ({xfadePos: .5}), setCrossfader: pos => calls.push(pos)}
  }
  const release = mountBoothKeyboard(booth, rehearsal)
  function dispatch(hub, type, target, key, repeat = false) {
    const event = new Event(type, {cancelable: true})
    Object.defineProperty(event, "target", {get: () => target})
    event.repeat = repeat
    event.key = key
    hub.dispatchEvent(event)
    return event.defaultPrevented
  }
  const body = doc.body = {tagName: "BODY"}
  const slider = {tagName: "INPUT", type: "range", focus: () => { doc.activeElement = slider }, blur: () => { doc.activeElement = body }}
  const pointerUp = () => dispatch(doc, "pointerup", slider)
  const key = (k, repeat) => dispatch(doc.defaultView, "keydown", doc.activeElement, k, repeat)
  return {doc, rehearsal, slider, body, dispatch, pointerUp, key, calls, release}
}

test("a rehearsal slider stays focused after a pointer adjustment so arrows still go to that control", () => {
  const {doc, slider, body, pointerUp, key, calls} = fixture()
  doc.activeElement = body
  pointerUp()
  assert.equal(doc.activeElement, slider)
  assert.equal(key("ArrowRight"), false)
  assert.deepEqual(calls, [])
})

test("the booth leaves every rehearsal shortcut alone and resumes its controls after the dialog closes", () => {
  const {doc, rehearsal, slider, body, pointerUp, key, calls, release} = fixture()
  for (const target of [slider, {tagName: "BUTTON"}, body]) {
    doc.activeElement = target
    for (const k of ["T", "w", "x", "a", "ArrowLeft", "ArrowRight"]) assert.equal(key(k), false)
  }
  assert.deepEqual(calls, [])
  rehearsal.open = false
  doc.activeElement = slider
  assert.equal(key("ArrowRight"), false)
  pointerUp()
  assert.equal(doc.activeElement, body)
  for (const k of ["T", "w", "w", "x", "a", "ArrowLeft", "ArrowRight"]) assert.equal(key(k), true)
  assert.deepEqual(calls, ["fire", 1000, 1000, "cancel", "auto", .44, .56])
  release()
  doc.activeElement = slider
  pointerUp()
  assert.equal(doc.activeElement, slider)
  doc.activeElement = body
  assert.equal(key("T"), false)
})

test("holding a transport shortcut acts once while continuous controls keep repeating", () => {
  const {rehearsal, key, calls} = fixture()
  rehearsal.open = false
  for (const k of ["T", "x", "a", "w", "ArrowRight"]) {
    key(k, false)
    key(k, true)
    key(k, true)
  }
  key("a", false)
  assert.deepEqual(calls, ["fire", "cancel", "auto", 1000, 1000, 1000, .56, .56, .56, "auto"])
})

test("N takes Auto's next effect out of the roteiro, once per press", () => {
  const {rehearsal, key, calls} = fixture()
  rehearsal.open = false
  assert.equal(key("n", false), true)
  assert.equal(key("n", true), true, "a held key is swallowed, not repeated")
  assert.equal(key("N", false), true)
  assert.deepEqual(calls, ["skip", "skip"])
})

test("fine seeking after clicking a record overview keeps arrows away from the crossfader", () => {
  const {doc, rehearsal, slider, pointerUp, key, calls} = fixture()
  rehearsal.open = false
  slider.closest = selector => selector === ".dj-record-map" ? {} : null
  pointerUp()
  assert.equal(doc.activeElement, slider)
  key("ArrowRight")
  assert.deepEqual(calls, [])
})

test("browsing the FX sheet keeps transport keys local until focus returns to the desk", () => {
  const {doc, rehearsal, body, slider, pointerUp, key, calls} = fixture()
  rehearsal.open = false
  const inSheet = selector => selector === "#dj-fxsheet" ? {} : null
  doc.activeElement = {tagName: "BUTTON", closest: inSheet}
  for (const k of ["T", "a", "e", "n", "ArrowLeft", "ArrowRight"]) assert.equal(key(k), false)
  assert.deepEqual(calls, [])

  slider.closest = inSheet
  pointerUp()
  assert.equal(doc.activeElement, slider)
  assert.equal(key("ArrowRight"), false)
  doc.activeElement = body
  assert.equal(key("ArrowRight"), true)
  assert.deepEqual(calls, [.56])
})

test("only a pointer selection of the set hands the shortcuts back to the decks", () => {
  const {doc, rehearsal, body, dispatch, key, calls, release} = fixture()
  rehearsal.open = false
  const picker = {
    tagName: "SELECT",
    closest: selector => selector === "#dj-set-picker select" ? picker : null,
    blur: () => { doc.activeElement = body }
  }
  doc.activeElement = picker
  dispatch(doc, "pointerdown", picker)
  key("ArrowDown")
  dispatch(doc, "change", picker)
  assert.equal(doc.activeElement, picker)
  assert.equal(key("ArrowRight"), false)
  assert.deepEqual(calls, [])
  dispatch(doc, "pointerdown", picker)
  dispatch(doc, "change", picker)
  assert.equal(doc.activeElement, body)
  assert.equal(key("ArrowRight"), true)
  assert.deepEqual(calls, [.56])
  release()
})

test("adjusting the global player keeps its keyboard focus and leaves the DJ transport alone", () => {
  const {doc, rehearsal, slider, dispatch, calls, key} = fixture()
  rehearsal.open = false
  slider.outside = true
  doc.activeElement = slider
  dispatch(doc, "pointerup", slider)
  assert.equal(doc.activeElement, slider)
  assert.equal(key("ArrowRight"), false)
  doc.activeElement = {tagName: "BUTTON", outside: true}
  assert.equal(key("a"), false)
  assert.deepEqual(calls, [])
})

test("E, S and R throw an effect; Shift aims at the other deck; a held key throws once", () => {
  const {doc, body, calls, rehearsal} = fixture()
  rehearsal.open = false
  doc.activeElement = body
  const press = (key, shift = false, repeat = false) => {
    const event = new Event("keydown", {cancelable: true})
    Object.defineProperty(event, "target", {get: () => body})
    Object.assign(event, {key, shiftKey: shift, repeat})
    doc.defaultView.dispatchEvent(event)
    return event.defaultPrevented
  }
  assert.equal(press("e"), true)
  assert.equal(press("S", true), true)
  assert.equal(press("r"), true)
  assert.equal(press("e", false, true), true)
  assert.equal(press("p"), true)
  assert.equal(press("U", true), true)
  assert.equal(press("g"), true)
  assert.equal(press("g", false, true), true, "a held key does not re-fire")
  assert.deepEqual(calls, ["eco", "salao+shift", "radio", "plateia", "subida+shift", "pingpong"])
})

test("comma and period step the stopped deck through its sung lines", () => {
  const {rehearsal, key, calls} = fixture()
  rehearsal.open = false
  assert.equal(key(","), true)
  assert.equal(key("."), true)
  assert.equal(key(".", true), true)
  assert.deepEqual(calls, ["lyric-1", "lyric1", "lyric1"])
})

test("shortcuts still reach the booth when focus rests on the page region around it", () => {
  const {doc, rehearsal, key, calls} = fixture()
  rehearsal.open = false
  doc.activeElement = {tagName: "MAIN", outside: true, contains: () => true}
  assert.equal(key("T"), true)
  doc.activeElement = {tagName: "ASIDE", outside: true, contains: () => false}
  assert.equal(key("T"), false)
  assert.deepEqual(calls, ["fire"])
})
