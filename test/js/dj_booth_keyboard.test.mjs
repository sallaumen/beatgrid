import assert from "node:assert/strict"
import test from "node:test"
import {mountBoothKeyboard} from "../../assets/js/dj/booth_keyboard.js"
import {keyMarks} from "../../assets/js/dj/booth_keys.js"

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
    keys: {toggle: () => calls.push("keys")},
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
  const {doc, rehearsal, slider, body, pointerUp, key, calls} = fixture()
  rehearsal.open = false
  slider.closest = selector => selector === ".dj-record-map" ? {} : null
  pointerUp()
  assert.equal(doc.activeElement, slider)
  for (const k of ["ArrowLeft", "ArrowRight", "Home", "End", "PageUp", "PageDown", " "]) {
    assert.equal(key(k), false, `${k} stays with the map`)
  }
  assert.deepEqual(calls, [])
  // The click only chose a passage: the letters still belong to the booth.
  for (const k of ["w", "x", "a", "e", "n", "?", "."]) assert.equal(key(k), true, `${k} reaches the booth`)
  assert.deepEqual(calls, [1000, "cancel", "auto", "eco", "skip", "keys", "lyric1"])
  assert.equal(doc.activeElement, slider, "the arrows can go on seeking")
  // T may put this very record on air: from here an arrow must not skip through it.
  calls.length = 0
  assert.equal(key("t"), true)
  assert.equal(doc.activeElement, body)
  assert.equal(key("ArrowRight"), true)
  assert.deepEqual(calls, ["fire", .56])
})

test("the open FX sheet keeps only the keys its focused control uses; the booth answers the rest once", () => {
  const {doc, rehearsal, body, slider, pointerUp, key, calls} = fixture()
  rehearsal.open = false
  const inSheet = selector => selector === "#dj-fxsheet" ? {} : null
  const own = ["ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "Home", "End", "PageUp", "PageDown", " ", "Enter", "Tab", "Escape"]
  const checkbox = {tagName: "INPUT", type: "checkbox", closest: inSheet}
  // A tab, a switch, a priority bar and the scrolling catalog are not fields: only named keys and Space are theirs.
  for (const target of [{tagName: "BUTTON", closest: inSheet}, {tagName: "DIV", closest: inSheet}, checkbox]) {
    doc.activeElement = target
    calls.length = 0
    for (const k of own) assert.equal(key(k), false, `${k} stays with the sheet's ${target.tagName}`)
    assert.deepEqual(calls, [])
    for (const k of ["T", "w", "x", "a", "e", "R", "n", ",", "."]) assert.equal(key(k), true, `${k} reaches the booth`)
    assert.deepEqual(calls, ["fire", 1000, "cancel", "auto", "eco", "radio", "skip", "lyric-1", "lyric1"])
  }

  // A sheet slider keeps focus after the pointer so its arrows go on adjusting it, not the crossfader.
  slider.closest = inSheet
  calls.length = 0
  pointerUp()
  assert.equal(doc.activeElement, slider)
  for (const k of own) assert.equal(key(k), false)
  assert.equal(key("n"), true)
  assert.equal(key("n", true), true, "a held key is swallowed, not repeated")
  assert.deepEqual(calls, ["skip"])

  // A field that takes typing keeps every key, in the sheet as on the desk.
  calls.length = 0
  for (const field of [{tagName: "INPUT", type: "text", closest: inSheet}, {tagName: "TEXTAREA", closest: inSheet},
    {tagName: "SELECT", closest: inSheet}, {tagName: "DIV", isContentEditable: true, closest: inSheet}]) {
    doc.activeElement = field
    for (const k of ["e", "n", "T", "ArrowRight", " "]) assert.equal(key(k), false)
  }
  assert.deepEqual(calls, [])

  doc.activeElement = body
  assert.equal(key("ArrowRight"), true)
  assert.deepEqual(calls, [.56])
})

test("outside the sheet a focused fader keeps every key, as before", () => {
  const {doc, rehearsal, slider, key, calls} = fixture()
  rehearsal.open = false
  doc.activeElement = slider
  for (const k of ["e", "n", "ArrowRight"]) assert.equal(key(k), false)
  assert.deepEqual(calls, [])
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

test("? shows the keys, and a field being typed in keeps the character", () => {
  const {doc, rehearsal, body, key, calls} = fixture()
  rehearsal.open = false
  doc.activeElement = body
  assert.equal(key("?"), true)
  doc.activeElement = {tagName: "INPUT", type: "search"}
  assert.equal(key("?"), false)
  assert.deepEqual(calls, ["keys"])
})

test("the plain effect letters sit on the deck on air and Shift on the other one", () => {
  const marks = Object.fromEntries(keyMarks("b"))
  assert.equal(marks["#dj-throw-b-eco"], "E")
  assert.equal(marks["#dj-throw-a-eco"], "⇧E")
  assert.equal(marks["#dj-pauta-b .booth-pauta-head"], "N")
  assert.equal(marks["#dj-pauta-a .booth-pauta-head"], "⇧N")
})

test("numbers only choose a visible standby row once, never fire a transition", () => {
  const {doc, rehearsal, slider, body, key, calls, release} = fixture()
  const surface = rehearsal.closest()
  rehearsal.open = false
  const frames = []
  doc.defaultView.requestAnimationFrame = frame => frames.push(frame)
  const button = {click: () => calls.push("load"), getClientRects: () => [1], getAttribute: () => "b"}
  surface.querySelector = selector => selector.includes('data-standby="2"') ? button : null
  doc.querySelector = () => null
  doc.activeElement = body
  assert.equal(key("2"), true)
  key("2", true)
  button.getClientRects = () => []
  key("2")
  button.getClientRects = () => [1]
  doc.activeElement = slider
  key("2")
  doc.activeElement = body
  doc.querySelector = () => ({open: true})
  key("2")
  release()
  assert.deepEqual(calls, ["load"])
  assert.equal(frames.length, 1)
  frames[0]() // a closed booth cannot redirect the next keystroke
})

test("the manual cut stays out of keyboard focus until this record can play", async () => {
  const {standbyStatus} = await import("../../assets/js/dj/booth_keyboard.js")
  const deck = {id: "b", trackId: "song", ready: () => false, el: {}}
  assert.equal(standbyStatus(deck), "Carregando B…")
  deck.ready = () => true
  assert.equal(standbyStatus(deck), "B pronto · troca manual")
  deck.el.error = {}
  assert.equal(standbyStatus(deck), "Falha no deck B")
})
