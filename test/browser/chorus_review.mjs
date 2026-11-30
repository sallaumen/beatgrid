import assert from "node:assert/strict"
import {createRequire} from "node:module"
const require = createRequire(import.meta.url)
const {chromium} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {QA_URL: url, BEATGRID_OLD_CUE_MS: old, BEATGRID_HEARD_MS: heard} = process.env
const browser = await chromium.launch()
try {
  const page = await browser.newPage({viewport: {width: 1280, height: 720}})
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(url).origin ? route.continue() : route.abort())
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.goto(url)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  if (!(await page.locator("#track-markers").isVisible())) {
    await page.locator('[href="#track-markers"],[data-track-panel-target="track-markers"],button[aria-controls="track-markers"]').first().press("Enter")
  }
  await page.locator("#chorus-review summary").click()
  const candidate = await page.locator(`#chorus-candidate option[data-ms="${old}"]`).getAttribute("value")
  await page.locator("#chorus-candidate").selectOption(candidate)
  await page.getByRole("button", {name: "Ouvir 4 s antes"}).click()
  await page.waitForFunction(ms => {
    const audio = document.getElementById("player-audio")
    const since = audio.currentTime - Math.max(0, ms / 1000 - 4)
    return !audio.paused && since >= 0 && since < 2
  }, Number(old))
  const input = page.locator("#chorus-position")
  await page.locator("#player-audio").evaluate(async (a, ms) => {
    a.pause()
    if (Math.abs(a.currentTime - ms / 1000) < 0.0001) return
    const seeked = new Promise(resolve => a.addEventListener("seeked", resolve, {once: true}))
    a.currentTime = ms / 1000
    await seeked
  }, Number(heard))
  await page.getByRole("button", {name: "Posição do player"}).click()
  const text = await input.inputValue()
  await page.getByRole("button", {name: "Confirmar refrão"}).click()
  await page.locator("#chorus-review [role=status]").filter({hasText: "Refrão confirmado"}).waitFor()
  await page.reload()
  await page.locator("[data-phx-main].phx-connected").waitFor()
  if (!(await page.locator("#track-markers").isVisible())) {
    await page.locator('[href="#track-markers"],[data-track-panel-target="track-markers"],button[aria-controls="track-markers"]').first().press("Enter")
  }
  await page.locator("#chorus-review summary").click()
  assert.ok(await page.locator("#chorus-candidate option").allTextContents().then(xs => xs.some(s => s.includes(text))))
  const markerLabel = page.locator("#track-markers form[phx-submit=rename_marker] input[name=label]")
  assert.deepEqual((await markerLabel.evaluateAll(xs => xs.map(x => x.value))).sort(), ["Entrada da sanfona", "Início do refrão"])
  const chorusLabel = page.locator('#track-markers input[name=label][value="Início do refrão"]')
  await chorusLabel.fill("Volta do refrão")
  await chorusLabel.press("Enter")
  await page.locator("#chorus-candidate option").filter({hasText: "Volta do refrão"}).waitFor({state: "attached"})
  assert.deepEqual(errors, [])
  console.log("Track fixture: opened previous CUE with pre-roll, captured", text, "and persisted reviewed chorus.")
} finally { await browser.close() }
