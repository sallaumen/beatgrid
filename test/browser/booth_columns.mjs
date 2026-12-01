// The booth at the DJ's two real screens: a 14" MacBook browser (1512×860) and the
// 3440 ultrawide (3440×1300). Both decks loaded; nothing plays.
import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {loadFromLibrary, watchPage} from "./diagnostics.mjs"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_TRACK: track, BEATGRID_FIXTURE_OTHER: other,
  BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && track && other, "Start through the SQL sandbox in booth_columns.exs")
const browser = await webkit.launch()
let diagnose = () => ""

try {
  const page = await browser.newPage({viewport: {width: 1512, height: 860}})
  diagnose = watchPage(page)
  const fonts = ["https://fonts.googleapis.com", "https://fonts.gstatic.com"]
  await page.route(/^https?:/, route => {
    const origin = new URL(route.request().url()).origin
    return origin === new URL(base).origin || fonts.includes(origin) ? route.continue() : route.abort()
  })
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.goto(new URL("/discotecagem", base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  for (const [id, deck] of [[track, "a"], [other, "b"]]) {
    await loadFromLibrary(page, id, deck)
    await page.waitForFunction(d => document.querySelector(`#dj-media-status-${d}`).dataset.state === "ready", deck)
  }
  await page.evaluate(() => document.fonts.ready)

  for (const [name, width, height] of [["mbp14", 1512, 860], ["ultrawide", 3440, 1300]]) {
    await page.setViewportSize({width, height})
    await page.waitForTimeout(300)
    // Nothing of the booth scrolls sideways, and the page itself does not scroll at the MacBook.
    const overflow = await page.evaluate(() => ({x: document.documentElement.scrollWidth - innerWidth,
      y: document.documentElement.scrollHeight - innerHeight}))
    assert.ok(overflow.x <= 0, `no horizontal scroll at ${name} (${overflow.x}px)`)
    if (shots) await page.screenshot({path: `${shots}/booth-columns-${name}.png`})
    // Each deck stands over its own pads; the mixer over the Passagem.
    const box = id => page.locator(id).boundingBox()
    for (const [top, bottom] of [["#dj-deck-a", "#dj-padbank-a"], ["#dj-mixer", "#dj-tools"], ["#dj-deck-b", "#dj-padbank-b"]]) {
      const [upper, lower] = [await box(top), await box(bottom)]
      assert.ok(Math.abs(upper.x - lower.x) < 24 && lower.y > upper.y + upper.height - 1,
        `${bottom} stands under ${top} at ${name}`)
    }
    // The FX labels are whole in the pads.
    const clipped = await page.$$eval(".booth-pads button", buttons =>
      buttons.filter(b => b.offsetParent && b.scrollWidth > b.clientWidth + 1).map(b => b.id))
    assert.deepEqual(clipped, [], `no clipped pad at ${name}`)
    // The crates: behind Faixas on the notebook, beside the bank on the wide screen.
    const library = page.locator("#dj-lib-query")
    if (name === "mbp14") {
      assert.equal(await library.isVisible(), false, "Mesa keeps the crates out of the instrument bay")
      await page.locator("#dj-source-focus").click()
      await library.waitFor()
      if (shots) await page.screenshot({path: `${shots}/booth-columns-${name}-faixas.png`})
      await page.locator("#dj-mix-focus").click()
    } else {
      assert.equal(await library.isVisible(), true, "The wide screen keeps the library open beside the bank")
    }
  }

  assert.deepEqual(errors, [])
  console.log("booth columns: decks over their pads, mixer over the Passagem, crates behind Faixas on the notebook and open on the ultrawide")
} catch (error) {
  console.error(diagnose())
  throw error
} finally {
  await browser.close()
}
