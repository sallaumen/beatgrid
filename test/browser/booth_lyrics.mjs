// A stopped deck shows its stored lyrics and a clicked line cues it, without playing audio.
import assert from "node:assert/strict"
import {createRequire} from "node:module"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_TRACK: track, BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && track, "Start through the SQL sandbox in booth_lyrics.exs")
const browser = await webkit.launch()

try {
  const page = await browser.newPage({viewport: {width: 1440, height: 900}, reducedMotion: "reduce"})
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.goto(new URL("/discotecagem", base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await page.locator(`#dj-library-track-${track} button[phx-value-deck=b]`).click()

  const lyrics = page.locator("#dj-lyrics-b")
  await lyrics.waitFor()
  await page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")
  await lyrics.locator("summary").click()
  assert.equal(await lyrics.locator("button[data-lyric-ms]").count(), 3)

  const map = page.locator("#dj-marks-b > div")
  assert.ok(await map.count() >= 3, "Each sung line leaves a tick on the whole-track map")

  await lyrics.getByRole("button", {name: /Olha pro céu/}).click()
  await page.waitForFunction(() => {
    const range = document.querySelector("#dj-strip-b input[type=range]")
    return Math.abs(Number(range.value) - 9) < 0.3
  })
  assert.equal(await page.evaluate(() => document.querySelector("#dj-audio-b").paused), true)

  if (shots) {
    await page.locator("#dj-waves").screenshot({path: `${shots}/booth-lyrics-waves.png`})
    await page.locator("#dj-deck-b").screenshot({path: `${shots}/booth-lyrics-deck.png`})
  }
  assert.deepEqual(errors, [])
  console.log("booth lyrics: list, map ticks and stopped-deck cue verified")
} finally {
  await browser.close()
}
