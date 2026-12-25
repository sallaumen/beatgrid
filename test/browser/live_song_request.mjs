import {writeFileSync} from "node:fs"
import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {boothState, watchDecks, watchPage} from "./diagnostics.mjs"
import {muteSpeakers} from "./mute_speakers.mjs"

const {webkit} = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || "playwright")
const [base, set, url, cued] = process.argv.slice(2)
const browser = await webkit.launch()
const diagnostics = []
let booth
try {
  const context = await browser.newContext({viewport: {width: 3440, height: 1300}})
  context.setDefaultTimeout(12_000)
  await context.addInitScript(muteSpeakers)
  await context.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  booth = await context.newPage()
  diagnostics.push(watchPage(booth))
  await booth.goto(new URL("/discotecagem?set=" + set, base).href)
  await booth.locator("[data-phx-main].phx-connected").waitFor()
  await booth.waitForFunction(() => window.__djEngine)
  await watchDecks(booth)
  const opening = booth.locator("#dj-queue-list [data-dj-entry]", {hasText: "Abertura"})
  await opening.locator('button[phx-value-deck="a"]').click()
  await booth.locator('#dj-media-status-a[data-state="ready"]').waitFor()
  await booth.locator("#dj-play-a").click()
  const deckA = booth.locator("#dj-audio-a")
  await booth.waitForFunction(() => document.querySelector("#dj-audio-a").currentTime > 0.1)
  const before = await deckA.evaluate(audio => {
    window.deckInterruptions = []
    for (const event of ["pause", "ended", "emptied", "error"]) {
      audio.addEventListener(event, () => window.deckInterruptions.push(event))
    }
    return {time: audio.currentTime, src: audio.currentSrc}
  })

  await booth.locator("#workspace-content").focus()
  await booth.evaluate(() => { window.requestFocus = document.activeElement })
  const imports = await context.newPage()
  diagnostics.push(watchPage(imports))
  await imports.goto(new URL("/importados", base).href)
  await imports.locator("[data-phx-main].phx-connected").waitFor()
  await imports.getByLabel("Link do Spotify ou do YouTube").fill(url)
  await imports.getByRole("button", {name: "Conferir músicas"}).click()
  const atConfirmation = await deckA.evaluate(audio => audio.currentTime)
  await imports.getByRole("button", {name: "Baixar 1 faixa"}).click()
  await imports.locator("#download-rows li", {hasText: "Pedido da pista"}).getByText("Importada", {exact: true}).waitFor()

  // Linux WebKit moves a media element's clock in steps of a decoded block (256 ms for this
  // 8 kHz file), and a fast import fits inside one step: wait for the clock itself to move.
  await booth.waitForFunction(since => document.querySelector("#dj-audio-a").currentTime > since, atConfirmation, {polling: 50})
  const atImport = await deckA.evaluate(audio => audio.currentTime)
  await booth.bringToFront()
  const request = booth.locator("#arrival", {hasText: "Pedido da pista"})
  await request.locator('[data-action="next"]').waitFor()
  assert.ok(await booth.evaluate(() => document.activeElement === window.requestFocus))
  const id = await request.getAttribute("data-track")
  assert.equal(await booth.locator("#dj-queue-track-" + id).count(), 0)
  await booth.keyboard.press("c")
  await request.locator('[data-action="undo"]').waitFor()
  assert.equal(await booth.locator("#dj-queue-track-" + id).getAttribute("data-position"), "2")
  // The card says when it plays, with the very number the next song's card counts.
  await booth.waitForFunction(() => {
    const time = selector => document.querySelector(selector)?.textContent.match(/\d+:\d\d/)?.[0]
    return document.querySelector("#arrival-when")?.textContent.startsWith("Toca em ") &&
      time("#arrival-when") === time("#dj-countdown")
  })
  await booth.waitForFunction(id => {
    const audio = document.querySelector("#dj-audio-b")
    return audio.currentSrc.includes(id) && audio.readyState >= 2 &&
      document.querySelector("#dj-media-status-b").dataset.state === "ready"
  }, id)
  assert.equal(await booth.locator("#dj-audio-b").evaluate(audio => audio.paused), true,
    "the requested recording is cued without starting it over the set")
  const token = await booth.evaluate(() => window.__djEngine.decks.b.loadToken)
  writeFileSync(cued, "")
  await booth.locator("#dj-lyrics-b").getByText("Pedido pronto", {exact: true}).first().waitFor({state: "attached"})
  await booth.waitForFunction(() => {
    const deck = window.__djEngine.decks.b
    return deck.bpm === 120 && deck.showTrack.markers.some(marker => marker.ms === 50)
  })
  assert.equal(await booth.evaluate(() => window.__djEngine.decks.b.loadToken), token)
  assert.equal(await booth.locator("#dj-audio-b").evaluate(audio => audio.paused), true)
  const after = await deckA.evaluate(audio => ({
    time: audio.currentTime, src: audio.currentSrc, paused: audio.paused,
    interruptions: window.deckInterruptions
  }))
  assert.equal(after.src, before.src)
  assert.equal(after.paused, false)
  assert.deepEqual(after.interruptions, [])
  assert.ok(atConfirmation >= before.time && atImport > atConfirmation && after.time >= atImport,
    "the opening record advances during the download and keeps its position while loading B")
  console.log(`Deck B ready with requested track; deck A at confirmation ${atConfirmation.toFixed(3)} s, imported ${atImport.toFixed(3)} s, B ready ${after.time.toFixed(3)} s, zero pause/end/empty/error events, hardware muted.`)
} catch (error) {
  for (const diagnose of diagnostics) console.error(diagnose())
  if (booth) console.error(await boothState(booth))
  throw error
} finally {
  await browser.close()
}
