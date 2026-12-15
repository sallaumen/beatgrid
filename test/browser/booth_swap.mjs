// Trocar in a real booth: deck A plays the opener, the flawed Próxima is armed on B, and
// the DJ swaps it for another recording from the row. Deck B must hold the new file, and
// the handoff must play it with its media clock running. Hardware output muted.
import assert from "node:assert/strict"
import {muteSpeakers} from "./mute_speakers.mjs"
import {createRequire} from "node:module"
import {watchPage} from "./diagnostics.mjs"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {
  BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_SET: set, BEATGRID_FIRST_TRACK: first,
  BEATGRID_LAST_TRACK: last, BEATGRID_MISSING_TRACK: missing,
  BEATGRID_FLAWED_TRACK: flawed, BEATGRID_OTHER_TRACK: other, BEATGRID_SHOT_DIR: shots,
} = process.env
assert.ok(base && set && first && flawed && other && last && missing, "Start through the SQL sandbox in booth_swap.exs")
const browser = await webkit.launch()
let diagnose = () => ""

// The deck holding `trackId` plays it with its clock past `fromS`: returns the deck and time.
const playing = (page, trackId, fromS = 0, timeout = 30_000) => page.waitForFunction(([id, from]) => {
  const snap = window.__djEngine.snapshot()
  const deck = ["a", "b"].find(d => snap[d].trackId === id)
  const el = deck && document.querySelector(`#dj-audio-${deck}`)
  return el && !el.paused && el.currentTime > from ? {deck, at: el.currentTime} : null
}, [trackId, fromS], {timeout, polling: 100}).then(handle => handle.jsonValue())

// Deck B holds `trackId`, stopped: the armed Próxima.
const armed = (page, trackId) => page.waitForFunction(id =>
  window.__djEngine.snapshot().b.trackId === id && document.querySelector("#dj-audio-b").paused,
  trackId, {timeout: 20_000, polling: 100})

