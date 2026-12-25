// Repetir set in a real booth: when the last record of the set ends, the first one loads on
// the other deck and plays, with its media clock running. Switched off, the choice survives
// a reload. Hardware output muted.
import assert from "node:assert/strict"
import {muteSpeakers} from "./mute_speakers.mjs"
import {createRequire} from "node:module"
import {watchPage} from "./diagnostics.mjs"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {
  BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_SET: set,
  BEATGRID_FIRST_TRACK: first, BEATGRID_LAST_TRACK: last, BEATGRID_SHOT_DIR: shots,
} = process.env
assert.ok(base && set && first && last, "Start through the SQL sandbox in booth_set_loop.exs")
const browser = await webkit.launch()
let diagnose = () => ""

// The deck holding `trackId` plays it with its clock past `fromS`: returns the deck and time.
const playing = (page, trackId, fromS = 0, timeout = 30_000) => page.waitForFunction(([id, from]) => {
  const snap = window.__djEngine.snapshot()
  const deck = ["a", "b"].find(d => snap[d].trackId === id)
  const el = deck && document.querySelector(`#dj-audio-${deck}`)
  return el && !el.paused && el.currentTime > from ? {deck, at: el.currentTime} : null
}, [trackId, fromS], {timeout, polling: 100}).then(handle => handle.jsonValue())

