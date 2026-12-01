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
  // A Mesa: loading a sung track or opening its lyrics never moves the transport.
  const playY = async () => (await page.locator("#dj-play-b").boundingBox()).y
  const emptyY = await playY()
  await page.locator(`#dj-library-track-${track} button[phx-value-deck=b]`).click()

  const lyrics = page.locator("#dj-lyrics-b")
  await lyrics.waitFor()
  await page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")
  assert.equal(await playY(), emptyY, "Loading a sung track keeps Play in place")
  await lyrics.locator("summary").click()
  assert.equal(await lyrics.locator("button[data-lyric-ms]").count(), 3)
  assert.equal(await playY(), emptyY, "Opening the lyrics keeps Play in place")

  const map = page.locator("#dj-marks-b > div")
  assert.ok(await map.count() >= 3, "Each sung span leaves a bar on the whole-track map")

  await lyrics.getByRole("button", {name: /Olha pro céu/}).click()
  await page.waitForFunction(() => {
    const range = document.querySelector("#dj-strip-b input[type=range]")
    return Math.abs(Number(range.value) - 9) < 0.3
  })
  assert.equal(await page.evaluate(() => document.querySelector("#dj-audio-b").paused), true)
  // The list marks the line under the needle once the deck is cued there.
  await page.waitForFunction(() =>
    document.querySelector("#dj-lyrics-b [aria-current=true]")?.textContent.includes("Olha pro céu"))
  const sheet = await page.locator("#dj-lyrics-b .booth-lyrics-sheet").boundingBox()
  const deck = await page.locator("#dj-deck-b").boundingBox()
  assert.ok(sheet.width > deck.width * 0.8, "The list spans the deck instead of squeezing into the meta row")

  // Keyboard focus inside the scrolling list keeps its ring inside the row.
  // (WebKit's plain Tab skips buttons, like Safari; Option-Tab reaches them.)
  await lyrics.locator("summary").focus()
  await page.keyboard.press("Alt+Tab")
  assert.equal(await page.evaluate(() => document.activeElement.dataset.lyricMs), "4000")
  assert.equal(await page.evaluate(() => getComputedStyle(document.activeElement).outlineOffset), "-2px")

  // On a narrow deck the toggle stays inside the meta row instead of wrapping out of sight.
  for (const width of [1440, 1024, 800]) {
    await page.setViewportSize({width, height: 900})
    const meta = await page.locator("#dj-deck-b .booth-deck-meta").boundingBox()
    const toggle = await lyrics.locator("summary").boundingBox()
    assert.ok(toggle.y >= meta.y - 1 && toggle.y + toggle.height <= meta.y + meta.height + 1,
      `The lyrics toggle stays in the meta row at ${width}px`)
  }
  await page.setViewportSize({width: 1440, height: 900})

  if (shots) {
    await page.locator("#dj-waves").screenshot({path: `${shots}/booth-lyrics-waves.png`})
    await page.locator("#dj-deck-b").screenshot({path: `${shots}/booth-lyrics-deck.png`})
  }
  assert.deepEqual(errors, [])
  console.log("booth lyrics: list, map ticks and stopped-deck cue verified")
} finally {
  await browser.close()
}
