// The DJ rewrites a misheard line on the track page by keyboard and the booth shows it. Nothing plays.
import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {loadFromLibrary} from "./diagnostics.mjs"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_TRACK: track, BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && track, "Start through the SQL sandbox in lyric_correction.exs")
const browser = await webkit.launch()

try {
  const page = await browser.newPage({viewport: {width: 1280, height: 800}})
  page.setDefaultTimeout(10000)
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  const shot = name => shots && page.locator("#track-vocal-review").screenshot({path: `${shots}/${name}.png`})
  const openList = async () => {
    await page.goto(new URL(`/track/${track}`, base).href)
    await page.locator("[data-phx-main].phx-connected").waitFor()
    await page.locator('#track-sections-nav a[href="#track-markers"]').press("Enter")
    await page.locator("#track-vocal-lines > summary").click()
  }
  const focused = () => page.evaluate(() => document.activeElement?.id)
  const px = selector => page.locator(selector).evaluate(el => getComputedStyle(el).fontSize)

  await openList()
  const row = page.locator("#track-vocal-line-9000")
  const edit = row.getByRole("button", {name: "Corrigir a frase em 0:09,000: Lua no salão"})
  const input = row.getByRole("textbox", {name: "Frase cantada em 0:09,000"})
  await shot("correction-list")

  // Enter on the pencil puts the caret in the words; Escape gives them back untouched.
  await edit.focus()
  await page.keyboard.press("Enter")
  await input.waitFor()
  await page.waitForFunction(() => document.activeElement?.id === "track-vocal-edit-label-9000")
  assert.equal(await input.inputValue(), "Lua no salão")
  assert.equal(await px("#track-vocal-edit-label-9000"), "11px")
  assert.equal(await row.getByRole("button", {name: /^Confirmar/}).count(), 0, "No half-edited words can be confirmed")
  await shot("correction-editing")
  await page.keyboard.press("Escape")
  await input.waitFor({state: "detached"})
  await page.waitForFunction(() => document.activeElement?.id === "track-vocal-edit-open-9000")
  assert.match(await row.innerText(), /Lua no salão/)

  // A refused phrase stays in the editor with its reason.
  await page.keyboard.press("Enter")
  await input.fill("   ")
  await page.keyboard.press("Enter")
  await row.getByRole("alert").filter({hasText: "A frase não pode ficar vazia."}).waitFor()
  assert.equal(await input.inputValue(), "   ", "The refused words stay in the field")
  assert.equal(await input.getAttribute("aria-invalid"), "true")
  await shot("correction-error")

  // Enter saves: the row says the new words, wears the mark and takes the focus back.
  await input.fill("Luz no salão")
  await page.keyboard.press("Enter")
  await input.waitFor({state: "detached"})
  await row.getByText("editado").waitFor()
  await page.locator("#track-vocal-review [role=status]", {hasText: "Frase corrigida."}).waitFor()
  await page.waitForFunction(() => document.activeElement?.id === "track-vocal-edit-open-9000")
  assert.equal(await focused(), "track-vocal-edit-open-9000")
  assert.equal(await px("#track-vocal-line-9000 span[title^=Corrigida]"), "10px")
  assert.equal(await page.getByText("editado").count(), 1, "Only the corrected line is marked")
  await shot("correction-saved")

  // What was stored, not the last assign.
  await openList()
  await row.getByRole("button", {name: "Corrigir a frase em 0:09,000: Luz no salão"}).waitFor()

  // A phone-width column keeps the editor inside the panel.
  await page.setViewportSize({width: 390, height: 800})
  await row.getByRole("button", {name: /^Corrigir/}).click()
  await input.waitFor()
  const fits = await page.evaluate(() => {
    const panel = document.querySelector("#track-vocal-review").getBoundingClientRect()
    return [...document.querySelectorAll("#track-vocal-edit-9000 > *")]
      .every(el => { const box = el.getBoundingClientRect(); return box.width === 0 || (box.left >= panel.left - 1 && box.right <= panel.right + 1) })
  })
  assert.ok(fits, "The editor wraps inside a narrow panel")
  await shot("correction-editing-390")
  await page.keyboard.press("Escape")
  await page.setViewportSize({width: 1280, height: 800})

  // The booth reads the same stored lines: the deck's list says the DJ's words.
  await page.goto(new URL("/discotecagem", base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await loadFromLibrary(page, track, "b")
  const lyrics = page.locator("#dj-lyrics-b")
  await lyrics.waitFor()
  await lyrics.locator("summary").click()
  await lyrics.getByRole("button", {name: /Luz no salão/}).waitFor()
  assert.equal(await lyrics.getByText("Lua no salão").count(), 0)
  if (shots) await page.locator("#dj-deck-b").screenshot({path: `${shots}/correction-booth.png`})
  assert.equal(await page.evaluate(() => [...document.querySelectorAll("audio")].every(a => a.paused)), true)

  assert.deepEqual(errors, [])
  console.log("webkit keyboard edit, cancel, refusal, save, reload, narrow column and booth passed")
} finally {
  await browser.close()
}
