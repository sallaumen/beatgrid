import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {muteSpeakers} from "./mute_speakers.mjs"

const {webkit} = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE)
const [, , base, set, ...tracks] = process.argv
assert.equal(tracks.length, 8)
const browser = await webkit.launch()
let context
try {
  context = await browser.newContext({viewport: {width: 1440, height: 900}})
  await context.addInitScript(muteSpeakers)
  const page = await context.newPage()
  const errors = []
  page.on("pageerror", e => errors.push(e.message))
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  await page.goto(new URL(`/discotecagem?set=${set}`, base).href)
  await page.waitForFunction(() => window.__djEngine && document.querySelector("[data-phx-main].phx-connected"))
  await page.getByRole("button", {name: "Tocar set do início"}).click()
  for (const [i, id] of tracks.entries()) {
    if (i) {
      await page.waitForFunction(id => {
        const snap = window.__djEngine.snapshot()
        const next = snap.activeDeck === "a" ? "b" : "a"
        return !snap.transitioning && snap.hintReady && snap[next].trackId === id
      }, id)
      const result = await page.evaluate(() => window.__djEngine.fireManual("cut"))
      assert.ok(result.ok, JSON.stringify(result))
    }
    const start = await page.waitForFunction(id => {
      const e = window.__djEngine, side = e.programDeck()
      if (side && e.decks[side].trackId === id) return {side, ms: e.decks[side].positionMs()}
    }, id)
    const reading = await page.waitForFunction(({id, side, ms}) => {
      const e = window.__djEngine, deck = e.decks[side]
      if (e.programDeck() !== side || deck.trackId !== id || deck.positionMs() < ms + 700) return
      const levels = e.levels()
      if (levels[side] > .01 && levels.master > .01 && window.__toSpeakers) {
        return {side, elapsed: deck.positionMs() - ms, deck: levels[side], master: levels.master}
      }
    }, {id, ...await start.jsonValue()}, {timeout: 8000, polling: 75})
    if (i === 1) {
      // The Xing header ends before 11 s. Require real signal past its end.
      await page.evaluate(() => {
        const engine = window.__djEngine
        engine.setAuto(false)
        engine.decks[engine.programDeck()].seek(12)
      })
      await page.waitForFunction(id => {
        const e = window.__djEngine, side = e.programDeck()
        return side && e.decks[side].trackId === id && e.decks[side].positionMs() > 12400 && e.levels().master > .01
      }, id, {timeout: 5000})
      console.log("PROGRAM beyond declared end")
    }
    console.log("PROGRAM", i + 1, JSON.stringify(await reading.jsonValue()))
  }
  assert.deepEqual(errors, [])
} finally {
  try { await context?.close() } finally { await browser.close() }
}
