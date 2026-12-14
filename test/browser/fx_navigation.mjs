import assert from "node:assert/strict"

// Keep the hit targets under the DJ's fingers as panels of different lengths swap.
export async function checkFxNavigation(page) {
  const viewport = page.viewportSize()
  const opener = page.locator("#dj-fxsheet-toggle")
  const sheet = page.locator("#dj-fxsheet")
  const tabs = sheet.getByRole("tab")
  const selected = sheet.getByRole("tab", {selected: true})
  for (const [width, height] of [[1024, 576], [1280, 800], [1512, 860], [3440, 1300]]) {
    await page.setViewportSize({width, height})
    assert.match(await opener.innerText(), /Perfis e efeitos/)
    await page.emulateMedia({reducedMotion: width === 1024 ? "reduce" : "no-preference"})
    await opener.press("Enter")
    const title = await sheet.getByRole("heading", {name: "Efeitos automáticos"}).boundingBox()
    assert.equal(await sheet.locator("[data-profile-active]").innerText(),
      await opener.locator("[data-profile-label]").innerText())
    const start = await tabs.first().boundingBox()
    assert.ok(start.x - title.x - title.width <= 16, width + ": views beside Auto")
    assert.ok(start.height >= 32, width + ": full-height keys")
    for (const [key, label] of [["ArrowRight", "Efeitos"], ["End", "Catálogo"], ["Home", "Perfis"]]) {
      await page.keyboard.press(key)
      assert.equal(await selected.innerText(), label)
      assert.ok(await selected.evaluate(el => el === document.activeElement))
      if (width === 1024) {
        assert.equal(await sheet.getByRole("tablist").evaluate(el => el.getAnimations({subtree: true}).length), 0)
      }
      assert.deepEqual(await tabs.first().boundingBox(), start, width + ": stationary views")
    }
    await page.keyboard.press("Escape")
    assert.ok(await opener.evaluate(el => el === document.activeElement))
  }
  await page.setViewportSize(viewport)
}
