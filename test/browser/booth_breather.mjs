// A breather boundary in a real set: the last sung line gets Eco voz by itself, the song
// still plays to its real end, and the next one comes in after the silence. Hardware output muted.
import assert from "node:assert/strict"
import {autoOn} from "./fx_auto.mjs"
import {muteSpeakers} from "./mute_speakers.mjs"
import {createRequire} from "node:module"
import {watchPage} from "./diagnostics.mjs"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_SET: set, BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && set, "Start through the SQL sandbox in booth_breather.exs")
const browser = await webkit.launch()
let diagnose = () => ""

try {
  const page = await browser.newPage({viewport: {width: 1440, height: 900}})
  await page.addInitScript(muteSpeakers)
  // Keep the regular score empty through the last line. Otherwise a
  // regular Salão can legitimately take the place of the breather's Eco.
  await page.addInitScript(() => localStorage.setItem("beatgrid:fx-auto-settings",
    JSON.stringify({on: false, level: "baixa", mix: {introBeats: 48}})))
  diagnose = watchPage(page)
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.goto(new URL("/set/" + set, base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await page.getByRole("link", {name: "Abrir na cabine"}).click()
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await page.waitForFunction(() => window.__djEngine)

  await page.getByRole("button", {name: "Tocar set do início"}).click()
  await page.waitForFunction(() => document.querySelector("#dj-audio-a").currentTime > 0)
  await page.waitForFunction(() => window.__djEngine.snapshot().breatherNext === true, null, {timeout: 10_000})

  const echo = page.locator("#dj-throw-a-eco")
  // The tail can finish while Playwright is between assertions. Keep the deck time
  // at the pad's actual "on" transition, even if the runner reads it after "off".
  const landing = await echo.evaluateHandle(button => {
    const observed = {positionMs: null}
    const observer = new MutationObserver(() => {
      if (button.dataset.state !== "on") return
      observed.positionMs = window.__djEngine.decks.a.positionMs()
      observer.disconnect()
    })
    observer.observe(button, {attributes: true, attributeFilter: ["data-state"]})
    return observed
  })

  // A looping set reloads the freed deck with the opener within milliseconds of the
  // handoff, so the outgoing record's end is kept at its own "ended" event.
  const outgoingEnd = await page.evaluateHandle(() => {
    const observed = {at: null, nextWaiting: null}
    const {a, b} = window.__djEngine.decks
    a.el.addEventListener("ended", () => Object.assign(observed, {at: a.el.currentTime, nextWaiting: b.el.paused}), {once: true})
    return observed
  })

  const state = () => echo.getAttribute("data-state")
  const chip = page.locator('#dj-pauta-a .booth-pauta-chip[data-id^="fim@"]')
  // Cross the arming and capture windows with Auto off, then replay
  // the same passage with Auto on. The transition is enabled both times.
  assert.equal(await page.locator("#dj-fxauto").getAttribute("aria-pressed"), "false")
  await page.evaluate(() => window.__djEngine.decks.a.seek(14.5))
  await page.waitForFunction(() => window.__djEngine.decks.a.positionMs() >= 20_500)
  assert.equal(await chip.count(), 0)
  assert.equal(await state(), "off")
  assert.equal(await landing.evaluate(observed => observed.positionMs), null)
  await page.evaluate(() => window.__djEngine.decks.a.seek(9))
  await autoOn(page)
  // At 120 BPM the 20 s return enters the 16-beat lane at 12 s.
  await page.waitForFunction(() => window.__djEngine.decks.a.positionMs() >= 12_000)
  await chip.waitFor({timeout: 2_000})
  assert.deepEqual([await chip.getAttribute("data-state"), await chip.getAttribute("data-hand"), await state()], ["next", "false", "off"])
  assert.match(await chip.getAttribute("aria-label"), /^Eco voz em “Até a próxima”, em \d+ tempos/)
  const needle = await page.locator("#dj-pauta-a").evaluate(el => el.getBoundingClientRect().left +
    el.getBoundingClientRect().width * parseFloat(el.style.getPropertyValue("--needle")) / 100)
  assert.ok((await chip.boundingBox()).x > needle, "the chip is ahead of the needle")
  if (shots) await page.locator("#dj-padbank-a").screenshot({path: `${shots}/booth-breather-finale-ahead.png`})
  await page.waitForFunction(() => document.getElementById("dj-throw-a-eco").dataset.state === "armed", null, {timeout: 20_000})
  assert.equal(await echo.getAttribute("data-origin"), "auto", "the breather armed it, not a hand")
  assert.equal(await page.locator("#dj-fxfeed-a").innerText(), "Respiro armou Eco voz · “Até a próxima” · a voz do fim")
  assert.equal(await chip.getAttribute("data-state"), "armed")
  if (shots) await page.locator("#dj-padbank-a").screenshot({path: `${shots}/booth-breather-finale-armed.png`})
  const landed = await page.waitForFunction(observed => observed.positionMs, landing, {timeout: 20_000})
  const thrownAt = await landed.jsonValue()
  // A long throw: the outro holds a whole bar, so the echo opens on the line's last bar of words
  // (from 18 s, the voice stops at 20 s) and reports "on" just ahead of it.
  assert.ok(thrownAt > 16_900 && thrownAt < 18_400, `thrown on the last bar of the last sung line (${thrownAt} ms)`)
  // Capturing the last bar is silent. The score lights at the return.
  await page.waitForFunction(() => document.querySelector('#dj-pauta-a [data-id^="fim@"]')?.dataset.state === "on")
  assert.ok(await page.evaluate(() => window.__djEngine.decks.a.positionMs() >= 19_900))
  await page.waitForFunction(() => document.getElementById("dj-throw-a-eco").dataset.state === "off", null, {timeout: 20_000})

  // The song is not cut: B only starts after A reached its real end and the silence.
  const {at, nextWaiting} = await (await page.waitForFunction(observed => observed.at !== null && observed, outgoingEnd, {timeout: 30_000})).jsonValue()
  assert.ok(at >= 29.5 && nextWaiting, `the outgoing song played to its end (${at} s) before the next one started`)
  await page.waitForFunction(() => {
    const b = document.querySelector("#dj-audio-b")
    return b.currentTime > 0 && !b.paused
  }, null, {timeout: 30_000})

  assert.deepEqual(errors, [])
  console.log("booth breather: last sung line echoed by itself, song played to the end, next after the silence")
} catch (error) {
  console.error(diagnose())
  throw error
} finally {
  await browser.close()
}
