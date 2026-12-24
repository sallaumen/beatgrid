import assert from "node:assert/strict"
import test from "node:test"
import {mountScratchPanel} from "../../assets/js/dj/scratch_panel.js"

function rig({air = "a", loaded = {a: "one", b: "two"}, start = {ok: true}} = {}) {
  const nodes = {}, calls = [], win = new EventTarget()
  const node = id => nodes[id] ??= Object.assign(new EventTarget(), {id, dataset: {}, value: "50", textContent: "", setAttribute() {}, blur() {}})
  const chop = Object.assign(node("chop"), {dataset: {djScratchPat: "chop"}})
  const engine = {
    audibleDeck: () => air, resume() {}, decks: {a: {trackId: loaded.a}, b: {trackId: loaded.b}},
    startAutoScratch: (...args) => { calls.push(["start", ...args]); return start },
    stopAutoScratch: deck => calls.push(["stop", deck]),
    setAutoScratchRate: (...args) => calls.push(["rate", ...args]), setCrossfader: pos => calls.push(["fader", pos])
  }
  const panel = mountScratchPanel({doc: {getElementById: node, querySelectorAll: () => [chop]}, win, engine, log: text => calls.push(["log", text])})
  const fire = (target, type) => target.dispatchEvent(new Event(type, {cancelable: true}))
  return {panel, calls, node, press: () => fire(node("dj-scratch-pad"), "mousedown"), release: () => fire(win, "mouseup"), chop: () => fire(chop, "click")}
}

test("holding the pad scratches the deck that is not on air, with the chosen pattern", () => {
  const {calls, node, chop, press, release} = rig()
  chop(); press(); press()
  assert.equal(node("dj-scratch-pad").dataset.on, "true")
  release(); release()
  assert.deepEqual(calls, [["start", "b", "chop"], ["stop", "b"]])
})

test("a refused scratch leaves the pad up and says why", () => {
  const {calls, node, press, release} = rig({start: {ok: false, reason: "not_ready"}})
  press(); release()
  assert.notEqual(node("dj-scratch-pad").dataset.on, "true")
  assert.deepEqual(calls.slice(1), [["log", "scratch: aguarde a faixa carregar"]])
})

test("a transition that takes the deck lets go of the pad without stopping it twice", () => {
  const {panel, calls, node, press, release} = rig()
  press()
  panel.ended("a")
  assert.equal(node("dj-scratch-pad").dataset.on, "true")
  panel.ended("b"); release()
  assert.equal(node("dj-scratch-pad").dataset.on, "false")
  assert.deepEqual(calls, [["start", "b", "baby"]])
})

test("a silent desk targets the loaded deck", () => {
  const {panel, node} = rig({air: null, loaded: {a: "one", b: null}})
  panel.paint()
  assert.equal(node("dj-scratch-target").textContent, "Deck A")
})
