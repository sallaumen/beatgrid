import assert from "node:assert/strict"
import test from "node:test"
import {mountController} from "../../assets/js/dj/controller.js"

function rig({tracks = ["one", "two", "three"], railTab = "fila", query = "", listed = query} = {}) {
  const calls = [], win = new EventTarget(), nodes = {}
  const record = name => (...args) => { calls.push([name, ...args]) }
  const styled = extra => ({style: {}, closest: () => null, scrollIntoView() {}, ...extra})
  const list = id => {
    const node = {dataset: {query: listed}, asked: []}
    node.rows = tracks.map(trackId => styled({dataset: {trackId}, isConnected: true, parentElement: node, getClientRects: () => [{}]}))
    node.querySelectorAll = () => node.rows
    nodes[id] = node
    return node
  }
  const library = list("dj-lib-list"), queue = list("dj-queue-list")
  nodes["dj-lib-query"] = {value: query, form: {matches: () => false, querySelector: () => null, querySelectorAll: () => []}}
  nodes["dj-details-trans"] = {open: false}
  for (const key of ["filter", "echofx", "tom"]) for (const d of ["a", "b"]) nodes[`dj-${key}-${d}`] = styled({id: `dj-${key}-${d}`})
  const doc = {getElementById: id => nodes[id] ?? null, querySelector: () => null, querySelectorAll: () => [...library.rows, ...queue.rows]}
  const fire = ["cut", "echo"].map(name => styled({disabled: false, click: () => calls.push(["fire", name])}))
  const names = ["cueButton", "jogTouch", "playPause", "togglePfl", "cueTo", "beatLoop", "setCrossfader", "setMasterLevel", "setCueLevel", "jogTurn"]
  const controller = mountController({
    doc, win, engine: Object.fromEntries(names.map(name => [name, record(name)])),
    knobs: {turn: record("turn"), zero: record("zero"), letGo() {}}, fireButtons: fire, workspace: {showDesk: record("showDesk")},
    desk: {length: record("length"), sync: record("sync"), pitch: record("pitch")}, push: record("push"), railTab,
    log() {}, notice: record("notice")
  })
  const send = action => {
    calls.length = 0
    win.dispatchEvent(new CustomEvent("dj:midi", {detail: action}))
    return calls.slice()
  }
  const cursor = () => [...library.rows, ...queue.rows].find(row => row.style.outline)?.dataset.trackId ?? null
  return {controller, send, cursor, library, queue, fire, nodes, focus: index => send({type: "focus", index, pressed: true})}
}

test("a level knob is inert in the lists and becomes the focused deck's filter and echo in Efeitos", () => {
  const {send, focus} = rig()
  assert.deepEqual(send({type: "level", deck: "a", value: 0.3}), [])
  focus(3)
  assert.deepEqual(send({type: "level", deck: "a", value: 0.3}), [["turn", "dj-filter-a", 0.3]])
  assert.deepEqual(send({type: "level", deck: "b", value: 0.3}), [["turn", "dj-echofx-a", 0.3]])
  send({type: "browse", delta: 1})
  assert.deepEqual(send({type: "level", deck: "a", value: 0.3}), [["turn", "dj-filter-b", 0.3]])
})

test("the cue level knob sets the phones, the transition length or the tone of the focused deck", () => {
  const {send, focus} = rig()
  assert.deepEqual(send({type: "cue_gain", value: 0.5}), [["setCueLevel", 0.6]])
  focus(4)
  assert.deepEqual(send({type: "cue_gain", value: 1}), [["length", 20]])
  focus(3)
  assert.deepEqual(send({type: "cue_gain", value: 1}), [["turn", "dj-tom-a", 1]])
})

test("pressing browse acts on the section in focus", () => {
  const {send, focus, fire} = rig()
  const press = {type: "browse_press", pressed: true}
  assert.deepEqual(send(press), [["push", "rail_tab", {tab: "biblioteca"}]])
  focus(3)
  assert.deepEqual(send(press), [["zero", "dj-filter-a"], ["zero", "dj-echofx-a"], ["zero", "dj-tom-a"]])
  focus(4)
  send({type: "browse", delta: 1})
  assert.deepEqual(send(press), [["fire", "echo"]])
  fire[1].disabled = true
  assert.deepEqual(send(press), [])
})

test("releasing a button matters only for Cue and the platter", () => {
  const {send} = rig()
  for (const type of ["play", "sync", "pfl", "autoloop", "load_a", "focus"]) {
    assert.deepEqual(send({type, deck: "a", index: 1, pressed: false}), [], type)
  }
  assert.deepEqual(send({type: "cue", deck: "a", pressed: false}), [["cueButton", "a", false]])
  assert.deepEqual(send({type: "jog_touch", deck: "b", pressed: false, inputTime: 5}), [["jogTouch", "b", false, 5]])
})

test("browsing past the last loaded row asks for a page once and goes on when it lands", () => {
  const {send, cursor, library} = rig({railTab: "biblioteca"})
  let land = null, asked = 0
  library.requestLibraryPage = (_down, resume) => { asked++; land = resume; return true }
  for (let i = 0; i < 4; i++) send({type: "browse", delta: 1})
  assert.equal(cursor(), "three")
  assert.equal(asked, 1)
  assert.deepEqual(send({type: "load_a", pressed: true}), [["notice", "Gire o browse para escolher uma faixa antes do LOAD."]])
  library.rows.push({...library.rows[0], style: {}, dataset: {trackId: "four"}})
  land()
  assert.equal(cursor(), "four")
  assert.equal(send({type: "load_a", pressed: true})[0][1], "load_deck")
})

test("LOAD refuses the old rows of a search that is still settling", () => {
  const {send} = rig({railTab: "biblioteca", query: "forro", listed: "forr"})
  assert.equal(send({type: "load_b", pressed: true})[0][0], "notice")
})

test("a late patch cannot undo the list the DJ just asked for", () => {
  const {controller, send, cursor, focus} = rig()
  focus(1)
  send({type: "browse", delta: 1})
  controller.patched("fila")
  assert.equal(cursor(), "one")
  controller.patched("biblioteca")
  controller.patched("fila")
  assert.equal(cursor(), null)
})
