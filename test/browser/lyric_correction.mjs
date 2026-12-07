// Correct the second chorus by keyboard and follow its words on a playing deck.
import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {loadFromLibrary} from "./diagnostics.mjs"
import {muteSpeakers} from "./mute_speakers.mjs"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_TRACK: track,
  BEATGRID_FIXTURE_CONTROL: control, BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && track && control, "Start through the SQL sandbox in lyric_correction.exs")
const browser = await webkit.launch()
const heard = "Costura a garoa de cobre"
const corrected = "Costura a coroa de cobre"

try {
  const page = await browser.newPage({viewport: {width: 1280, height: 800}, reducedMotion: "reduce"})
  await page.addInitScript(muteSpeakers)
  page.setDefaultTimeout(10000)
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  const shot = name => shots && page.locator("#track-vocal-review").screenshot({path: `${shots}/${name}.png`})
  const showLines = async () => {
    await page.locator("[data-phx-main].phx-connected").waitFor()
    // The sheet opens on the preparation bench; the transcript is its second tab.
    await page.getByRole("tab", {name: /^Letra/}).press("Enter")
    await page.locator("#track-tabpanel-lyrics:not([hidden]) #track-vocal-lines").waitFor()
  }
  const openTrack = async id => {
    await page.goto(new URL(`/track/${id}`, base).href)
    await showLines()
  }
  const expectFocus = id => page.waitForFunction(id => document.activeElement?.id === id, id)
  const px = selector => page.locator(selector).evaluate(el => getComputedStyle(el).fontSize)
  const first = page.locator("#track-vocal-line-4000")
  const row = page.locator("#track-vocal-line-9000")
  const expectChorus = async secondLabel => {
    assert.equal(await first.getByRole("button", {name: /^Corrigir/}).getAttribute("aria-label"),
      `Corrigir a frase em 0:04,000: ${heard}`)
    assert.equal(await row.getByRole("button", {name: /^Corrigir/}).getAttribute("aria-label"),
      `Corrigir a frase em 0:09,000: ${secondLabel}`)
  }

  await openTrack(control)
  await row.getByRole("button", {name: `Corrigir a frase em 0:09,000: ${heard}`, exact: true}).waitFor()
  await openTrack(track)
  await expectChorus(heard)
  const input = row.getByRole("textbox", {name: "Frase cantada em 0:09,000"})
  await shot("correction-list")
  await row.getByRole("button", {name: /^Corrigir/}).press("Enter")
  await expectFocus("track-vocal-edit-label-9000")
  assert.equal(await input.inputValue(), heard)
  assert.equal(await px("#track-vocal-edit-label-9000"), "11px")
  assert.equal(await row.getByRole("button", {name: /^Marcar como voz/}).count(), 0, "No half-edited words can be confirmed")
  await shot("correction-editing")

  // A refused phrase stays in the editor with its reason.
  await input.fill("   ")
  await page.keyboard.press("Enter")
  await row.getByRole("alert").filter({hasText: "A frase não pode ficar vazia."}).waitFor()
  assert.equal(await input.inputValue(), "   ", "The refused words stay in the field")
  assert.equal(await input.getAttribute("aria-invalid"), "true")
  await shot("correction-error")

  await page.keyboard.type(corrected)
  await page.keyboard.press("Enter")
  await page.locator("#track-vocal-review [role=status]", {hasText: "Frase corrigida."}).waitFor()
  await expectFocus("track-vocal-edit-open-9000")
  await expectChorus(corrected)
  assert.equal(await px("#track-vocal-line-9000 span[title^=Corrigida]"), "10px")
  assert.equal(await page.getByText("editado", {exact: true}).count(), 1, "Only the second occurrence is marked")
  await shot("correction-saved")

  await page.reload()
  await showLines()
  await expectChorus(corrected)

  await page.goto(new URL("/discotecagem", base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await loadFromLibrary(page, control, "a")
  await loadFromLibrary(page, track, "b")
  const openDeckLyrics = async (deck, id) => {
    await page.locator(`#dj-deck-${deck} .booth-deck-track a[href="/track/${id}"]`).waitFor()
    const lyrics = page.locator(`#dj-lyrics-${deck}`)
    await lyrics.locator("summary").press("Enter")
    return lyrics
  }
  const controlLyrics = await openDeckLyrics("a", control)
  await controlLyrics.getByRole("button", {name: `0:09 ${heard}`, exact: true}).waitFor()
  await controlLyrics.locator("summary").press("Enter")
  const lyrics = await openDeckLyrics("b", track)
  await lyrics.getByRole("button", {name: `0:09 ${corrected}`, exact: true}).waitFor()
  if (shots) await page.locator("#dj-deck-b").screenshot({path: `${shots}/correction-booth.png`})
  await page.locator('#dj-media-status-b[data-state="ready"]').waitFor()
  await lyrics.getByRole("button", {name: `0:04 ${heard}`, exact: true}).press("Enter")
  await lyrics.locator('[data-lyric-ms="4000"][aria-current=true]').waitFor()

  assert.ok(await page.evaluate(() => [...document.querySelectorAll("audio")].every(audio => audio.paused)),
    "Loading a track and cueing a lyric leave both decks stopped")

  // The record map follows the audible platter even when a decoded buffer owns playback.
  // Read its position and the visible lyric together on the frames straddling 9 s.
  await page.locator("#dj-play-b").press("Enter")
  await page.locator("#dj-lyrics-b:not([open])").waitFor()
  await lyrics.locator("summary").press("Enter")
  const frames = await page.evaluateHandle(() => ({}))
  const crossing = await page.waitForFunction(frames => {
    const seconds = document.querySelector("#dj-strip-b input").valueAsNumber
    const row = document.querySelector("#dj-lyrics-b[open] [aria-current=true]")
    const frame = {seconds, ms: row?.dataset.lyricMs, words: row?.innerText.trim().replace(/\s+/g, " ")}
    if (seconds < 9) {
      frames.before = frame
      return false
    }
    return {before: frames.before, after: frame}
  }, frames, {timeout: 20000})
  const {before, after} = await crossing.jsonValue()
  assert.ok(before?.seconds >= 8 && after.seconds < 10, "Observed the playing deck on both sides of 9 s")
  assert.deepEqual([before.ms, before.words], ["4000", `0:04 ${heard}`])
  assert.deepEqual([after.ms, after.words], ["9000", `0:09 ${corrected}`])
  console.log("Deck B before and after the second chorus:", before, after)
  await page.locator("#dj-play-b").press("Enter")

  // Discard a different draft on the first occurrence, including at phone width.
  await openTrack(track)
  await page.setViewportSize({width: 390, height: 800})
  await first.getByRole("button", {name: /^Corrigir/}).press("Enter")
  await expectFocus("track-vocal-edit-label-4000")
  const draft = first.getByRole("textbox")
  assert.equal(await draft.inputValue(), heard)
  await page.keyboard.type("rascunho")
  assert.match(await draft.inputValue(), /rascunho/)
  const fits = await page.evaluate(() => {
    const panel = document.querySelector("#track-vocal-review").getBoundingClientRect()
    return [...document.querySelectorAll("#track-vocal-edit-4000 > *")]
      .every(el => { const box = el.getBoundingClientRect(); return box.width === 0 || (box.left >= panel.left - 1 && box.right <= panel.right + 1) })
  })
  assert.ok(fits, "The editor wraps inside a narrow panel")
  await shot("correction-editing-390")
  await page.keyboard.press("Escape")
  await expectFocus("track-vocal-edit-open-4000")
  await expectChorus(corrected)
  await openTrack(control)
  await row.getByRole("button", {name: `Corrigir a frase em 0:09,000: ${heard}`, exact: true}).waitFor()
  assert.deepEqual(errors, [])
  console.log("WebKit verified reload, playback, control track and keyboard focus after save and cancel")
} finally {
  await browser.close()
}
