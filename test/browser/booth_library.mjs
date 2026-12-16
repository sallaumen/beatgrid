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
  await page.addInitScript(() => {
    window.recordMotion = []
    const animate = Element.prototype.animate
    Element.prototype.animate = function (frames, options) {
      if (options?.id?.startsWith("record-")) window.recordMotion.push(options.id)
      const animation = animate.call(this, frames, options)
      if (window.sampleSwap && options?.id === "record-exit") window.departing = animation
      if (window.departing && options?.id === "record-enter") {
        // Sample the actual easing curve, independently of machine speed.
        const departing = window.departing
        window.departing = null
        window.sampleSwap = false
        window.ink = [50, 140].map(time => {
          departing.currentTime = animation.currentTime = time
          return [departing, animation].map(a => Number(getComputedStyle(a.effect.target).opacity))
        })
        // Hold the swap open while the DJ starts browsing the new rows.
        departing.pause()
        animation.pause()
        departing.currentTime = animation.currentTime = 0
      }
      return animation
    }
  })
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
  // A final snapshot alone passes even if the music paused and restarted
  // during a patch. Ignore initial load events, then follow the same element.
  const monitor = await page.locator("#dj-audio-a").evaluateHandle(media => {
    const interruptions = []
    for (const type of ["pause", "ended", "emptied", "error"]) {
      media.addEventListener(type, () => interruptions.push({type, at: media.currentTime}))
    }
    return () => ({
      same: document.getElementById("dj-audio-a") === media,
      playing: !media.paused, interruptions,
    })
  })
  await page.setViewportSize({width: 1280, height: 800})
  await page.locator("#dj-source-focus").click()
  const list = page.locator("#dj-lib-list")
  const rows = list.locator("[data-dj-entry]")
  assert.equal(await rows.count(), 50)
  if (shots) await page.locator(".dj-source-layout").screenshot({path: `${shots}/sources.png`})
  // A keyed list can preserve every DOM id while patching all the old rows.
  // Count actual LiveView updates, independently of the machine's frame rate.
  const finish = await list.evaluateHandle(list => {
    const callbacks = window.liveSocket.domCallbacks
    const before = callbacks.onBeforeElUpdated
    const retained = new Set(list.children)
    let paged = false, revisited = 0
    callbacks.onBeforeElUpdated = (el, next) => {
      if (el === list) paged = next.dataset.action === "down"
      if (paged && retained.has(el)) revisited++
      return before(el, next)
    }
    return () => {
      callbacks.onBeforeElUpdated = before
      return {paged, revisited}
    }
  })
  await list.evaluate(el => { el.scrollTop = el.scrollHeight })
  await rows.nth(99).waitFor({state: "attached"})
  assert.equal(await rows.count(), 100)
  assert.deepEqual(await finish.evaluate(read => read()), {paged: true, revisited: 0})
  await finish.dispose()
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
  assert.deepEqual(await page.evaluate(() => window.recordMotion.filter(id => id === "record-move")), [])
  await page.locator("#dj-lib-sort").selectOption("bpm")
  await waitRevision(9)
  assert.ok(await page.locator("#dj-lib-prev").isDisabled())
  await page.evaluate(() => { window.sampleSwap = true })
  await page.locator("#dj-lib-direction").click()
  await waitRevision(10)
  assert.match(await rows.first().locator(".dj-source-bpm").textContent(), /140/)
  const [[outgoing, incoming], [, settled]] = await page.evaluate(() => window.ink)
  assert.ok(outgoing > .2 && incoming < .05, `overlapping titles at 50 ms: ${outgoing}, ${incoming}`)
  assert.ok(settled > .8, "the replacement should be readable within the disclosure")
  const changes = await page.evaluate(() => window.recordMotion.splice(0))
  assert.ok(changes.includes("record-enter") && changes.includes("record-exit"), "old and new titles receive distinct transitions")
  assert.ok(await page.locator(".dj-leaving-records").count() > 0)
  await list.evaluate(el => {
    el.addEventListener("scroll", () => { window.browsed = true }, {once: true})
    el.scrollTop = 45
  })
  await page.waitForFunction(() => window.browsed)
  assert.equal(await page.locator(".dj-leaving-records").count(), 0, "old titles must not float over newly scrolled rows")
  assert.equal(await rows.first().locator(".dj-source-identity a").evaluate(el => getComputedStyle(el).opacity), "1")
  const filters = page.locator("#dj-lib-filters")
  await filters.locator("summary").click()
  await filters.locator("[name=bpm_max]").fill("98")
  await waitRevision(11)
  assert.match(await rows.first().locator(".dj-source-bpm").textContent(), /98/)
  assert.ok(await filters.locator("#dj-lib-options").isVisible())
  if (shots) await page.locator(".dj-source-layout").screenshot({path: `${shots}/filters.png`})
  await filters.locator("[name=rating_min]").selectOption("8")
  await waitRevision(12)
  await filters.locator("[name=bpm_min]").fill("120")
  await filters.locator("#dj-lib-swap-bpm").waitFor()
  assert.equal(await rows.count(), 0)
  if (shots) await page.locator(".dj-source-layout").screenshot({path: `${shots}/bpm-range.png`})
  await filters.locator("#dj-lib-swap-bpm").click()
  await rows.first().waitFor()
  assert.equal(await filters.locator("[name=bpm_min]").inputValue(), "98")
  assert.equal(await filters.locator("[name=bpm_max]").inputValue(), "120")
  assert.equal(await filters.locator("[name=rating_min]").inputValue(), "8")
  assert.ok(await filters.locator("#dj-lib-reset:focus").isVisible())
  await page.keyboard.press("Escape")
  const applied = page.getByRole("group", {name: "Filtros ativos"})
  await applied.getByRole("button", {name: "Remover filtro BPM ≤120"}).press("Enter")
  await page.locator('#dj-lib-filters summary:focus').waitFor()
  await page.waitForFunction(() => document.querySelector("#dj-lib-filters b")?.textContent === "2")
  assert.equal(await applied.getByRole("button", {name: "Remover filtro Nota 8+"}).count(), 1)
  assert.equal(await filters.locator("[name=bpm_max]").inputValue(), "")
  assert.equal(await page.locator("#dj-lib-sort").inputValue(), "bpm")
  await page.keyboard.press("Enter")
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
  if (shots) await page.locator(".dj-source-layout").screenshot({path: `${shots}/undo.png`})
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

  const find = page.locator("#dj-queue-find")
  await find.click()
  const query = page.locator("#dj-queue-query")
  const match = page.locator("#dj-queue-list [data-found]")
  for (const credit of ["TRÍO do ensaio Fecho", "Fecho Trio", "Ensaio — Fech"]) {
    await query.fill(credit)
    assert.equal(await match.count(), 1, credit)
    assert.equal(await match.getAttribute("data-track-id"), last)
  }
  await query.fill("saio fech")
  assert.equal(await match.count(), 0, "a partial word cannot bridge the artist and title")
  await query.fill("saio")
  assert.equal(await page.locator("#dj-queue-search output").textContent(), "1 / 2")
  await query.fill("TRÍO")
  assert.equal(await match.getAttribute("data-track-id"), first)
  await query.press("Enter")
  assert.equal(await match.getAttribute("data-track-id"), last)
  assert.equal(await queue.count(), 2)
  if (shots) await page.locator(".dj-source-layout").screenshot({path: `${shots}/queue-search.png`})
  await query.press("Shift+Enter")
  assert.equal(await match.getAttribute("data-track-id"), first)
  // Go from a search result to keyboard editing without losing the matched track.
  await query.press("Enter")
  await query.press("ArrowDown")
  assert.equal(await page.evaluate(() => document.activeElement.closest("[data-track-id]")?.dataset.trackId),
    last, "Down hands the highlighted queue record to the keyboard")
  assert.ok(await query.isHidden())
  assert.equal(await queue.count(), 2)
  await find.click()
  await query.fill("fecho")
  await page.locator("#dj-queue-jump").click()
  assert.ok(await queue.last().locator(".dj-source-identity a:focus").isVisible())
  assert.ok(await query.isHidden())
  await find.click()
  await query.fill("inexistente")
  await query.press("ArrowDown")
  assert.ok(await query.evaluate(el => el === document.activeElement))
  assert.ok(await page.locator("#dj-queue-jump").isHidden())
  assert.equal(await match.count(), 0)
  await query.press("Escape")
  assert.equal(await page.locator("#dj-booth").getAttribute("data-source-focus"), "true")
  assert.ok(await query.isHidden())
  await page.emulateMedia({reducedMotion: "reduce"})
  // WebKit can acknowledge emulation before the document observes the change.
  await page.waitForFunction(() => matchMedia("(prefers-reduced-motion: reduce)").matches)
  await page.evaluate(() => window.recordMotion.length = 0)

  // Show the sorted value on the notebook as well as the wide table.
  assert.equal(await page.locator('#dj-lib-sort option[value="duration"]').count(), 1)
  await page.locator("#dj-lib-sort").selectOption("duration")
  await page.locator('#dj-library-panel[data-sort="duration"]').waitFor()
  for (const [width, height] of [[1024, 768], [1512, 860], [3440, 1300], [390, 844]]) {
    await page.setViewportSize({width, height})
    // The query already matches on later passes. Wait for the mobile switch
    // itself before resizing back to the desktop where Library hides Xfade.
    if (width === 390) {
      await page.locator('#dj-booth[data-source-focus="false"]').waitFor()
      assert.equal(await page.locator("#dj-mix-focus").getAttribute("aria-pressed"), "true")
    }
    await page.locator("#dj-lib-query").fill("Chuva")
    await page.locator('#dj-lib-list[data-query="Chuva"]').waitFor()
    const header = page.locator(".dj-source-library-header")
    assert.ok(await header.evaluate(el => el.scrollWidth <= el.clientWidth), `controls fit at ${width}`)
    const times = rows.locator(".dj-source-duration")
    assert.ok(await times.first().isVisible(), `duration stays visible at ${width}`)
    const bounds = await times.first().evaluate(el => {
      const name = el.closest("li").querySelector(".dj-source-identity a").getBoundingClientRect()
      const time = el.getBoundingClientRect()
      return [el.textContent.trim(), el.scrollWidth <= el.clientWidth && (name.left >= time.right || name.right <= time.left)]
    })
    assert.deepEqual(bounds, ["11:21", true], `duration fits alongside the title at ${width}`)
    if (shots && width === 1024) await page.locator("#dj-library-panel").screenshot({path: `${shots}/duration.png`})
    if (shots) await header.screenshot({path: `${shots}/header-${width}.png`})
  }
  assert.deepEqual(await page.evaluate(() => window.recordMotion), [], "respect reduced motion")
  assert.deepEqual(await monitor.evaluate(read => read()), {same: true, playing: true, interruptions: []})
  assert.equal((await playing(page, first, start.at)).deck, "a")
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
  assert.deepEqual(await monitor.evaluate(read => read()), {same: true, playing: true, interruptions: []})
  await monitor.dispose()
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
  // The decoded receiver can own the program while WebKit's muted backup
  // stays at zero. Require a moving program clock AND signal after the fader.
  const at = await page.evaluate(() => window.__djEngine.decks.b.positionMs())
  const result = await page.waitForFunction(([id, start]) => {
    const engine = window.__djEngine
    const deck = engine.decks.b
    if (deck.trackId !== id || engine.programDeck() !== "b" || deck.positionMs() <= start + 250) return
    const {b, master} = engine.levels()
    if (b > .01 && master > .01) return {elapsedMs: deck.positionMs() - start, b, master}
  }, [last, at], {timeout: 5000, polling: 100})
  console.log("receiver and program RMS after re-arming", await result.jsonValue())
  assert.deepEqual(errors, [])
  console.log("booth library: ok")
} catch (error) {
  console.error(diagnose(), await state())
  throw error
} finally {
  await browser.close()
}
