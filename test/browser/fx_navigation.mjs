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
    const lastControl = await sheet.locator("[data-profile-desk] footer").boundingBox()
    const panel = await sheet.boundingBox()
    assert.ok(panel.y + panel.height - lastControl.y - lastControl.height <= 3,
      width + ": profile controls use the bottom edge of the available sheet")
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
    await selected.press("End")
    await sheet.locator("[data-catalog-pedal=eco]").press("Enter")
    const pedal = sheet.locator("[data-pedal=eco]")
    assert.ok(await pedal.locator("[data-pedal-name]").evaluate(el => el === document.activeElement))
    const bars = pedal.locator("[data-amount]")
    assert.ok(await bars.evaluateAll(nodes => nodes.every(el => el.offsetWidth >= 24 && el.offsetHeight >= 24)))
    await tabs.first().press("Enter")
    await page.keyboard.press("Escape")
    assert.ok(await opener.evaluate(el => el === document.activeElement))
  }
  await page.setViewportSize({width: 390, height: 900})
  await opener.press("Enter")
  assert.ok((await sheet.boundingBox()).height <= 520, "a phone keeps part of the booth in view")
  await page.keyboard.press("End")
  const catalog = sheet.getByRole("tabpanel", {name: "Catálogo"})
  const mix = () => page.evaluate(() => window.__djEngine.snapshot().xfadePos)
  const before = await mix()
  await catalog.press(before < 1 ? "ArrowRight" : "ArrowLeft")
  assert.equal(await mix(), before, "horizontal navigation in the catalog leaves the crossfader alone")
  await page.keyboard.press("Escape")
  await page.setViewportSize(viewport)
}
