import assert from "node:assert/strict"
import test from "node:test"
import {dropOrdinal, mountQueueEdit} from "../../assets/js/dj/queue_edit.js"

test("a library record dropped on a row takes its place, or the next one below its middle", () => {
  assert.equal(dropOrdinal({rowPosition: 3, after: false}), 3)
  assert.equal(dropOrdinal({rowPosition: 3, after: true}), 4)
})

test("a queue record moving down lands one place higher, moving up keeps the drop line", () => {
  assert.equal(dropOrdinal({rowPosition: 3, after: true, fromPosition: 1}), 3)
  assert.equal(dropOrdinal({rowPosition: 3, after: false, fromPosition: 1}), 2)
  assert.equal(dropOrdinal({rowPosition: 1, after: false, fromPosition: 4}), 1)
  assert.equal(dropOrdinal({rowPosition: 2, after: true, fromPosition: 3}), 3)
})

for (const key of ["Delete", "Backspace"]) {
  test(`holding ${key} cannot remove the next record when the queue hands it focus`, () => {
    const booth = new EventTarget(), sent = []
    const list = {dataset: {setId: "dance"}}
    booth.querySelector = () => list
    const editor = mountQueueEdit(booth, (event, payload) => sent.push([event, payload.track_id]))
    function press(trackId, repeat) {
      const row = {
        dataset: {trackId, position: "1"}, parentElement: list,
        querySelector: () => ({disabled: false})
      }
      const target = {closest: selector => selector === "[data-dj-entry]" ? row : null}
      const event = Object.assign(new Event("keydown", {cancelable: true}), {key, repeat})
      Object.defineProperty(event, "target", {value: target})
      booth.dispatchEvent(event)
      assert.ok(event.defaultPrevented)
    }
    press("first", false)
    press("second", true)
    assert.deepEqual(sent, [["queue_remove", "first"]])
    press("second", false)
    assert.deepEqual(sent, [["queue_remove", "first"], ["queue_remove", "second"]])
    editor.destroy()
  })
}
