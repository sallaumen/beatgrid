import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {muteSpeakers} from "./mute_speakers.mjs"
const {webkit} = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || "playwright")
const [, , base, set, first, last] = process.argv
const shots = process.env.BEATGRID_SHOT_DIR
const browser = await webkit.launch()
try {
  const page = await browser.newPage()
  const issues = []
  page.on("pageerror", error => issues.push(error.message))
  await page.addInitScript(muteSpeakers)
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  const visit = async path => {
    await page.goto(new URL(path, base).href)
    await page.locator("[data-phx-main].phx-connected").waitFor()
  }
  const sizes = [[1280,800], [1440,900], [1920,1080]]
  const inspect = async (name, selector) => {
    for (const [width, height] of sizes) {
      await page.setViewportSize({width, height})
      const element = page.locator(selector)
      await element.scrollIntoViewIfNeeded()
      assert.ok(await element.isVisible())
      const metrics = await element.evaluate(el => ({
        fits: el.scrollWidth <= el.clientWidth + 1 && document.documentElement.scrollWidth <= innerWidth,
        size: getComputedStyle(el).fontSize
      }))
      console.log(name, width, metrics)
      assert.ok(metrics.fits)
      if (shots) await page.screenshot({path: shots + "/" + name + "-" + width + ".png"})
    }
  }
  await visit("/track/" + last + "#track-markers")
  await page.locator("#opening-original").focus()
  await page.keyboard.press("Tab")
  assert.ok(await page.locator("#opening-listen").evaluate(el =>
    el === document.activeElement && getComputedStyle(el).outlineStyle !== "none"))
  await inspect("ficha", "#opening-review")
  await page.locator("#opening-accept").click()
  await page.locator("#opening-reset").waitFor()
  await visit("/track/" + last + "#track-markers")
  await page.locator("#opening-reset").click()
  await page.locator("#opening-accept").waitFor()
  assert.deepEqual(issues, [])
} finally {
  await browser.close()
}
