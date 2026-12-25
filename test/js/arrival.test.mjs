import assert from "node:assert/strict"
import test from "node:test"
import {arrivalKey} from "../../assets/js/arrival.js"

test("request shortcuts belong to the visible card, never the editor, modal or a repeat", () => {
  const event = {key: "c", target: {tagName: "BODY"}}
  assert.equal(arrivalKey(event, true, false), "next")
  for (const mod of ["ctrlKey", "altKey", "metaKey", "shiftKey", "repeat", "isComposing", "defaultPrevented"]) {
    assert.equal(arrivalKey({...event, [mod]: true}, true, false), null)
  }
  for (const tagName of ["INPUT", "TEXTAREA", "SELECT"]) {
    assert.equal(arrivalKey({...event, target: {tagName}}, true, false), null)
  }
  assert.equal(arrivalKey(event, false, false), null)
  assert.equal(arrivalKey(event, true, true), null)
  assert.equal(arrivalKey({...event, key: "t"}, true, false), null)
  assert.equal(arrivalKey({...event, key: "L"}, true, false), "set")
  assert.equal(arrivalKey({...event, key: "f"}, true, false), "listen")
})
