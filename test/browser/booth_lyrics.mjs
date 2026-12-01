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
  // Where the voice is: first entry to the last sung instant, as mono data beside Duração.
  const voice = page.locator("#dj-voice-b")
  assert.match((await voice.innerText()).replace(/\s+/g, " "), /^Voz 0:04–0:24$/)
  assert.match(await voice.locator("span").evaluate(el => getComputedStyle(el).fontFamily), /Mono/)

  // , and . walk the stopped deck through its sung lines with the list closed.
  const needle = () => page.evaluate(() => Number(document.querySelector("#dj-strip-b input[type=range]").value))
  const lands = async seconds => {
    await page.waitForFunction(s =>
      Math.abs(Number(document.querySelector("#dj-strip-b input[type=range]").value) - s) < 0.3, seconds)
  }
  await page.keyboard.press(".")
  await lands(4)
  await page.keyboard.press(".")
  await lands(9)
  await page.keyboard.press(",")
  await lands(4)
  await page.keyboard.press(",")
  await page.waitForFunction(() => document.querySelector("#dj-toast").dataset.show === "true")
  assert.match(await page.locator("#dj-toast").innerText(), /não há linha cantada antes/)
  assert.ok(Math.abs(await needle() - 4) < 0.3, "A refused step leaves the needle alone")
  assert.equal(await page.evaluate(() => document.querySelector("#dj-audio-b").paused), true)
  assert.equal(await playY(), emptyY, "Stepping through the lyrics keeps Play in place")
  assert.match(await page.locator(".dj-tool-shortcuts").innerText(), /Letra/)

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

  // Escape folds the list and returns focus to its toggle; the toggle reopens it.
  await page.keyboard.press("Escape")
  assert.equal(await lyrics.evaluate(el => el.open), false)
  assert.equal(await page.evaluate(() => document.activeElement.tagName), "SUMMARY")
  await page.keyboard.press("Enter")
  assert.equal(await lyrics.evaluate(el => el.open), true)

  // On a narrow deck the toggle stays inside the meta row instead of wrapping out of sight.
  for (const width of [1440, 1024, 800]) {
    await page.setViewportSize({width, height: 900})
    const meta = await page.locator("#dj-deck-b .booth-deck-meta").boundingBox()
    const toggle = await lyrics.locator("summary").boundingBox()
    assert.ok(toggle.y >= meta.y - 1 && toggle.y + toggle.height <= meta.y + meta.height + 1,
      `The lyrics toggle stays in the meta row at ${width}px`)
    const span = await voice.boundingBox()
    const chevron = await lyrics.locator(".booth-lyrics-chevron").boundingBox()
    assert.ok(chevron && chevron.x + chevron.width <= meta.x + meta.width + 1, `The toggle keeps its chevron at ${width}px`)
    assert.ok(span && span.y >= meta.y - 1 && span.y + span.height <= meta.y + meta.height + 1,
      `The voice reading stays in the meta row at ${width}px`)
    if (shots) await page.locator("#dj-deck-b").screenshot({path: `${shots}/booth-lyrics-deck-${width}.png`})
    if (shots && width === 1024) await page.screenshot({path: `${shots}/booth-lyrics-page-1024.png`})
  }
  await page.setViewportSize({width: 1440, height: 900})

  if (process.env.BEATGRID_AUDIT) {
    console.log(JSON.stringify(await page.evaluate(() => {
      const read = sel => [...document.querySelectorAll(sel)].slice(0, 2).map(el => {
        const c = getComputedStyle(el), r = el.getBoundingClientRect()
        return {sel, text: el.textContent.trim().replace(/\s+/g, " ").slice(0, 40), size: c.fontSize, weight: c.fontWeight,
          family: c.fontFamily.split(",")[0], color: c.color, bg: c.backgroundColor, w: Math.round(r.width), h: Math.round(r.height)}
      })
      return ["#dj-deck-b .booth-deck-meta > *", "#dj-voice-b span", "#dj-lyrics-b summary", "#dj-lyrics-b summary span",
        "#dj-lyrics-b .booth-lyrics-sheet", "#dj-lyrics-b .booth-lyrics-sheet p", "#dj-lyrics-b kbd",
        "#dj-lyrics-b button[data-lyric-ms]", "#dj-lyrics-b button[data-lyric-ms] span", "#dj-lyrics-b [aria-current] span",
        ".dj-tool-shortcuts span", ".dj-tool-shortcuts kbd", "#dj-toast"].flatMap(read)
    }), null, 1))
  }
  if (shots) {
    await page.locator("#dj-waves").screenshot({path: `${shots}/booth-lyrics-waves.png`})
    await page.locator("#dj-deck-b").screenshot({path: `${shots}/booth-lyrics-deck.png`})
  }
  assert.deepEqual(errors, [])
  console.log("booth lyrics: list, map ticks and stopped-deck cue verified")
} finally {
  await browser.close()
}