try {
  const page = await browser.newPage({viewport: {width: 3440, height: 1300}})
  await page.addInitScript(muteSpeakers)
  diagnose = watchPage(page)
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.goto(new URL(`/discotecagem?set=${set}`, base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await page.waitForFunction(() => window.__djEngine)

  // The DJ's own mark reads on the row before anything plays.
  const row = id => page.locator(`#dj-queue-track-${id}`)
  await row(flawed).locator("[data-problem=defective]").waitFor()
  assert.match(await page.locator("#dj-queue-next-alert").textContent(), /com alerta/)

  // A defect mark still allows auditioning. A missing file cannot displace that cued deck.
  await row(flawed).locator("button[phx-value-deck=b]").click()
  await armed(page, flawed)
  await page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")
  await page.evaluate(() => window.__djEngine.cueTo("b", 4000))
  await page.locator("#dj-el-b").filter({hasText: "0:04"}).waitFor({timeout: 5000})
  assert.ok(await row(missing).locator("button[phx-value-deck=b]").isDisabled())
  await row(last).locator("button[phx-value-deck=b]").press("ArrowDown")
  assert.ok(await row(missing).locator(".dj-source-identity a").evaluate(el => el === document.activeElement))
  assert.ok(await row(missing).locator("[data-swap]").isEnabled())
  await page.evaluate(id => {
    const booth = Object.values(liveSocket.main.viewHooks).find(hook => hook.loadCursor)
    booth.railTab = "fila"
    booth.cursorTrackId = id
    booth.loadCursor("b")
  }, missing)
  await page.getByText("Arquivo ausente. O deck B não foi alterado.").waitFor()
  assert.equal(await page.evaluate(() => window.__djEngine.snapshot().b.trackId), flawed)
  assert.ok(await page.locator("#dj-audio-b").evaluate(el => el.paused))
  assert.equal(await page.evaluate(() => window.__djEngine.decks.b.platterTime()), 4)
  if (shots) {
    await page.screenshot({path: `${shots}/booth-blocked-load.png`, animations: "disabled"})
  }

  await page.getByRole("button", {name: "Tocar set do início"}).click()
  assert.equal((await playing(page, first)).deck, "a")
  await armed(page, flawed)

  // On air: no Trocar. The armed Próxima: Trocar opens the library on its title.
  assert.equal(await row(first).locator("[data-swap]").count(), 0, "the record on air keeps its seat")
  await row(flawed).locator("[data-swap]").click()
  await page.locator("#dj-swap").waitFor()
  assert.match(await page.locator("#dj-swap").textContent(), /Trocando nº\s*2/)
  assert.equal(await page.locator("#dj-lib-query").inputValue(), "Roendo Unha")
  if (shots) await page.screenshot({path: `${shots}/booth-swap-open.png`})

  // Hold the replacement file until the DJ has actually tried to mix it.
  let release
  const pending = new Promise(resolve => { release = resolve })
  await page.route(new RegExp(`/audio/${other}(?:[?]|$)`), async route => {
    await pending
    await route.continue()
  })
  await page.locator(`#dj-library-track-${other} button[phx-click=queue_replace]`).click()
  await page.locator(`#dj-queue-track-${other}[data-position="2"]`).waitFor()
  assert.match(await page.locator("#dj-queue-announce").textContent(),
    /Roendo Unha \(Luiz Gonzaga\) entrou no nº 2/)
  assert.equal(await row(flawed).count(), 0)
  assert.equal(await page.locator("#dj-swap").count(), 0)

  // Deck A never stopped; deck B now holds the other recording's file.
  await armed(page, other)
  assert.match(await page.locator("#dj-audio-b").evaluate(el => decodeURI(el.currentSrc || el.src)),
    new RegExp(`/audio/${other}`), "deck B holds the new recording's file")
  try {
    await page.locator('[data-dj-fire="crossfade"]').click({timeout: 5000})
    const notice = page.locator('#dj-toast[data-show="true"]')
    await notice.waitFor({timeout: 1800})
    assert.match(await notice.textContent(), /deck ainda está carregando/i)
    assert.equal(await page.evaluate(() => window.__djEngine.snapshot().transitioning), false)
    if (shots) await page.screenshot({path: `${shots}/replacement-loading.png`})
  } finally {
    release()
  }
  await page.waitForFunction(() => window.__djEngine.snapshot().hintReady)
  const before = await playing(page, first)
  const after = await playing(page, first, before.at + 0.3, 10_000)
  assert.ok(after.at > before.at, `deck A kept playing through the swap (${before.at} → ${after.at} s)`)
  if (shots) await page.screenshot({path: `${shots}/booth-swap-done.png`})

  // The handoff plays the new recording on B, clock running; it can now take the defect mark.
  await page.evaluate(() => window.__djEngine.decks.a.seek(10))
  const next = await playing(page, other)
  assert.equal(next.deck, "b")
  const later = await playing(page, other, next.at + 0.5, 10_000)
  assert.ok(later.at > next.at, `the media clock runs (${next.at} → ${later.at} s)`)

  const mark = row(other).locator("[data-defect]")
  await mark.click()
  await row(other).locator("[data-problem=defective]").waitFor()
  assert.equal(await mark.getAttribute("aria-pressed"), "true")
  assert.ok((await playing(page, other, later.at)).at > later.at, "marking a defect leaves the deck playing")

  // Swap back with both decks idle. A second Enter should locate that
  // recording in the queue, never activate a deck load.
  await page.reload()
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await row(other).locator("[data-swap]").press("Enter")
  const result = page.locator(`#dj-library-track-${flawed}`)
  await result.locator("[phx-click=queue_replace]").press("Enter")
  const locate = result.locator(`[aria-controls="dj-queue-track-${flawed}"]`)
  assert.ok(await locate.evaluate(el => el === document.activeElement), "focus on replacement locator")
  await page.keyboard.press("Enter")
  await row(flawed).locator(".dj-source-identity a:focus").waitFor()
  assert.equal(await page.locator("#dj-audio-a").evaluate(el => el.currentSrc), "")

  assert.deepEqual(errors, [])
  console.log("booth swap: the armed Próxima was swapped, deck B holds the new file and played it")
} catch (error) {
  console.error(diagnose())
  throw error
} finally {
  await browser.close()
}
