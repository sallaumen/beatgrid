import assert from "node:assert/strict"
import test from "node:test"
import {mountRecordMap} from "../../assets/js/dj/record_map.js"

function fixture(ownerDocument) {
  const paths = []
  const ctx = {clearRect() { paths.push([]) }, fillRect(x, y, w, h) { paths.at(-1).push([x, h]) }}
  const canvas = Object.assign(new EventTarget(), {clientWidth: 2, clientHeight: 16, getContext: () => ctx})
  const range = Object.assign(new EventTarget(), {ownerDocument, value: "0", disabled: true, setAttribute(name, value) { this[name] = value }})
  const fill = {style: {}}
  const target = {style: {}, hidden: true}
  const time = {textContent: ""}
  const root = {querySelector: selector => ({canvas, input: range, "[data-map-fill]": fill, "[data-map-target]": target, "[data-map-time]": time})[selector]}
  const seeks = []
  const deck = {trackId: "one", loadToken: 1, el: {duration: 100}, ready: () => true, platterTime: () => 5}
  const map = mountRecordMap(root, deck, ms => seeks.push(ms), "#2d9cff")
  const wave = {peaks: Float32Array.of(0, 1, 0, 0, 0, 0, 0.5, 0)}
  map.resize(1)
  return {map, range, canvas, deck, seeks, wave, paths, time, fill, target}
}

test("playing updates the clock while the cached whole-record envelope retains short transients", () => {
  const {map, canvas, wave, paths, time} = fixture()
  map.paint(wave, 7)
  assert.deepEqual(paths.at(-1), [[0, 16], [1, 8]])
  const frames = paths.length
  map.paint(wave, 29)
  assert.equal(paths.length, frames)
  assert.equal(time.textContent, "0:29 / 1:40")
  canvas.clientWidth = 4
  map.resize(2)
  map.paint(wave, 29)
  assert.equal(canvas.width, 8)
  assert.equal(paths.length, frames + 1)
  map.paint(null, 0)
  assert.deepEqual(paths.at(-1), [])
  map.destroy()
})

test("dragging previews the destination while the playhead follows the record until release", () => {
  const {map, deck, wave, range, fill, target, time, seeks} = fixture()
  deck.el.duration = 7200
  map.paint(wave, 35)
  range.dispatchEvent(new Event("pointerdown"))
  range.value = "6480"
  map.paint(wave, 36)
  assert.equal(fill.style.width, "0.5%")
  assert.equal(target.hidden, false)
  assert.equal(target.style.left, "90%")
  assert.equal(time.textContent, "Ir para 108:00")
  assert.equal(range["aria-valuetext"], "Ir para 108:00 de 120:00")
  assert.deepEqual(seeks, [])
  range.dispatchEvent(new Event("change"))
  map.paint(wave, 6480)
  assert.deepEqual(seeks, [6480000])
  assert.equal(target.hidden, true)
  assert.equal(time.textContent, "108:00 / 120:00")
  assert.equal(range["aria-valuetext"], "108:00 de 120:00")
  map.destroy()
})

test("Escape abandons a drag even when WebKit only focuses the range on release", () => {
  const doc = new EventTarget()
  const {map, range, wave, target, seeks, time} = fixture(doc)
  map.paint(wave, 6)
  range.dispatchEvent(new Event("pointerdown"))
  range.value = "75"
  map.paint(wave, 7)
  const escape = () => doc.dispatchEvent(Object.assign(new Event("keydown", {cancelable: true}), {key: "Escape"}))
  assert.equal(escape(), false, "the drag handles Escape")
  map.paint(wave, 8)
  assert.equal(target.hidden, true)
  assert.equal(time.textContent, "0:08 / 1:40")
  range.value = "84"
  range.dispatchEvent(new Event("change"))
  map.paint(wave, 8)
  assert.deepEqual(seeks, [])
  assert.equal(range.value, "8")
  assert.equal(escape(), true, "outside the drag Escape still belongs to the booth")
  map.destroy()
})

test("a full-track seek commits once on release and never seeks a replacement or unready deck", () => {
  const {map, range, deck, seeks, wave} = fixture()
  map.paint(wave, 11)
  range.dispatchEvent(new Event("pointerdown"))
  range.value = "42.61"
  map.paint(wave, 14)
  assert.equal(range.value, "42.61")
  range.dispatchEvent(new Event("change"))
  assert.deepEqual(seeks, [42610])
  range.dispatchEvent(new Event("pointerdown"))
  deck.loadToken++
  deck.trackId = "other"
  map.paint(null, 0)
  range.value = "88"
  range.dispatchEvent(new Event("change"))
  assert.deepEqual(seeks, [42610])
  map.paint(null, 0)
  assert.equal(range.value, "0")
  deck.ready = () => false
  map.paint(null, 0)
  assert.equal(range.disabled, true)
  range.dispatchEvent(new Event("change"))
  assert.deepEqual(seeks, [42610])
  map.destroy()
})

test("the focused position slider seeks by seconds, supports boundaries and reserves Space", () => {
  const {map, range, seeks, wave} = fixture()
  map.paint(wave, 5)
  const press = key => {
    const event = Object.assign(new Event("keydown", {cancelable: true}), {key})
    range.dispatchEvent(event)
    assert.ok(event.defaultPrevented)
  }
  press("ArrowRight")
  press("PageUp")
  press("End")
  press("ArrowRight")
  press("Home")
  press(" ")
  assert.deepEqual(seeks, [6000, 16000, 100000, 100000, 0])
  map.destroy()
})

test("a seek can rebuffer metadata without disabling the focused slider on the same track", () => {
  const {map, range, deck, wave} = fixture()
  deck.el.readyState = 1
  deck.ready = () => false
  map.paint(wave, 0)
  assert.equal(range.disabled, true)
  deck.ready = () => true
  map.paint(wave, 10)
  deck.ready = () => false
  map.paint(wave, 80)
  assert.equal(range.disabled, false)
  deck.el.error = {code: 3}
  map.paint(wave, 80)
  assert.equal(range.disabled, true)
  deck.el.error = null
  deck.loadToken++
  map.paint(null, 0)
  assert.equal(range.disabled, true)
  map.destroy()
})

test("a second finger lifting on another deck cannot release the first deck's seek", t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const doc = new EventTarget()
  const {map, range, deck, seeks, wave} = fixture(doc)
  const pointer = (target, type, pointerId) => target.dispatchEvent(Object.assign(new Event(type), {pointerId}))
  map.paint(wave, 5)
  pointer(range, "pointerdown", 1)
  range.value = "43"
  map.paint(wave, 6)
  assert.equal(range.value, "43")
  pointer(doc, "pointerup", 2)
  t.mock.timers.tick(1)
  map.paint(wave, 7)
  assert.equal(range.value, "43")
  deck.loadToken++
  map.paint(null, 0)
  range.value = "46"
  pointer(doc, "pointerup", 1)
  range.dispatchEvent(new Event("change"))
  assert.deepEqual(seeks, [])
  pointer(range, "pointerdown", 3)
  pointer(doc, "pointerup", 3)
  t.mock.timers.tick(1)
  map.paint(wave, 8)
  assert.equal(range.value, "8")
  map.destroy()
})
