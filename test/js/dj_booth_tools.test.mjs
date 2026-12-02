import assert from "node:assert/strict"
import test from "node:test"
import {markPlanned} from "../../assets/js/dj/booth_tools.js"

function chip(type) {
  const attributes = new Map()
  return {
    dataset: {djFire: type},
    setAttribute: (name, value) => attributes.set(name, value),
    removeAttribute: name => attributes.delete(name),
    getAttribute: name => attributes.get(name) ?? null
  }
}

test("only the armed hint's transition chip carries the T key", () => {
  const chips = ["cut", "fade", "crossfade"].map(chip)
  markPlanned(chips, "crossfade")
  assert.deepEqual(chips.map(c => c.dataset.planned), ["false", "false", "true"])
  assert.equal(chips[2].getAttribute("aria-keyshortcuts"), "T")
  assert.equal(chips[0].getAttribute("aria-keyshortcuts"), null)
})

test("a new plan moves the key, and no plan clears it", () => {
  const chips = ["cut", "fade"].map(chip)
  markPlanned(chips, "fade")
  markPlanned(chips, "cut")
  assert.deepEqual(chips.map(c => c.dataset.planned), ["true", "false"])
  assert.equal(chips[1].getAttribute("aria-keyshortcuts"), null)
  markPlanned(chips, undefined)
  assert.deepEqual(chips.map(c => c.dataset.planned), ["false", "false"])
  assert.equal(chips[0].getAttribute("aria-keyshortcuts"), null)
})
