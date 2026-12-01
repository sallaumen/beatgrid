import assert from "node:assert/strict"
import test from "node:test"
import {dropOrdinal} from "../../assets/js/dj/queue_edit.js"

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
