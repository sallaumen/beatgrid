import assert from "node:assert/strict"

// The sheet stays open over a playing record: a shortcut pressed from one of its controls
// still reaches the booth, and the booth is left as it was found.
async function checkBoothKeys(page, sheet) {
  assert.ok(await sheet.getByRole("tab", {selected: true}).evaluate(el => el === document.activeElement))
  const auto = await page.locator("#dj-console").getAttribute("data-auto")
  for (const value of [String(auto !== "true"), auto]) {
    await page.keyboard.press("a")
    await page.waitForFunction(v => document.querySelector("#dj-console").dataset.auto === v, value)
  }
  const pad = () => document.querySelector("[data-throw=eco]:not([data-state=off])")?.dataset.state
  await page.keyboard.press("e")
  const state = await (await page.waitForFunction(pad)).jsonValue()
  // A stopped deck refuses and clears by itself; an armed or sounding pad is taken back.
  if (state !== "refused") await page.keyboard.press("e")
  await page.waitForFunction(() => !document.querySelector("[data-throw=eco]:not([data-state=off])"))
  assert.ok(await sheet.getByRole("tab", {selected: true}).evaluate(el => el === document.activeElement),
    "the shortcuts leave focus in the sheet")
}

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
    if (width === 1512) await checkBoothKeys(page, sheet)
    const title = await sheet.getByRole("heading", {name: "Efeitos automáticos"}).boundingBox()
    assert.equal(await sheet.locator("[data-profile-active]").innerText(),
      await opener.locator("[data-profile-label]").innerText())
    const start = await tabs.first().boundingBox()
    const lastControl = await sheet.locator("[data-profile-desk] footer").boundingBox()
    const panel = await sheet.boundingBox()
    if (width >= 1280) {
      for (const deck of ["a", "b"]) {
        const play = await page.locator("#dj-play-" + deck).boundingBox()
        assert.ok(play.y + play.height <= panel.y, width + ": transport remains available on deck " + deck)
        // A 1280×800 booth has under 10rem below the pads: there the sheet keeps its least usable height.
        if (width < 1512) continue
        const pads = await page.locator(`#dj-padbank-${deck} :is(.booth-pad-grid, .booth-pad-fx)`).locator("visible=true").first().boundingBox()
        const beside = pads.x + pads.width <= panel.x
        assert.ok(beside || pads.y + pads.height <= panel.y, width + ": the pads remain in hand on deck " + deck)
        assert.equal(beside, width === 3440, width + ": the sheet moves beside the decks only where the crates stand there")
      }
    }
    if (width >= 1440) {
      const workspace = await page.locator("#dj-console").boundingBox()
      assert.ok(panel.width <= 1217)
      if (width === 3440) assert.ok(Math.abs(panel.x + panel.width - workspace.x - workspace.width) < 2)
      else assert.ok(Math.abs(panel.x + panel.width / 2 - workspace.x - workspace.width / 2) < 2)
    }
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
  await page.setViewportSize({width: 1024, height: 576})
  await page.emulateMedia({reducedMotion: "reduce"})
  await sheet.locator("[data-catalog-pedal=acento]").press("Enter")
  const pedal = sheet.locator("[data-pedal=acento]")
  const name = pedal.locator("[data-pedal-name]")
  const detail = sheet.getByRole("dialog")
  const one = detail.getByRole("button", {name: "1", exact: true})
  await page.keyboard.press("Enter")
  assert.equal(await detail.evaluate(el => getComputedStyle(el).animationName), "none")
  for (const [width, height] of [[1024, 576], [320, 568], [390, 900]]) {
    await page.setViewportSize({width, height})
    const box = await detail.boundingBox()
    assert.ok(box.x >= 4 && box.y >= 4 && box.x + box.width <= width - 4 &&
      box.y + box.height <= height - 4, width + ": the pedal detail and focus ring stay on screen")
    assert.ok(await detail.evaluate(el => el.scrollWidth <= el.clientWidth), width + ": no clipped detail text")
  }
  for (const label of ["Voltar ao pedal", "0", "1"]) {
    await page.keyboard.press("Tab")
    assert.equal(await page.evaluate(() => document.activeElement.textContent), label)
  }
  await page.keyboard.press("Enter")
  assert.ok(await one.evaluate(el => el === document.activeElement), "setting the ceiling keeps keyboard focus")
  await page.keyboard.press("Escape")
  assert.ok(await name.evaluate(el => el === document.activeElement && el.getAttribute("aria-expanded") === "false"))

  const power = pedal.getByRole("switch")
  await power.press("Enter")
  await name.press("Enter")
  assert.equal(await one.getAttribute("aria-pressed"), "true", "the saved ceiling is still selected while off")
  await detail.getByRole("button", {name: "3", exact: true}).press("Enter")
  await detail.getByRole("button", {name: "Voltar ao pedal"}).press("Enter")
  assert.equal(await power.getAttribute("aria-checked"), "false")
  assert.ok(await name.evaluate(el => el === document.activeElement))
  await power.press("Enter")
  assert.equal(await pedal.locator("[data-pedal-cap]").textContent(), "≤3")
  await sheet.locator("[data-sheet-clear]").press("Enter")
  assert.ok(await sheet.getByRole("tab", {selected: true}).evaluate(el => el === document.activeElement))
  await page.keyboard.press("Escape")
  assert.ok(await opener.evaluate(el => el === document.activeElement))
  await page.emulateMedia({reducedMotion: "no-preference"})
  await page.setViewportSize(viewport)
}
