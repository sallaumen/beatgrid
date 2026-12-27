// The mouse holds the platter of the record on air, behind the closed fader, while the one the
// room hears runs out. Letting go has to be heard, with no hand on the fader. Hardware output muted.
import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {boothState, watchDecks, watchPage} from "./diagnostics.mjs"
import {muteSpeakers} from "./mute_speakers.mjs"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_SET: set, BEATGRID_LAST_TRACK: last, BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && set && last, "Start through the SQL sandbox in booth_set_loop.exs")

const browser = await webkit.launch()
let page, diagnose = () => ""
try {
  for (const [width, height] of [[1440, 900], [1280, 720], [375, 812]]) {
    page = await browser.newPage({viewport: {width, height}})
    await page.addInitScript(muteSpeakers)
    diagnose = watchPage(page)
    await page.goto(new URL(`/discotecagem?set=${set}`, base).href, {waitUntil: "domcontentloaded"})
    await page.locator("[data-phx-main].phx-connected").waitFor()
    await page.waitForFunction(() => window.__djEngine)
    await watchDecks(page)
    // What reaches the master, measured there: the mute comes after it.
    const hears = deck => page.waitForFunction(id => window.__djEngine.programDeck() === id &&
      window.__djEngine.levels().master > 0.01, deck, {timeout: 5_000, polling: 50})

    await page.getByRole("button", {name: "Tocar set do início"}).click()
    await page.waitForFunction(id => window.__djEngine.decks.b.trackId === id, last)
    // A slow machine must not let AUTO reach the end of a twelve second record first.
    const rewind = () => page.evaluate(() => window.__djEngine.decks.a.seek(1))
    await rewind()
    await page.locator("#dj-play-b").click()
    await page.waitForFunction(() => window.__djEngine.decks.b.positionMs() > 300)
    await hears("a")

    const platter = page.locator("#dj-jog-b")
    await platter.scrollIntoViewIfNeeded()
    const box = await platter.boundingBox()
    const at = [box.x + box.width / 2, box.y + box.height / 2]
    await rewind()
    await page.mouse.move(...at)
    await page.mouse.down()
    await page.mouse.move(at[0] - 12, at[1], {steps: 4})
    await page.evaluate(() => window.__djEngine.decks.a.seek(11.5))
    await page.waitForFunction(() => !window.__djEngine.decks.a.audible(), null, {timeout: 5_000})
    await page.waitForTimeout(400)
    assert.equal(await page.locator("#dj-xfader").inputValue(), "0", "the fader waits for the hand")
    if (shots) await page.screenshot({path: `${shots}/platter-held-${width}.png`})
    await page.mouse.up()
    await page.waitForTimeout(700)
    if (shots) await page.screenshot({path: `${shots}/platter-released-${width}.png`})
    await hears("b")
    assert.equal(await page.locator("#dj-xfader").inputValue(), "100")
    await page.close()
  }
  console.log("booth platter: the record under the hand is heard when it lets go, at three screen sizes")
} catch (error) {
  console.error(diagnose(), page && await boothState(page))
  throw error
} finally {
  await browser.close()
}
