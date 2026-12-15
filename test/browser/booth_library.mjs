import assert from "node:assert/strict"
import {muteSpeakers} from "./mute_speakers.mjs"
import {createRequire} from "node:module"
import {boothState, watchDecks, watchPage} from "./diagnostics.mjs"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {
  BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_SET: set, BEATGRID_FIRST_TRACK: first,
  BEATGRID_SHOT_DIR: shots,
} = process.env
assert.ok(base && set && first, "Start through the SQL sandbox in booth_library.exs")
const browser = await webkit.launch()
let diagnose = () => ""
let state = () => ""

// The deck holding `trackId` plays it with its clock past `fromS`: returns the deck and time.
const playing = (page, trackId, fromS = 0, timeout = 30_000) => page.waitForFunction(([id, from]) => {
  const snap = window.__djEngine.snapshot()
  const deck = ["a", "b"].find(d => snap[d].trackId === id)
  const el = deck && document.querySelector(`#dj-audio-${deck}`)
  return el && !el.paused && el.currentTime > from ? {deck, at: el.currentTime} : null
}, [trackId, fromS], {timeout, polling: 100}).then(handle => handle.jsonValue())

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

  await watchDecks(page)
  state = () => boothState(page)
  page.setDefaultTimeout(5000)
  await page.getByRole("button", {name: "Tocar set do início"}).click()
  const start = await playing(page, first)
  await page.setViewportSize({width: 1280, height: 800})
  await page.locator("#dj-source-focus").click()
  const list = page.locator("#dj-lib-list")
  const rows = list.locator("[data-dj-entry]")
  assert.equal(await rows.count(), 50)
  if (shots) await page.locator(".dj-source-layout").screenshot({path: `${shots}/sources.png`})
  await list.evaluate(el => { el.scrollTop = el.scrollHeight })
  await rows.nth(99).waitFor({state: "attached"})
  assert.equal(await rows.count(), 100)
  const waitRevision = revision => page.locator(`#dj-lib-list[data-revision="${revision}"]`).waitFor()
  const visible = (el, direction) => {
    if (direction) el.scrollTop = direction === "up" ? 0 : el.scrollHeight
    const top = el.getBoundingClientRect().top
    const row = [...el.children].find(x => x.getBoundingClientRect().bottom > top)
    return [row.id, Math.round(row.getBoundingClientRect().top - top)]
  }
  for (const revision of [3, 4, 5, 6]) {
    const anchor = await list.evaluate(visible, revision === 6 ? "up" : "down")
    await waitRevision(revision)
    assert.deepEqual(await list.evaluate(visible), anchor, "paging preserves the visible recording and pixel offset")
    const ids = await rows.evaluateAll(elements => elements.map(e => e.id))
    assert.equal(new Set(ids).size, revision === 5 ? 104 : 150)
  }
  await page.locator("#dj-lib-prev").click()
  await waitRevision(7)
  assert.equal(await rows.count(), 50)
  assert.equal(await list.evaluate(el => el.scrollTop), 0)
  await page.locator("#dj-lib-next").click()
  await waitRevision(8)
  await page.locator("#dj-lib-sort").selectOption("bpm")
  await waitRevision(9)
  assert.ok(await page.locator("#dj-lib-prev").isDisabled())
  await page.locator("#dj-lib-direction").click()
  await waitRevision(10)
  assert.match(await rows.first().locator(".dj-source-bpm").textContent(), /140/)
  const filters = page.locator("#dj-lib-filters")
  await filters.locator("summary").click()
  await filters.locator("[name=bpm_max]").fill("98")
  await waitRevision(11)
  assert.match(await rows.first().locator(".dj-source-bpm").textContent(), /98/)
  assert.ok(await filters.locator("#dj-lib-options").isVisible())
  if (shots) await page.locator(".dj-source-layout").screenshot({path: `${shots}/filters.png`})
  await filters.locator("[name=rating_min]").selectOption("8")
  await waitRevision(12)
  await filters.locator("#dj-lib-reset").click()
  await page.waitForFunction(() => !document.querySelector("#dj-lib-filters b"))
  assert.equal(await filters.locator("[name=bpm_max]").inputValue(), "")
  assert.equal(await filters.locator("[name=rating_min]").inputValue(), "")
  await page.keyboard.press("Escape")
  assert.ok(await filters.locator("#dj-lib-options").isHidden())
  assert.equal(await page.locator("#dj-booth").getAttribute("data-source-focus"), "true")
  await filters.locator("summary").click()
  await filters.locator("[name=bpm_min]").fill("130")
  await filters.locator("summary b").waitFor()
  assert.ok(await filters.locator("#dj-lib-options").isVisible())
  await filters.locator(".dj-lib-filter-actions button").last().click()
  assert.ok(await filters.locator("#dj-lib-options").isHidden())
  // A removal and its reversal must preserve the filter, audio and armed seat.
  const queue = page.locator("#dj-queue-list [data-dj-entry]")
  const last = await queue.last().getAttribute("data-track-id")
  await queue.last().locator('[phx-click="queue_remove"]').click()
  const undo = page.locator("#dj-queue-undo")
  await undo.waitFor()
  assert.equal(await queue.count(), 1)
  assert.ok(await queue.first().locator('[phx-click="queue_remove"]').isDisabled())
  await undo.click()
  await undo.waitFor({state: "hidden"})
  assert.equal(await queue.last().getAttribute("data-track-id"), last)
  await page.waitForFunction(id => window.__djEngine.snapshot().b.trackId === id, last)
  assert.equal(await filters.locator("[name=bpm_min]").inputValue(), "130")
  // Queue edits from a filtered library should leave the same row ready to locate.
  const extra = await rows.first().getAttribute("data-track-id")
  await rows.first().locator("[data-queue-add]").press("Enter")
  const locator = rows.first().locator(`[aria-controls="dj-queue-track-${extra}"]:focus`)
  await locator.waitFor()
  await locator.press("Enter")
  const seat = page.locator(`#dj-queue-track-${extra}`)
  await seat.locator(".dj-source-identity a:focus").waitFor()
  await page.keyboard.press("Delete")
  await seat.waitFor({state: "detached"})
  assert.equal(await filters.locator("[name=bpm_min]").inputValue(), "130")
  assert.equal(await rows.first().getAttribute("data-track-id"), extra)
  assert.equal(await page.evaluate(() => window.__djEngine.snapshot().b.trackId), last)
  for (const [width, height] of [[1024, 768], [1512, 860], [3440, 1300], [390, 844]]) {
    await page.setViewportSize({width, height})
    await page.locator("#dj-lib-query").fill("Chuva")
    await page.locator('#dj-lib-list[data-query="Chuva"]').waitFor()
    const header = page.locator(".dj-source-library-header")
    assert.ok(await header.evaluate(el => el.scrollWidth <= el.clientWidth), `controls fit at ${width}`)
    if (shots) await header.screenshot({path: `${shots}/header-${width}.png`})
  }
  assert.equal((await playing(page, first, start.at)).deck, "a")
  await page.emulateMedia({reducedMotion: "reduce"})
  await page.setViewportSize({width: 1920, height: 1080})
  const key = page.locator('[data-dj-fire="crossfade"]')
  await key.click()
  await page.waitForFunction(() => window.__djEngine.snapshot().xfadePos > .57)
  assert.ok(await page.evaluate(() => window.__djEngine.snapshot().transitioning))
  assert.equal(await key.getAttribute("data-live"), "true")
  assert.match(await page.locator('[for="dj-xfader"]').textContent(), /Xfade A → B/)
  assert.match(await page.locator("#dj-tdir-wrap").textContent(), /Ao clicar/)
  assert.equal(await page.locator(".dj-mix-cross-slot").getAttribute("data-side"), "B")
  if (shots) {
    await page.locator(".dj-mix-strip").screenshot({path: `${shots}/mixer.png`})
    await page.locator("#dj-details-trans .dj-tool-body").screenshot({path: `${shots}/keys.png`})
  }
  await page.keyboard.press("x")
  await page.waitForFunction(() => !window.__djEngine.snapshot().transitioning, null, {timeout: 15000})
  assert.equal(await key.getAttribute("data-live"), null)
  assert.equal((await page.locator('[for="dj-xfader"]').textContent()).trim(), "Crossfader")
  assert.equal((await playing(page, first, start.at)).deck, "a")
  // Cancel restores A locally before the server acknowledges its next track.
  // B can still have the old id while the new hint is in flight.
  await page.waitForFunction(id => {
    const snap = window.__djEngine.snapshot()
    return snap.activeDeck === "a" && snap.hintReady && snap.b.trackId === id && !snap.b.playing
  }, last)
  await key.click()
  await page.waitForFunction(() => document.querySelector('[data-dj-fire="crossfade"]').dataset.live === "true")
  await page.waitForFunction(() => !window.__djEngine.snapshot().transitioning, null, {timeout: 15000})
  await page.locator('[data-dj-fire][data-live="true"]').waitFor({state: "detached"})
  assert.equal(await page.locator(".dj-mix-cross-slot").getAttribute("data-side"), "B")
  assert.equal((await playing(page, last)).deck, "b")
  assert.deepEqual(errors, [])
  console.log("booth library: ok")
} catch (error) {
  console.error(diagnose(), await state())
  throw error
} finally {
  await browser.close()
}
