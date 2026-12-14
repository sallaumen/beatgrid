import assert from "node:assert/strict"

export async function checkKnobDrag(page) {
  const filter = page.locator("#dj-filter-a")
  await filter.press("0")
  const input = await filter.elementHandle()
  const value = () => input.evaluate(el => Number(el.value))
  const contact = await input.evaluateHandle(el => {
    const first = {}
    el.addEventListener("pointerdown", e => { first.id = e.pointerId }, {once: true})
    return first
  })
  // WebKit can still dispatch mouse events in the previous viewport after a resize.
  // Let Playwright verify the hit target before starting a real drag.
  await filter.hover()
  const box = await filter.boundingBox()
  const x = box.x + box.width / 2, y = box.y + box.height / 2
  await page.mouse.down()
  const pointerId = await contact.evaluate(first => first.id)
  assert.ok(Number.isInteger(pointerId), "the initial press reached the filter")
  await filter.dispatchEvent("pointerup", {pointerId: pointerId + 1})
  await page.mouse.move(x, y - 15)
  const beforeCancel = await value()
  assert.ok(beforeCancel > 0, "lifting another contact leaves the dragged filter responsive beyond the dial")
  assert.equal(await page.evaluate(() => window.__djEngine.deckMix("a").filter), beforeCancel / 100)
  await filter.dispatchEvent("pointercancel", {pointerId})
  await page.mouse.move(x, y - 25)
  const afterCancel = await value()
  await page.mouse.up()

  // Leave by keyboard so the pointer stays down through LiveView navigation.
  await page.mouse.move(x, y)
  await page.mouse.down()
  await page.mouse.move(x, y + 10)
  const beforeLeaving = await value()
  assert.ok(beforeLeaving < afterCancel, "a new drag still takes the filter")
  await page.locator("#app-navigation a[href='/']").press("Enter")
  await page.waitForFunction(() => window.__djEngine === null && location.pathname === "/")
  assert.equal(await input.evaluate(el => el.isConnected), false)
  await page.mouse.move(x, y + 30)
  const afterLeaving = await value()
  await page.mouse.up()
  await input.dispose()
  await contact.dispose()

  assert.deepEqual({afterCancel, afterLeaving}, {afterCancel: beforeCancel, afterLeaving: beforeLeaving},
    "moving a cancelled or unmounted filter never changes it again")
}
