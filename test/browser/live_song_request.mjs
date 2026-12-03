import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {muteSpeakers} from "./mute_speakers.mjs"

const {webkit} = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || "playwright")
const [base, set, url] = process.argv.slice(2)
const browser = await webkit.launch()
try {
  const context = await browser.newContext({viewport: {width: 3440, height: 1300}})
  await context.addInitScript(muteSpeakers)
  await context.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  const booth = await context.newPage()
  await booth.goto(new URL("/discotecagem?set=" + set, base).href)
  await booth.locator("[data-phx-main].phx-connected").waitFor()
  await booth.getByRole("button", {name: "Tocar set do início"}).click()
  const deckA = booth.locator("#dj-audio-a")
  await booth.waitForFunction(() => document.querySelector("#dj-audio-a").currentTime > 0.1)
  const before = await deckA.evaluate(audio => {
    window.deckInterruptions = []
    for (const event of ["pause", "ended", "emptied", "error"]) {
      audio.addEventListener(event, () => window.deckInterruptions.push(event))
    }
    return {time: audio.currentTime, src: audio.currentSrc}
  })

  const imports = await context.newPage()
  await imports.goto(new URL("/importados", base).href)
  await imports.locator("[data-phx-main].phx-connected").waitFor()
  await imports.getByLabel("Link do Spotify ou do YouTube").fill(url)
  await imports.getByRole("button", {name: "Conferir músicas"}).click()
  await imports.getByRole("button", {name: "Baixar 1 faixa"}).click()
  await imports.locator("#download-rows li", {hasText: "Pedido da pista"}).getByText("Importada", {exact: true}).waitFor()

  await booth.bringToFront()
  await booth.locator("#dj-lib-query").fill("Pedido da pista")
  const row = booth.locator('[id^="dj-library-track-"]', {hasText: "Pedido da pista"})
  await row.locator('button[phx-value-deck="b"]').click()
  const id = (await row.getAttribute("id")).slice("dj-library-track-".length)
  await booth.waitForFunction(id => {
    const audio = document.querySelector("#dj-audio-b")
    return audio.currentSrc.includes(id) && audio.readyState >= 2 &&
      document.querySelector("#dj-media-status-b").dataset.state === "ready"
  }, id)
  const after = await deckA.evaluate(audio => ({
    time: audio.currentTime, src: audio.currentSrc, paused: audio.paused,
    interruptions: window.deckInterruptions
  }))
  assert.equal(after.src, before.src)
  assert.equal(after.paused, false)
  assert.deepEqual(after.interruptions, [])
  assert.ok(after.time > before.time)
  console.log(`Deck B ready with requested track; deck A advanced ${before.time.toFixed(3)} → ${after.time.toFixed(3)} s, zero pause/end/empty/error events, hardware muted.`)
} finally {
  await browser.close()
}
