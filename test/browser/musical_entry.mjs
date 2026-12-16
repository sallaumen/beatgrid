import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {muteSpeakers} from "./mute_speakers.mjs"
const {webkit} = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE || "playwright")
const [, , base, set, first, last] = process.argv
const shots = process.env.BEATGRID_SHOT_DIR
const browser = await webkit.launch()
try {
  const context = await browser.newContext()
  const page = await context.newPage()
  const issues = []
  page.on("pageerror", error => issues.push(error.message))
  await page.addInitScript(muteSpeakers)
  await page.addInitScript(() => {
    const play = HTMLMediaElement.prototype.play
    HTMLMediaElement.prototype.play = function(...args) {
      if (this.id === "player-audio") this.muted = true
      return play.apply(this, args)
    }
  })
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  const visit = async path => {
    await page.goto(new URL(path, base).href)
    await page.locator("[data-phx-main].phx-connected").waitFor()
  }
  const sizes = [[1280, 800], [1440, 900], [1920, 1080]]
  const inspect = async (name, selector) => {
    for (const [width, height] of sizes) {
      await page.setViewportSize({width, height})
      const element = page.locator(selector)
      await element.scrollIntoViewIfNeeded()
      assert.ok(await element.isVisible())
      const metrics = await element.evaluate(el => ({
        fits: el.scrollWidth <= el.clientWidth + 1 && document.documentElement.scrollWidth <= innerWidth,
        size: getComputedStyle(el).fontSize
      }))
      console.log(name, width, metrics)
      assert.ok(metrics.fits)
      if (shots) await page.screenshot({path: shots + "/" + name + "-" + width + ".png"})
    }
  }
  await visit("/track/" + first + "#track-markers")
  const region = page.locator("#track-opening-region")
  await region.waitFor()
  assert.equal(await region.evaluate(el => el.style.width), "15%")
  assert.equal(await region.evaluate(el => getComputedStyle(el).backgroundImage.includes("gradient")), true)
  assert.deepEqual(await page.locator("#track-opening-review").evaluate(el =>
    [el.style.left, getComputedStyle(el).borderLeftStyle]), ["35%", "dashed"])
  await page.locator("#opening-auto").click()
  await page.waitForFunction(() => {
    const a = document.querySelector("#player-audio")
    return a.muted && !a.paused && a.currentTime > 3.6 && a.currentTime < 4.6
  }, null, {timeout: 4000})
  await page.locator("#player-bar").getByRole("button", {name: "Fechar"}).click()
  await page.locator("#player-bar").waitFor({state: "hidden"})
  await inspect("entrada", "#opening-review")
  await visit("/track/" + last + "#track-markers")
  await page.locator("#opening-original").focus()
  await page.keyboard.press("Tab")
  assert.ok(await page.locator("#opening-listen").evaluate(el =>
    el === document.activeElement && getComputedStyle(el).outlineStyle !== "none"))
  await inspect("ficha", "#opening-review")
  for (const [id, seconds] of [["listen", 6.2],["original", 0],["listen", 6.2]]) {
    await page.locator("#opening-" + id).click()
    await page.waitForFunction(start => {
      const media = document.querySelector("#player-audio")
      return media.muted && !media.paused && media.currentTime > start + .03 && media.currentTime < start + .85
    }, seconds, {timeout: 3500})
    console.log(id, await page.locator("#player-audio").evaluate(el => el.currentTime))
  }
  await page.locator("#player-bar").getByRole("button", {name: "Fechar"}).click()
  await page.locator("#player-bar").waitFor({state: "hidden"})
  await page.locator("#opening-accept").click()
  await page.locator("#opening-reset").waitFor()
  await visit("/set/" + set)
  const player = page.locator("#player-audio")
  const playing = async (id, expected) => {
    await page.waitForFunction(id => {
      const media = document.querySelector("#player-audio")
      return media.muted && !media.paused && media.currentSrc.includes(id) && media.currentTime > .05
    }, id, {timeout: 5000})
    const position = await player.evaluate(el => el.currentTime)
    console.log("Set", expected, position)
    assert.ok(position >= expected && position < expected + 1)
  }
  await page.getByRole("button", {name: "Ouvir faixas inteiras"}).click()
  await playing(first, 3.6)
  await player.evaluate(el => { el.currentTime = el.duration - .35 })
  await playing(last, 6.2)
  await page.locator("#player-bar").getByRole("button", {name: "Fechar"}).click()
  await page.locator("#player-bar").waitFor({state: "hidden"})
  await visit("/track/" + last + "#track-markers")
  await page.locator("#opening-reset").click()
  await page.locator("#opening-accept").waitFor()
  await visit("/discotecagem?set=" + set)
  await page.waitForFunction(() => window.__djEngine)
  await page.getByRole("button", {name: "Tocar set do início"}).click()
  const signal = async (side, expected, min, max) => {
    const result = await page.waitForFunction(([side, expected, min, max]) => {
      const deck = window.__djEngine.decks[side]
      if (!deck.audible()) return
      if (!window.entryProbes) window.entryProbes = {}
      if (!window.entryProbes[side]) {
        const probe = deck.ctx.createAnalyser()
        probe.fftSize = 4096
        probe.smoothingTimeConstant = 0
        deck.remixOutput.connect(probe)
        window.entryProbes[side] = probe
      }
      const analyser = window.entryProbes[side]
      const bins = new Float32Array(analyser.frequencyBinCount)
      analyser.getFloatFrequencyData(bins)
      const peak = Math.max(...bins)
      const hz = bins.indexOf(peak) * deck.ctx.sampleRate / analyser.fftSize
      const seconds = deck.platterTime()
      if (peak > -55 && Math.abs(hz - expected) < 20 && seconds >= min && seconds < max)
        return {side, hz, seconds, peak}
    }, [side, expected, min, max], {timeout: 6000, polling: 50})
    console.log(await result.jsonValue())
  }
  await signal("a", 880, 3.6, 5.5)
  await page.locator("#dj-opening-b").waitFor()
  assert.match(await page.locator("#dj-opening-a").innerText(), /Pula 3,6 s/)
  assert.match(await page.locator("#dj-opening-a").innerText(), /Conferir 8,4 s/)
  assert.match(await page.locator("#dj-opening-b").innerText(), /Conferir/)
  assert.equal(await page.locator("#dj-marks-a [style*='dashed']").count(), 1)
  assert.equal(await page.locator("#dj-marks-b .dj-opening-region").count(), 0)
  await page.locator("#dj-marks-a .dj-opening-region").waitFor()
  assert.equal(await page.locator("#dj-marks-a .dj-opening-region").evaluate(el => el.style.width), "15%")
  await inspect("cabine", "#dj-deck-a")
  assert.equal(await page.evaluate(() => window.__djEngine.decks.b.platterTime()), 0)
  await page.locator("#dj-strip-a input").press("Home")
  await signal("a", 220, 0, 2)
  // A review made in another tab must not seek the DJ's active platter.
  const review = await page.context().newPage()
  await review.addInitScript(muteSpeakers)
  await review.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  await review.goto(new URL("/track/" + last + "#track-markers", base).href)
  await review.locator("[data-phx-main].phx-connected").waitFor()
  await review.locator("#opening-accept").click()
  await review.locator("#opening-reset").waitFor()
  await review.close()
  await page.waitForFunction(() => Math.abs(window.__djEngine.decks.b.platterTime() - 6.2) < .002,
    null, {timeout: 5000})
  assert.match(await page.locator("#dj-opening-b").innerText(), /Manual/)
  // The manual cue supersedes the suggestion even when both occupy the same pixel.
  assert.equal(await page.locator("#dj-marks-b > div:not(.dj-opening-region)").count(), 1)
  assert.equal(await page.evaluate(() => window.__djEngine.fireHint().ok), true)
  await signal("b", 880, 6.2, 8)
  // A fresh lookahead must re-arm the previously scrubbed recording for Auto.
  await page.waitForFunction(id => {
    const engine = window.__djEngine
    const state = engine.snapshot()
    const a = engine.decks.a
    return state.auto && state.hintReady && state.b.posMs > 7000 &&
      a.trackId === id && !a.audible() && Math.abs(a.platterTime() - 3.6) < .002
  }, first, {timeout: 8000})
  await page.evaluate(() => window.__djEngine.cueTo("b", 21000))
  await signal("a", 880, 3.6, 5.5)
  assert.equal(await page.evaluate(() => window.__djEngine.snapshot().activeDeck), "a")
  assert.ok(await page.evaluate(() => window.__toSpeakers > 0))
  assert.deepEqual(issues, [])
} finally {
  await browser.close()
}
