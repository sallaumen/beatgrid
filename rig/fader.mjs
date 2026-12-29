// The DJ fires Fade on the buttons and takes it back with X before the next record starts: where its level slider stands.
import {createRequire} from "node:module"
const playwright = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE)
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_SET: set, BROWSER: name} = process.env
const browser = await playwright[name].launch()
try {
  const page = await (await browser.newContext({viewport: {width: 1280, height: 720}})).newPage()
  page.setDefaultTimeout(45_000)
  await page.goto(`${base}/discotecagem?set=${set}`)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await page.waitForFunction(() => window.__djEngine)
  await page.getByRole("button", {name: "Tocar set do início"}).click()
  await page.waitForFunction(() => window.__djEngine.programDeck() === "a" && window.__djEngine.decks.a.positionMs() > 4000 && window.__djEngine.decks.b.trackId)
  const read = () => page.evaluate(() => { const b = window.__djEngine.decks.b; return {slider: document.querySelector("#dj-level-b").value, control: b.controls.level, sound: +b.gain.gain.value.toFixed(2), plays: b.audible(), room: window.__djEngine.programDeck()} })
  await page.evaluate(() => { window.__djEngine.setAuto(false); const s = document.querySelector("#dj-level-b"); s.value = 40; s.dispatchEvent(new Event("input", {bubbles: true})) })
  await page.waitForTimeout(300)
  for (const type of ["fade", "echo", "cut"]) {
    console.log("FADER", type, "before", JSON.stringify(await read()))
    console.log("FADER", type, "fired then X", JSON.stringify(await page.evaluate(type => {
      const button = document.querySelector(`#dj-transitions [data-dj-fire="${type}"]`)
      button.click()
      const pending = window.__djEngine.snapshot().transitioning, slider = document.querySelector("#dj-level-b").value
      document.body.dispatchEvent(new KeyboardEvent("keydown", {key: "x", bubbles: true, cancelable: true}))
      return {button: !!button, pending: !!pending, slider}
    }, type)))
    await page.waitForTimeout(800)
    console.log("FADER", type, "after", JSON.stringify(await read()))
    await page.screenshot({path: `${process.env.OUT}/${type}.png`}).catch(() => {})
  }
  await page.evaluate(() => { const s = document.querySelector("#dj-level-b"); s.value = 40; s.dispatchEvent(new Event("input", {bubbles: true})) })
  await page.evaluate(() => { document.querySelector('#dj-transitions [data-dj-fire="fade"]').click(); document.body.dispatchEvent(new KeyboardEvent("keydown", {key: "x", bubbles: true, cancelable: true})) })
  await page.waitForTimeout(500)
  await page.evaluate(() => document.querySelector("#dj-play-b").click())
  await page.waitForTimeout(1200)
  console.log("FADER PLAY afterwards", JSON.stringify(await read()))
} catch (e) { console.log("FADER BROKE", String(e).slice(0, 300)) } finally { await browser.close() }
