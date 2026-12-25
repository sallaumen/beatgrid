// Browser-only listening reference. Never unmute the fixture or start the app.
import assert from "node:assert/strict"
import {createHash} from "node:crypto"
import {readFile} from "node:fs/promises"
import {createRequire} from "node:module"

const {webkit} = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || "playwright")
const recording = Buffer.alloc(44 + 16000, 128)
recording.write("RIFF")
recording.writeUInt32LE(recording.length - 8, 4)
recording.write("WAVEfmt ", 8)
for (const [i, n] of [[16, 16], [24, 8000], [28, 8000], [40, 16000]]) recording.writeUInt32LE(n, i)
for (const i of [20, 22, 32, 34]) recording.writeUInt16LE(i === 34 ? 8 : 1, i)
recording.write("data", 36)
recording[8044] = 240

const browser = await webkit.launch()
let context
try {
  context = await browser.newContext()
  const page = await context.newPage()
  const errors = [], requests = []
  page.setDefaultTimeout(5000)
  page.on("pageerror", error => errors.push(error.message))
  page.on("request", r => { if (/^https?:/.test(r.url())) requests.push(r.url()) })
  await page.goto(new URL("../../tools/escuta.html", import.meta.url).href)
  await page.locator("audio").evaluate(el => { el.muted = true })
  const source = page.locator("#source"), save = page.locator("#save")
  const file = {name: "Ação e pausa.wav", mimeType: "audio/wav", buffer: recording}
  assert.ok(await save.isDisabled())
  await source.setInputFiles({...file, buffer: Buffer.from("invalid")})
  await page.getByRole("alert").waitFor()
  assert.ok(await save.isDisabled())
  await source.setInputFiles(file)
  await page.locator("#intro:enabled").waitFor()
  assert.equal(await page.locator("audio").evaluate(el => el.paused), true)
  await source.focus()
  await page.keyboard.press("e")
  assert.equal(await page.locator("#introValue").textContent(), "0:00,000", "mark immediately after choosing a recording")
  // The clock on screen can be a timeupdate behind the media clock.
  await page.locator("audio").evaluate(async el => {
    el.ontimeupdate = null
    el.muted = true
    await el.play()
  })
  await page.waitForFunction(() => document.querySelector("audio").currentTime > .02)
  const nudgeError = await page.locator("audio").evaluate(el => {
    const pause = el.pause.bind(el)
    let stopped
    el.pause = () => { pause(); stopped = Math.round(el.currentTime * 1000) }
    document.querySelector("#back").click()
    delete el.pause
    return Number(document.querySelector("#ms").value) - (stopped - 10)
  })
  assert.equal(nudgeError, 0, "adjust from the paused media clock")
  await page.locator("#ms").focus()
  assert.ok(await page.locator("#ms").evaluate(el => el.matches(":focus-visible")))
  await page.locator("#ms").fill("990")
  await page.locator("#forward").click()
  await page.locator("audio").focus()
  await page.keyboard.press("b")
  assert.equal(await page.locator("#count").textContent(), "1 batida", "mark from the player controls")
  await page.locator("#ms").fill("1500")
  await page.locator("#beat").click()
  await page.locator("#undo").click()
  await page.locator("#bpm").fill("120")
  await page.locator("#key").selectOption("0-0")
  for (const width of [375, 1280]) {
    await page.setViewportSize({width, height: 812})
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth), width)
    const back = await page.locator("#back").boundingBox(), forward = await page.locator("#forward").boundingBox()
    assert.equal(back.y, forward.y, "both fine adjustments stay on one line")
    if (process.env.BEATGRID_SHOT_DIR) {
      await page.screenshot({path: `${process.env.BEATGRID_SHOT_DIR}/listening-${width}.png`, fullPage: true})
    }
  }
  const pending = page.waitForEvent("download")
  await save.click()
  const download = await pending
  assert.equal(download.suggestedFilename(), "marcacoes.json")
  const sheet = JSON.parse(await readFile(await download.path(), "utf8"))
  assert.deepEqual(sheet, {
    version: 1, sha256: createHash("sha256").update(recording).digest("hex"),
    duration_ms: 2000, beats_ms: [1000], intro_ms: 0, key: 0, mode: 0, bpm: 120,
  })
  assert.deepEqual(requests, [])
  assert.deepEqual(errors, [])
} finally {
  try { await context?.close() } finally { await browser.close() }
}
