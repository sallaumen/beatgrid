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

test("the confirmed handoff stays independent from the next planned key and clears on cancellation", async () => {
  const {mountHandoff} = await import("../../assets/js/dj/booth_tools.js")
  const [fade, cut] = ["fade", "cut"].map(chip)
  fade.textContent = "Fade"
  cut.textContent = "Corte"
  const label = {textContent: "Crossfader"}
  const caption = {textContent: "Direção"}
  const handoff = mountHandoff([fade, cut], label, caption)
  handoff.start({type: "fade", deck: "b"})
  markPlanned([fade, cut], "cut")
  assert.equal(fade.dataset.live, "true")
  assert.equal(cut.dataset.planned, "true")
  assert.equal(label.textContent, "Fade A → B")
  assert.equal(caption.textContent, "Ao clicar")
  handoff.start({type: "cut", deck: "a"})
  assert.equal(fade.dataset.live, undefined)
  assert.equal(cut.dataset.live, "true")
  assert.equal(label.textContent, "Corte B → A")
  handoff.clear()
  assert.equal(cut.dataset.live, undefined)
  assert.equal(label.textContent, "Crossfader")
  assert.equal(caption.textContent, "Direção")
  assert.equal(handoff.active, false)
})