try {
  const page = await browser.newPage({viewport: {width: 1440, height: 900}})
  await page.addInitScript(muteSpeakers)
  diagnose = watchPage(page)
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.goto(new URL(`/discotecagem?set=${set}`, base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await page.waitForFunction(() => window.__djEngine)

  // Comparing a pair must not switch on Auto. Save only the chosen style
  // for this set, then recall it explicitly while keeping local tuning.
  const sheet = page.locator("#dj-fxsheet")
  const opener = page.locator("#dj-fxsheet-toggle")
  await opener.click()
  // A local edit can be live without being durable. Ignore the first write
  // as a storage failure and check that retry persists the actual value.
  const saveTuning = sheet.locator("[data-sheet-save]")
  const budget = sheet.locator("[data-mix=budget]")
  await sheet.locator("[data-sheet-tab=efeitos]").click()
  await budget.press("ArrowLeft")
  assert.equal(await budget.inputValue(), "12")
  assert.equal(await sheet.getAttribute("data-save"), "dirty")
  await sheet.locator("[data-sheet-close]").click()
  await opener.click()
  assert.equal(await budget.inputValue(), "12")
  await page.evaluate(() => {
    const write = Storage.prototype.setItem
    Storage.prototype.setItem = function (key, value) {
      if (key !== "beatgrid:fx-auto-settings") return write.call(this, key, value)
      Storage.prototype.setItem = write
    }
  })
  await saveTuning.click()
  assert.equal(await sheet.getAttribute("data-save"), "error")
  assert.equal(await budget.inputValue(), "12")
  await saveTuning.click()
  assert.equal(await sheet.getAttribute("data-save"), "saved")
  await page.reload()
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await page.waitForFunction(() => window.__djEngine)
  await opener.click()
  await sheet.locator("[data-sheet-tab=efeitos]").click()
  assert.equal(await budget.inputValue(), "12")
  assert.ok(await saveTuning.isDisabled())
  await sheet.locator("[data-sheet-tab=perfis]").click()
  const choices = sheet.locator("[data-profile-choice]")
  assert.equal(await choices.count(), 6)
  const draw = sheet.locator("#dj-fx-repeat")
  await draw.check()
  const priorities = sheet.locator("[data-profile-candidate] ul")
  await page.emulateMedia({reducedMotion: "no-preference"})
  await sheet.locator("[data-profile-choice=roots]").press("ArrowDown")
  assert.equal(await page.evaluate(() => document.activeElement.dataset.profileChoice), "voice")
  await priorities.evaluate(el => Promise.all(el.getAnimations({subtree: true}).map(a => a.finished)))
  await page.emulateMedia({reducedMotion: "reduce"})
  await sheet.locator("[data-profile-choice=roots]").click()
  assert.equal(await priorities.evaluate(el => el.getAnimations({subtree: true}).length), 0)
  for (const width of [390, 1280, 1440]) {
    await page.setViewportSize({width, height: width === 1440 ? 900 : 800})
    assert.ok(await sheet.locator("[data-profile-desk]").evaluate(el => el.scrollWidth <= el.clientWidth + 1),
      "comparison fits at " + width)
    if (shots && width === 390) await sheet.screenshot({path: shots + "/profile-compact.png"})
  }
  assert.equal(await sheet.locator("[data-profile-current]").getAttribute("data-style"), "classic")
  assert.equal(await sheet.locator("[data-profile-candidate]").getAttribute("data-style"), "roots")
  if (shots) await page.screenshot({path: `${shots}/profile-compare.png`})
  await sheet.locator("[data-profile-apply]").click()
  assert.equal(await page.locator("#dj-fxauto").getAttribute("aria-pressed"), "false")
  assert.equal(await sheet.locator("[data-profile-current]").getAttribute("data-style"), "roots")
  // Start with a focused button on every OS, even where WebKit does not focus mouse clicks.
  await sheet.locator("[data-profile-save]").press("Enter")
  await page.waitForFunction(() => document.querySelector("#dj-console").dataset.fxSetProfile === "roots")
  assert.ok(await sheet.evaluate(el => el.contains(document.activeElement)), "disabling Save retains sheet focus")
  const saved = await sheet.locator("[data-profile-save]").boundingBox()
  await page.mouse.click(saved.x + saved.width / 2, saved.y + saved.height / 2)
  await page.keyboard.press("Escape")
  assert.equal(await sheet.isVisible(), false, "Escape still closes the sheet after a second click on disabled Save")
  assert.ok(await opener.evaluate(el => document.activeElement === el))
  await opener.click()
  const voice = sheet.locator("[data-profile-choice=voice]")
  await voice.click()
  assert.ok(await voice.evaluate(el => document.activeElement === el), "a clicked profile keeps the next key in the sheet")
  await sheet.locator("[data-profile-apply]").click()
  await page.reload()
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await page.waitForFunction(() => window.__djEngine)
  await opener.click()
  assert.equal(await draw.isChecked(), true)
  await draw.uncheck()
  assert.equal(await sheet.locator("[data-profile-current]").getAttribute("data-style"), "voice")
  await sheet.locator("[data-profile-recall]").click()
  assert.equal(await sheet.locator("[data-profile-current]").getAttribute("data-style"), "roots")
  await sheet.locator("[data-profile-clear]").click()
  await page.waitForFunction(() => document.querySelector("#dj-console").dataset.fxSetProfile === "")
  await sheet.locator("[data-sheet-close]").click()

  // Arrive from another page without a page load, as the menu does, so Back has where to go.
  await page.goto(new URL("/grupos", base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await page.evaluate(href => window.liveSocket.js().navigate(href), `/discotecagem?set=${set}`)
  await page.waitForFunction(() => window.__djEngine && document.querySelector("[data-phx-main].phx-connected #dj-console"))

  const loop = page.locator("#dj-set-loop")
  assert.equal(await loop.getAttribute("aria-pressed"), "true", "on by default")

  await page.getByRole("button", {name: "Tocar set do início"}).click()
  const opening = await playing(page, first)
  assert.equal(opening.deck, "a")

  const audio = await page.locator("#dj-audio-a").elementHandle()
  await page.keyboard.press("m")
  const map = page.locator("#dj-night")
  await map.waitFor()
  await page.locator('#dj-queue-list[data-night-ready="true"]').waitFor({state: "attached"})
  const during = await playing(page, first, opening.at + 0.1)
  await page.keyboard.press("k")
  await page.keyboard.press("Tab")
  assert.ok(await map.locator("[data-selected]").evaluate(el => el === document.activeElement))
  await page.keyboard.press("m")
  await map.waitFor({state: "hidden"})
  await playing(page, first, during.at + 0.1)
  assert.ok(await audio.evaluate(el => el === document.querySelector("#dj-audio-a")))

  // On a phone the night is one song a row, starting at the one on air.
  // The records last twelve seconds: go back so the opener outlasts this check.
  await page.evaluate(() => window.__djEngine.decks.a.seek(1))
  const desk = page.viewportSize()
  await page.setViewportSize({width: 375, height: 812})
  const nightButton = page.locator("#dj-night-focus")
  await nightButton.click()
  await map.waitFor()
  await map.locator(".night-line").first().waitFor()
  const phone = await map.evaluate(el => ({
    wider: document.documentElement.scrollWidth - innerWidth,
    top: el.getBoundingClientRect().top < innerHeight / 2,
    rows: [...el.querySelectorAll(".night-line")].map(line => line.querySelectorAll(".night-tune").length),
    air: el.querySelector(".night-measure strong").textContent,
    next: el.querySelector(".night-who strong").textContent,
    decks: document.querySelector(".dj-booth-stage").checkVisibility(),
  }))
  assert.deepEqual(phone, {wider: 0, top: true, rows: [1, 1], air: "Abertura", next: "2  Fecho", decks: false})
  // Turning the phone, or the window growing past it, keeps the night open.
  await page.setViewportSize({width: 812, height: 375})
  assert.ok(await map.isVisible())
  await page.setViewportSize(desk)
  assert.ok(await map.isVisible())
  await page.setViewportSize({width: 375, height: 812})
  await nightButton.click()
  await map.waitFor({state: "hidden"})
  assert.ok(await page.locator(".dj-booth-stage").isVisible())
  await page.setViewportSize(desk)
  await playing(page, first, 1.1)
  assert.ok(await audio.evaluate(el => el === document.querySelector("#dj-audio-a")))

  const paints = deck => page.locator(`#dj-wave-${deck}`).evaluate(async canvas => {
    const ctx = canvas.getContext("2d")
    const clear = ctx.clearRect
    let count = 0
    ctx.clearRect = function (...args) { count++; return clear.apply(this, args) }
    try {
      for (let i = 0; i < 5; i++) await new Promise(requestAnimationFrame)
      return count
    } finally {
      ctx.clearRect = clear
    }
  })
  await page.locator("#dj-trip-toggle").click()
  await page.locator("#dj-trip[open]").waitFor()
  assert.equal(await paints("a"), 0, "the waveform behind Modo Viagem stays still")

  const previousSize = page.viewportSize()
  await page.setViewportSize({width: 1080, height: 1920})
  assert.ok(await page.evaluate(() => {
    const box = selector => document.querySelector(selector).getBoundingClientRect()
    return box("#trip-next").top > box("#trip-title").bottom &&
      box("#trip-countdown").bottom <= box(".booth-trip-actions").top &&
      box(".booth-trip-actions").bottom <= innerHeight
  }), "the vertical monitor stacks the two records above the controls")
  await page.setViewportSize(previousSize)

  // Near the opener's end: the passage hands over to the last record on B.
  await page.evaluate(() => window.__djEngine.decks.a.seek(10))
  const closing = await playing(page, last)
  assert.equal(closing.deck, "b")
  await page.waitForFunction(() => document.getElementById("trip-title").textContent === "Fecho" &&
    document.querySelector("#dj-strip-b input").valueAsNumber > 0)
  // Modo Viagem draws the record that took over, with the needle on it.
  await page.waitForFunction(() => {
    const canvas = document.querySelector("#trip-wave canvas")
    const drawn = canvas.getContext("2d").getImageData(0, 0, canvas.width, canvas.height).data.some(Boolean)
    return drawn && !document.querySelector("[data-trip-head]").hidden
  })
  await page.keyboard.press("Escape")
  await page.locator("#dj-trip").waitFor({state: "hidden"})
  assert.ok(await paints("b") > 0, "Mesa resumes with the new deck already playing")

  // The opener is armed again on the free deck before the last record ends.
  await page.waitForFunction(id => window.__djEngine.snapshot().a.trackId === id &&
    document.querySelector("#dj-audio-a").paused, first, {timeout: 20_000, polling: 100})

  // Near the end of the set: the first record comes back on A and its clock advances.
  await page.evaluate(() => window.__djEngine.decks.b.seek(10))
  const again = await playing(page, first)
  assert.equal(again.deck, "a", "the opener plays on the other deck")
  const later = await playing(page, first, again.at + 0.5, 10_000)
  assert.ok(later.at > again.at, `the media clock runs (${again.at} → ${later.at} s)`)
  if (shots) await page.screenshot({path: `${shots}/booth-set-loop.png`})

  // Back, or its trackpad gesture, does not take the booth away from the floor.
  await page.evaluate(() => history.back())
  await page.getByText("A cabine está tocando.").first().waitFor({state: "attached", timeout: 5_000})
  await page.waitForFunction(() => location.pathname === "/discotecagem", null, {timeout: 5_000})
  await playing(page, first, later.at + 0.5, 10_000)

  // Off by hand: stored in this browser, and still off after a reload.
  await loop.click()
  await page.waitForFunction(() => document.querySelector("#dj-set-loop").getAttribute("aria-pressed") === "false")
  assert.equal(await page.evaluate(() => localStorage.getItem("beatgrid:set-loop")), "off")
  await page.reload()
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await page.waitForFunction(() => document.querySelector("#dj-set-loop").getAttribute("aria-pressed") === "false",
    null, {timeout: 5_000})

  assert.deepEqual(errors, [])
  console.log("booth set loop: the last record handed over to the first on the other deck; off survives a reload")
} catch (error) {
  console.error(diagnose())
  throw error
} finally {
  await browser.close()
}
