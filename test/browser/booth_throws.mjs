// One-click effects on a playing deck: refused while stopped, armed on the next sung
// line, sounding, then back to rest; a second press cancels. The master stays at zero.
import assert from "node:assert/strict"
import {createRequire} from "node:module"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_TRACK: track, BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && track, "Start through the SQL sandbox in booth_throws.exs")
const browser = await webkit.launch()

try {
  const page = await browser.newPage({viewport: {width: 1440, height: 900}})
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.goto(new URL("/discotecagem", base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await page.locator(`#dj-library-track-${track} button[phx-value-deck=b]`).click()
  await page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")

  const eco = page.locator("#dj-throw-b-eco"), radio = page.locator("#dj-throw-b-radio")
  const state = locator => locator.getAttribute("data-state")
  const until = (id, value) => page.waitForFunction(([id, value]) =>
    document.getElementById(id).dataset.state === value, [id, value], {timeout: 15_000})

  await eco.click()
  assert.equal(await state(eco), "refused", "A stopped deck refuses to arm")

  await page.evaluate(() => window.__djEngine.setMasterLevel(0))
  await page.locator("#dj-play-b").click()
  await page.waitForFunction(() => !document.querySelector("#dj-audio-b").paused)

  await eco.focus()
  await page.keyboard.press("Space")
  assert.equal(await state(eco), "armed", "The keyboard arms it on the next sung line")
  assert.equal(await eco.getAttribute("aria-pressed"), "true")
  const wait = await eco.evaluate(el => parseInt(el.style.getPropertyValue("--throw-wait")))
  assert.ok(wait > 4_000 && wait < 7_500, `waits for the end of "Vem dançar comigo" (${wait} ms)`)
  if (shots) await page.locator("#dj-deck-b").screenshot({path: `${shots}/booth-throws-armed.png`})
  await until("dj-throw-b-eco", "on")
  if (shots) await page.locator("#dj-deck-b").screenshot({path: `${shots}/booth-throws-on.png`})
  await until("dj-throw-b-eco", "off")

  await radio.click()
  await until("dj-throw-b-radio", "on")
  await radio.click()
  assert.equal(await state(radio), "off", "A second press cancels and opens the filter")
  await page.waitForFunction(() => window.__djEngine.decks.b.hpf.frequency.value < 100)

  assert.deepEqual(errors, [])
  console.log("booth throws: refused, armed by keyboard, sounding, released and cancelled")
} finally {
  await browser.close()
}
