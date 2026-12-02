// A blend over two sung stretches warns in the set editor and on the booth's armed
// next card, without moving Play. No audio: media playback never starts here.
import assert from "node:assert/strict"
import {createRequire} from "node:module"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_SET: set, BEATGRID_FIXTURE_CLASH: clash,
  BEATGRID_FIXTURE_UNKNOWN: unknown, BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && set, "Start through the SQL sandbox in voice_clash.exs")
const browser = await webkit.launch()

const sameColor = (page, selector, token) => page.evaluate(([selector, token]) => {
  const probe = document.body.appendChild(document.createElement("i"))
  probe.style.color = getComputedStyle(document.documentElement).getPropertyValue(token).trim()
  const same = getComputedStyle(document.querySelector(selector)).color === getComputedStyle(probe).color
  probe.remove()
  return same
}, [selector, token])

try {
  const page = await browser.newPage({viewport: {width: 1440, height: 900}})
  // The server arms the next record when the set starts; the browser never plays it.
  await page.addInitScript(() => {
    HTMLMediaElement.prototype.play = () => new Promise(() => {})
    for (const Context of [window.AudioContext, window.webkitAudioContext]) {
      if (Context) Context.prototype.resume = () => Promise.resolve()
    }
  })
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  const errors = []
  page.on("pageerror", error => errors.push(error.message))

  // Set editor: the reading sits on the transition, the lines open on demand.
  await page.goto(new URL("/set/" + set, base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  const warning = page.locator(`#set-voices-${clash}`)
  const summary = warning.locator("summary")
  assert.equal((await summary.innerText()).trim(), "vozes se cruzam 0:04")
  assert.ok(await sameColor(page, `#set-voices-${clash} summary`, "--color-amber"), "amber means attention")
  assert.match(await summary.evaluate(el => getComputedStyle(el).fontFamily), /mono/i, "a measurement is mono")
  assert.equal(await warning.locator("li").isVisible(), false)
  await summary.focus()
  await page.keyboard.press("Enter")
  assert.match(await warning.locator("li").innerText(), /0:22\s*«Adeus, meu bem, até outro dia»\s*sobre\s*0:00\s*«Cheguei agora no salão»/)
  assert.equal((await page.locator(`#set-voices-${unknown}`).innerText()).trim(), "vozes sem letra")
  assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true)
  if (shots) await page.locator(`#set-track-${clash}`).screenshot({path: `${shots}/editor-clash-open.png`})
  if (shots) await page.screenshot({path: `${shots}/editor-page.png`})

  // Booth: the armed card says it beside the countdown and Play stays where it was.
  await page.getByRole("link", {name: "Abrir na discotecagem"}).click()
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await page.waitForFunction(() => window.__djEngine)
  await page.evaluate(() => window.__djEngine.setMasterLevel(0))
  const box = async id => page.locator(id).boundingBox()
  const before = {play: await box("#dj-play-b"), cross: await box("#dj-xfader")}
  await page.getByRole("button", {name: "Tocar set do início"}).click()
  const glance = page.locator("#dj-next-card summary #dj-next-voices-glance")
  await glance.waitFor()
  assert.match(await glance.innerText(), /vozes\s+0:04/)
  assert.ok(await sameColor(page, "#dj-next-voices-glance", "--color-amber"))
  assert.equal((await page.locator("#dj-next-kind").innerText()).trim(), "XFADE", "the planned transition reads on the card")
  if (shots) await page.locator("#dj-next-card > summary").screenshot({path: `${shots}/booth-next-card.png`})
  // T fires the planned crossfade, so its chip in the Passagem carries the key.
  await page.waitForFunction(() => document.querySelector("[data-dj-fire=crossfade]").dataset.planned === "true")
  assert.deepEqual(await page.$$eval("[data-dj-fire][aria-keyshortcuts=T]", chips => chips.map(c => c.dataset.djFire)), ["crossfade"])
  assert.equal(await page.locator("[data-dj-fire=crossfade]").evaluate(el => getComputedStyle(el, "::after").content), '"T"')
  if (shots) await page.locator("#dj-transitions").screenshot({path: `${shots}/booth-planned-chip.png`})
  assert.deepEqual({play: await box("#dj-play-b"), cross: await box("#dj-xfader")}, before, "Play and the crossfader did not move")
  assert.equal(await page.evaluate(() => [...document.querySelectorAll("audio")].every(a => a.paused)), true, "nothing played")
  if (shots) await page.locator(".dj-mix-strip").screenshot({path: `${shots}/booth-next-glance.png`})

  await page.locator("#dj-next-card > summary").click()
  assert.match(await page.locator("#dj-next-voices li").innerText(), /«Cheguei agora no salão»/)
  assert.deepEqual({play: await box("#dj-play-b"), cross: await box("#dj-xfader")}, before)
  if (shots) await page.locator(".dj-mix-strip").screenshot({path: `${shots}/booth-next-open.png`})
  if (shots) await page.screenshot({path: `${shots}/booth-page.png`})

  assert.deepEqual(errors, [])
  console.log("voice clash: warned on the set transition and on the armed next card, Play in place, no audio")
} finally {
  await browser.close()
}
