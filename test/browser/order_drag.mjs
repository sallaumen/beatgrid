// The OS paints the drag image outside the page. Observe the actual node passed
// to it, while leaving the browser in charge of hit testing and drop dispatch.
import assert from "node:assert/strict"

export async function observeDrag(page) {
  await page.evaluate(() => {
    const nativeImage = DataTransfer.prototype.setDragImage
    DataTransfer.prototype.setDragImage = function (node, x, y) {
      window.dragImage = node
      return nativeImage.call(this, node, x, y)
    }
    document.addEventListener("dragstart", event => {
      window.dragText = event.dataTransfer.getData("text/plain")
    })
  })
}

export async function checkDrag(page, title, label, detail) {
  const image = await page.evaluate(() => {
    const node = window.dragImage
    window.dragImage = null
    return node && {text: node.textContent, payload: window.dragText, controls: !!node.querySelector("a, input, select, button")}
  })
  assert.ok(image, "uses a compact preview instead of a link or the full row")
  assert.equal(image.payload, title)
  assert.ok(image.text.includes(title) && image.text.includes(label), image.text)
  if (detail) assert.ok(image.text.includes(detail), image.text)
  assert.equal(image.controls, false)
  await page.locator("[data-drag-source], [data-drop], .order-preview").first().waitFor({state: "detached"})
}
