import assert from "node:assert/strict"
import test from "node:test"
import {mountDeckFace} from "../../assets/js/dj/deck_face.js"

// Any id the face asks for exists; the tests look only at the ones they name.
const view = new EventTarget()

function element(id) {
  const classes = new Set(), attributes = {}
  const node = Object.assign(new EventTarget(), {
    id, ownerDocument: {defaultView: view}, dataset: {}, style: {setProperty() {}, removeProperty() {}}, children: [], textContent: "", value: "", hidden: false, disabled: false, title: "",
    classList: {add: c => classes.add(c), remove: c => classes.delete(c), contains: c => classes.has(c), toggle: (c, on) => on ? classes.add(c) : classes.delete(c)},
    setAttribute(name, value) { attributes[name] = value }, getAttribute: name => attributes[name] ?? null, removeAttribute(name) { delete attributes[name] },
    appendChild(child) { this.children.push(child) },
    querySelector: () => element("part"), querySelectorAll: () => [], setPointerCapture() {}, closest: () => null, focus() {}
  })
  return Object.defineProperty(node, "innerHTML", {set() { node.children.length = 0 }})
}

function rig({audible = false, lyrics = null, record = {id: "one"}} = {}) {
  const nodes = {"dj-lyrics-a": lyrics}, calls = []
  const doc = {activeElement: null, getElementById: id => id in nodes ? nodes[id] : nodes[id] = element(id), createElement: element}
  const deck = {
    bpm: 120, baseRate: 1, playbackRate: 1, trackId: "one", cueState: null, loop: {on: false}, el: {duration: 60},
    audible: () => deck.playing, playing: audible, platterTime: () => 12.3456,
    ended: () => false, ready: () => true
  }
  const engine = {
    decks: {a: deck, b: {...deck, bpm: 100}}, scratchPosSec: () => null,
    cueButton: (d, down) => calls.push(["cue", d, down]), cueTo: (d, ms) => calls.push(["cueTo", d, ms])
  }
  const face = mountDeckFace({doc, d: "a", engine, accent: "#000", reducedMotion: {matches: true}, track: () => record,
    markCue: ms => calls.push(["mark", ms]), log: text => calls.push(["log", text]), notice: text => calls.push(["notice", text])})
  const fire = (id, type, fields = {}) => {
    const event = Object.assign(new Event(type, {cancelable: true}), fields)
    if (fields.on) Object.defineProperty(event, "target", {value: fields.on})
    nodes[id].dispatchEvent(event)
    return event
  }
  return {face, deck, calls, nodes, fire}
}

test("Cue presses once however it is held, and any way of letting go releases it", () => {
  for (const letGo of [["keyup", {key: " "}], ["blur", {}]]) {
    const {calls, fire} = rig()
    fire("dj-cue-a", "keydown", {key: " "})
    fire("dj-cue-a", "keydown", {key: " ", repeat: true})
    fire("dj-cue-a", ...letGo)
    fire("dj-cue-a", "pointerup")
    assert.deepEqual(calls, [["cue", "a", true], ["cue", "a", false]], letGo[0])
  }
})

test("only the main pointer button holds Cue", () => {
  const {calls, fire} = rig()
  fire("dj-cue-a", "pointerdown", {button: 2, pointerId: 1})
  assert.deepEqual(calls, [])
})

test("a superseded automatic entry leaves the ticks but the DJ's cues keep their pads", () => {
  const {face, nodes} = rig()
  const record = {
    id: "one", launchMs: 1200, opening: {start_ms: 1200, confidence: "manual", summary: "Entrada 1,2 s", description: "Sua."},
    markers: [{type: "intro", ms: 800, source: "auto"}, {type: "cue", ms: 9000, label: "Refrão"}], lyrics: []
  }
  face.loaded(record)
  assert.deepEqual(record.visibleMarkers.map(marker => marker.ms), [9000])
  assert.equal(nodes["dj-opening-a"].textContent, "Entrada 1,2 s")
  assert.equal(nodes["dj-opening-a"].hidden, false)
  const pads = [1, 2, 3].map(n => nodes[`dj-pad-a-${n}`]).filter(pad => !pad.disabled)
  assert.ok(pads.some(pad => Number(pad.dataset.ms) === 9000))
  face.cleared()
  assert.ok([1, 2, 3].every(n => nodes[`dj-pad-a-${n}`].disabled && !("ms" in nodes[`dj-pad-a-${n}`].dataset)))
  assert.equal(nodes["dj-marks-a"].children.length, 0)
})

test("a sung line cues a stopped deck and is refused on air", () => {
  const line = {closest: selector => selector === "[data-lyric-ms]" ? {dataset: {lyricMs: "5000"}} : null}
  const stopped = rig()
  stopped.fire("dj-deck-a", "click", {on: line})
  assert.deepEqual(stopped.calls, [["cueTo", "a", 5000]])
  const live = rig({audible: true})
  live.fire("dj-deck-a", "click", {on: line})
  assert.equal(live.calls[0][0], "notice")
})

test("Marcar saves the needle to the millisecond", () => {
  const {calls, fire} = rig()
  fire("dj-markcue-a", "click")
  assert.deepEqual(calls, [["mark", 12346]])
})

test("a mix recalled by the engine moves the fader; a chain reset leaves the speed alone", () => {
  const {face, nodes} = rig()
  face.showMix({level: 0.5, vinyl: true, rate: 1.1})
  assert.equal(nodes["dj-level-a"].value, 50)
  assert.equal(Math.round(nodes["dj-pitch-a"].value), 75)
  face.showMix({level: 1, vinyl: false})
  assert.equal(Math.round(nodes["dj-pitch-a"].value), 75)
  assert.equal(nodes["dj-vinil-a"].dataset.on, "false")
})

test("the tempo and the pitch are read with the decimal comma", () => {
  const {face, deck, nodes} = rig({record: {id: "one", bpm: 120}})
  Object.assign(deck, {baseRate: 1.025, playbackRate: 1.025})
  face.paint()
  assert.equal(nodes["dj-jogbpm-a"].textContent, "123,0")
  assert.equal(nodes["dj-pitchlab-a"].textContent, "2,5%")
  face.loaded({id: "one", bpm: 120, markers: [], lyrics: []})
  assert.equal(nodes["dj-pitchlab-a"].textContent, "0,0%")
})
