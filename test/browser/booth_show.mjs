// The fixture plays generated audio through the mounted DJ console with a real media clock.
import assert from "node:assert/strict"
import {muteSpeakers} from "./mute_speakers.mjs"
import {createRequire} from "node:module"

const require = createRequire(import.meta.url)
const engine = require(process.env.PLAYWRIGHT_MODULE || "playwright")[process.env.BEATGRID_BROWSER || "chromium"]
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_SET: set} = process.env
assert.ok(base && set, "Start through the SQL sandbox in booth_show.exs")
const browser = await engine.launch()

try {
  for (const [width, height] of [[1280, 720], [3440, 1440]]) {
    const page = await browser.newPage({viewport: {width, height}, reducedMotion: "reduce"})
    await page.addInitScript(muteSpeakers)
    // Keep the show on this workstation even if optional remote artwork is present.
    await page.route(/^https?:/, route =>
      new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
    const errors = []
    page.on("pageerror", error => errors.push(error.message))
    await page.goto(new URL("/set/" + set, base).href)
    await page.locator("[data-phx-main].phx-connected").waitFor()
    await page.getByRole("link", {name: "Abrir na cabine"}).click()
    await page.locator("[data-phx-main].phx-connected #dj-booth").waitFor()
    const search = page.getByRole("searchbox", {name: "Buscar na biblioteca"})
    const openedSources = !(await search.isVisible())
    if (openedSources) {
      await page.keyboard.press("/")
      assert.ok(await search.evaluate(el => document.activeElement === el), "Faixas opens at the library search")
    }
    const shortcut = page.getByRole("button", {name: /^Fila nº 2 /})
    const row = page.locator("#" + await shortcut.getAttribute("aria-controls"))
    await shortcut.press("Enter")
    const title = row.locator(".dj-source-identity a")
    assert.ok(await title.evaluate(el => document.activeElement === el && el.matches(":focus-visible")))
    const deckA = row.locator("button[phx-value-deck=a]")
    // Tab past the queue removal button to the deck load control.
    await page.keyboard.press("Tab")
    await page.keyboard.press("Tab")
    assert.ok(await deckA.evaluate(async button => {
      await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))
      return document.activeElement === button
    }), "Locating a recording leaves the next focus choice intact")
    if (openedSources) {
      await page.keyboard.press("Escape")
      assert.equal(await page.getByRole("button", {name: "Mesa", exact: true}).getAttribute("aria-pressed"), "true")
      assert.ok(await page.getByRole("button", {name: "Faixas", exact: true}).evaluate(el => document.activeElement === el))
    }
    const control = page.getByRole("button", {name: "FX de pulso", exact: true})
    const timeline = page.locator("#dj-show-timeline")
    const event = state => timeline.locator('[data-show-event][data-state="' + state + '"]:visible')
    assert.equal(await timeline.locator("[data-show-empty]").isVisible(), false, "A disarmed lane says nothing")
    assert.equal(await control.getAttribute("aria-pressed"), "false")
    if (process.env.BEATGRID_SHOT_DIR) await timeline.screenshot({path: process.env.BEATGRID_SHOT_DIR + "/pulse-" + width + ".png"})
    await page.getByRole("button", {name: "Tocar set do início"}).click()
    await page.waitForFunction(() => document.querySelector("#dj-audio-a").currentTime > 0)
    await control.press("Space")
    await event("upcoming").first().waitFor()
    assert.equal(await control.getAttribute("aria-pressed"), "true")
    assert.match(await event("upcoming").first().innerText(), /Retorno do grave/)
    assert.match(await event("upcoming").nth(1).innerText(), /Recorte rítmico/)
    assert.equal(await event("upcoming").count(), 3)
    const layout = await timeline.evaluate(el => {
      const rect = el.getBoundingClientRect()
      const toggle = el.querySelector("button")
      return {
        top: rect.top, bottom: rect.bottom, height: rect.height,
        viewport: document.documentElement.clientHeight,
        overflow: document.documentElement.scrollWidth > innerWidth || el.scrollWidth > el.clientWidth,
        focus: toggle.matches(":focus-visible"), outline: getComputedStyle(toggle).outlineStyle,
        clock: getComputedStyle(el.querySelector("[data-show-clock]")).fontFamily
      }
    })
    assert.ok(layout.top >= 0 && layout.bottom <= layout.viewport && layout.height <= 44, JSON.stringify(layout))
    assert.ok(!layout.overflow && layout.focus && layout.outline !== "none", JSON.stringify(layout))
    assert.match(layout.clock, /mono/i)
    // Seek through the visible record control. The engine still schedules each envelope.
    const range = page.getByRole("slider", {name: "Posição na faixa inteira do deck A"})
    const seek = seconds => range.evaluate((input, value) => {
      input.value = String(value)
      input.dispatchEvent(new Event("change", {bubbles: true}))
    }, seconds)
    await seek(15)
    await event("active").waitFor({timeout: 8000})
    if (process.env.BEATGRID_SHOT_DIR) await timeline.screenshot({path: process.env.BEATGRID_SHOT_DIR + "/active-" + width + ".png"})
    await event("played").waitFor({timeout: 5000})
    assert.match(await event("played").innerText(), /Retorno do grave/)
    await seek(48)
    await event("active").waitFor({timeout: 8000})
    await control.press("Enter")
    await event("interrupted").waitFor()
    assert.equal(await event("upcoming").count(), 0)
    assert.equal(await event("active").count(), 0)
    assert.match(await event("interrupted").innerText(), /Recorte rítmico/)
    assert.equal(await control.getAttribute("aria-pressed"), "false")
    // Follow the generated set across both decks. The DJ's chosen echo
    // follows a vocal cut to 17 seconds on the incoming record.
    await seek(90)
    await page.waitForFunction(() => document.querySelector("#dj-log").textContent.includes("transição Corte → deck B"))
    const positionB = page.getByRole("slider", {name: "Posição na faixa inteira do deck B"})
    await page.waitForFunction(() => {
      const range = document.querySelector('[aria-label="Posição na faixa inteira do deck B"]')
      return range && Number(range.value) >= 17 && Number(range.value) < 22
    })
    await positionB.evaluate(input => {
      input.value = "86"
      input.dispatchEvent(new Event("change", {bubbles: true}))
    })
    await page.waitForFunction(() => document.querySelector("#dj-log").textContent.includes("transição Eco → deck A"))
    await page.locator('button[phx-click="stop_all"]').click()
    await timeline.locator("[data-show-clock]").waitFor({state: "hidden"})
    assert.equal(await timeline.locator("[data-show-event]:visible").count(), 0)
    const historyButton = page.getByRole("button", {name: "Histórico 4"})
    await historyButton.press("Enter")
    const panel = page.locator("#dj-show-history:popover-open")
    await panel.waitFor()
    const rows = panel.locator("li")
    assert.equal(await rows.count(), 4)
    for (const [i, name, state, record] of [
      [0, "Eco", "Passagem automática", "Resposta → Despedida"],
      [1, "Corte", "Passagem automática", "Salão → Resposta"],
      [2, "Recorte rítmico", "Interrompido", "Salão"],
      [3, "Retorno do grave", "Tocado", "Salão"]
    ]) {
      assert.equal(await rows.nth(i).locator("[data-history-name]").textContent(), name)
      assert.equal(await rows.nth(i).locator("[data-history-state]").textContent(), state)
      assert.equal(await rows.nth(i).locator("[data-history-record]").textContent(), record)
    }
    const bounds = await panel.boundingBox()
    assert.ok(bounds.x >= 0 && bounds.y >= 0 && bounds.x + bounds.width <= width && bounds.y + bounds.height <= height)
    // The console claims its crossfader shortcut with preventDefault; an echo may
    // still be settling the visual fader independently of this keyboard event.
    const [claimed] = await Promise.all([
      page.evaluate(() => new Promise(resolve =>
        window.addEventListener("keydown", e => resolve(e.defaultPrevented), {once: true}))),
      panel.locator("ol").press("ArrowRight")
    ])
    assert.equal(claimed, false, "Browsing history must leave the crossfader shortcut alone")
    await page.keyboard.press("Escape")
    await panel.waitFor({state: "hidden"})
    await page.locator("#dj-set-picker select").selectOption("")
    await page.getByRole("button", {name: "Histórico 0"}).waitFor()
    assert.deepEqual(errors, [])
    console.log(width + "×" + height, "local generated set → FX → 17s vocal cut → echo → stop; focus and layout", layout)
    await page.close()
  }
} finally {
  await browser.close()
}
