// The effects bank as a pedal score, on a real-length song at Média: the next move read
// standing still, chips that never clip or overlap, the feed, Auto's count, the legenda
// no jog, the skip key, and the roteiro on a 2× wave. The hardware output stays muted.
import assert from "node:assert/strict"
import {autoLevel, autoOn, levelShown} from "./fx_auto.mjs"
import {muteSpeakers} from "./mute_speakers.mjs"
import {createRequire} from "node:module"
import {loadFromLibrary, watchPage} from "./diagnostics.mjs"
import {decisionOpenerProblems, decisionPanelProblems, fxBankProblems} from "./fx_geometry.mjs"

const require = createRequire(import.meta.url)
const engineName = process.env.BEATGRID_BROWSER || "webkit"
const engine = require(process.env.PLAYWRIGHT_MODULE || "playwright")[engineName]
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_TRACK: track, BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && track, "Start through the SQL sandbox in booth_pauta.exs")
const browser = await engine.launch()
let diagnose = () => ""

async function booth(viewport, deviceScaleFactor = 1, seed = 5) {
  const context = await browser.newContext({viewport, deviceScaleFactor})
  const page = await context.newPage()
  await page.addInitScript(muteSpeakers)
  // The roteiro this walk reads (each load is its own remix; seed 5 at Média, test/js/dj_fx_roteiro).
  // This walkthrough follows the echo chips in a DJ profile with the room pedal off.
  // The verse-room arrangement runs through the real pilot in dj_fx_pilot.test.mjs.
  await page.addInitScript(seed => {
    window.__djFxSeed = seed
    localStorage.setItem("beatgrid:fx-auto-settings", JSON.stringify({level: "media", effects: {salao: {on: false}}}))
  }, seed)
  diagnose = watchPage(page)
  // The app's own origin, plus its web fonts: chips are measured in the real typeface.
  const fonts = ["https://fonts.googleapis.com", "https://fonts.gstatic.com"]
  await page.route(/^https?:/, route => {
    const origin = new URL(route.request().url()).origin
    return origin === new URL(base).origin || fonts.includes(origin) ? route.continue() : route.abort()
  })
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.goto(new URL("/discotecagem", base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await page.evaluate(() => document.fonts.ready)
  return {context, page, errors}
}

// Auto at Média on deck B, the record playing from `seconds`.
async function ride(page, seconds) {
  await autoLevel(page, "media")
  // Exercise the full preset before pinning the sparse arrangement this
  // focus and skip walkthrough needs. Keep the chorus as the first answer.
  await page.locator("#dj-fxsheet-toggle").click()
  const sheet = page.locator("#dj-fxsheet")
  await sheet.getByRole("tab", {name: "Efeitos"}).click()
  const limit = sheet.locator("[data-mix=budget]")
  assert.equal(await limit.inputValue(), "14")
  for (let i = 0; i < 3; i++) await limit.press("ArrowLeft")
  assert.equal(await limit.inputValue(), "8")
  await sheet.locator("[data-sheet-close]").click()
  await autoOn(page)
  await page.locator("#dj-play-b").click()
  await page.waitForFunction(() => !document.querySelector("#dj-audio-b").paused)
  await page.evaluate(s => window.__djEngine.decks.b.seek(s), seconds)
}

// Park between two answering phrases so the keyboard
// and pointer act on the same planned move even when the runner is busy.
// The record stays parked: WebKit on Linux can end a seek on a stopped record at
// HAVE_CURRENT_DATA and send no canplay, the event PLAY waits for (5 of 40 runs on the CI runner).
async function checkCrowdedVoice(page) {
  const play = page.locator("#dj-play-b"), lane = page.locator("#dj-pauta-b [data-lane=voz]")
  await play.click()
  await page.waitForFunction(() => document.getElementById("dj-audio-b").paused)
  await page.evaluate(() => window.__djEngine.decks.b.seek(33.8))
  const neighbor = lane.locator('[data-id="voz@5"]'), target = lane.locator('[data-id="voz@7"]')
  await neighbor.waitFor()
  await neighbor.focus()
  await page.keyboard.press(engineName === "webkit" && process.platform === "darwin" ? "Alt+Tab" : "Tab")
  assert.equal(await page.evaluate(() => document.activeElement.dataset.id), "voz@7",
    "the voice cue after Ping-pong is reachable from the keyboard")
  assert.match(await target.getAttribute("aria-label"), /^Eco voz em “Até o sol raiar”/)

  const transform = await target.evaluate(el => el.style.transform)
  await page.evaluate(() => window.__djEngine.decks.b.seek(34.05))
  await page.waitForFunction(previous => document.querySelector('#dj-pauta-b [data-id="voz@7"]').style.transform !== previous, transform)
  assert.ok(await target.evaluate(el => {
    const chip = el.getBoundingClientRect(), lane = el.parentElement.getBoundingClientRect()
    return el === document.activeElement && chip.top >= lane.top - 1 && chip.bottom <= lane.bottom + 1 &&
      document.elementFromPoint(chip.x + chip.width / 2, chip.y + chip.height / 2)?.closest("button") === el
  }), "the focused cue stays visible and owns its pointer target as the score moves")

  await page.keyboard.press("Enter")
  await page.locator("#dj-pauta-b [data-decision-action]").click()
  await page.waitForFunction(() => document.querySelector('#dj-pauta-b [data-id="voz@7"]').dataset.state === "skipped")
  const skipped = lane.locator('[data-state="skipped"]')
  assert.deepEqual(await skipped.evaluateAll(chips => chips.map(chip => chip.dataset.id)), ["voz@7"])
  await target.click()
  await page.locator("#dj-pauta-b [data-decision-action]").click()
  await page.waitForFunction(() => document.querySelector('#dj-pauta-b [data-id="voz@7"]').dataset.state !== "skipped")
  assert.equal(await skipped.count(), 0)
}

// The Phaser has no pad: the panel its chip opens is the only place that stops it alone. It
// opens at the chip, inside its own deck's bank; the echo over it and the record play on.
async function stopPhaser(page, size) {
  const sounding = () => [...document.querySelectorAll('#dj-pauta-b [data-lane=banda] [data-state="on"]')]
    .find(chip => chip.children[0].textContent === "Phaser")?.dataset.id
  const id = (await page.waitForFunction(sounding, null, {timeout: 20_000})).jsonValue()
  const chip = `#dj-pauta-b [data-id="${await id}"]`, panel = page.locator("#dj-pauta-decision-b")
  await page.waitForFunction(() => window.__djEngine.decks.b.fx.state("eco") === "on")
  await page.locator(chip).focus()
  await page.keyboard.press("Enter")
  await panel.waitFor({state: "visible"})
  assert.deepEqual(await decisionPanelProblems(page, "b", chip), [], `${size}: the panel of a sounding move`)
  assert.match(await panel.innerText(), /Phaser · Soando/)
  const played = await page.locator("#dj-copilot-count-b").innerText()
  const at = await page.evaluate(() => window.__djEngine.decks.b.positionMs())
  await panel.getByRole("button", {name: "Parar agora"}).press("Enter")
  await page.waitForFunction(() => window.__djEngine.decks.b.fx.state("phaser") === "off")
  await page.waitForFunction(chip => document.querySelector(chip)?.dataset.state !== "on", chip)
  await page.waitForFunction(() => document.querySelector("#dj-fxcaption-b [data-caption-banda]").hidden)
  assert.ok(await panel.isHidden())
  // Its text, not what is painted: a short bank gives the feed's line to the echo still sounding.
  assert.equal(await page.locator("#dj-fxfeed-b").textContent(), "Phaser cancelado")
  assert.equal(await page.locator("#dj-copilot-count-b").innerText(), played, "what sounded stays counted")
  assert.equal(await page.evaluate(() => window.__djEngine.decks.b.fx.state("eco")), "on", "only the Phaser stopped")
  await page.waitForFunction(at => !document.getElementById("dj-audio-b").paused && window.__djEngine.decks.b.positionMs() > at + 300, at)
  assert.ok(await page.evaluate(() => document.getElementById("dj-pauta-b").contains(document.activeElement)),
    "the focus came back to the pauta")
}

try {
  for (const viewport of [{width: 1024, height: 768}, {width: 1280, height: 720},
    {width: 1440, height: 900}, {width: 1280, height: 800}, {width: 2560, height: 1080}]) {
    const size = `${viewport.width}x${viewport.height}`
    const {context, page, errors} = await booth(viewport)
    const sound = () => fxBankProblems(page, "b")
    const shot = async name => {
      if (!shots) return
      await page.locator("#dj-padbank-b").screenshot({path: `${shots}/pauta-${size}-${name}.png`})
      await page.screenshot({path: `${shots}/booth-${size}-${name}.png`})
    }
    const pauta = page.locator("#dj-pauta-b")
    const empty = pauta.locator("[data-pauta-empty]")
    const chip = (lane, state) => pauta.locator(`[data-lane=${lane}] .booth-pauta-chip[data-state=${state}]`)
    const parts = locator => locator.evaluate(el => [...el.children].map(part => part.textContent))
    // The pauta is painted by the booth's frame loop: a chip's state follows on the next frame.
    const chipState = (id, value) => page.waitForFunction(([id, value]) =>
      document.querySelector(`#dj-pauta-b [data-id="${id}"]`)?.dataset.state === value, [id, value], {timeout: 5_000})
    const until = (id, value) => page.waitForFunction(([id, value]) =>
      document.getElementById(id).dataset.state === value, [id, value], {timeout: 20_000})
    const feed = page.locator("#dj-fxfeed-b"), count = page.locator("#dj-copilot-count-b")

    // Empty lanes say why: no record, then Auto off (with what the roteiro holds).
    assert.equal(await empty.innerText(), "Carregue uma faixa para ver o roteiro.")
    assert.equal(await page.locator("#dj-pauta-a [data-pauta-empty]").innerText(), "Carregue uma faixa para ver o roteiro.")
    assert.equal(await count.isVisible(), false, "with Auto off there is no count to read")
    await loadFromLibrary(page, track, "b")
    await page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")
    await page.waitForFunction(() => /^FX Auto desligado/.test(document.querySelector("#dj-pauta-b [data-pauta-empty]").textContent))
    assert.match(await empty.innerText(), /^FX Auto desligado: \d+ efeitos no roteiro\.$/)
    assert.deepEqual(await sound(), [], `${size}: the bank with Auto off`)
    assert.deepEqual(await decisionOpenerProblems(page, "b"), [], `${size}: the opener's press area`)

    // FX Auto's title is the level's own description.
    assert.match(await page.locator("#dj-fxauto").getAttribute("title"), /^FX Auto desligado nos dois decks\. Sensibilidade Média com 1 ajuste seu: Até 14/)

    // 14 s in, at Média: the first move is the Ping-pong answer on “Que o forró não tem hora pra acabar” (35 s),
    // still beyond the window, so the pauta names it by the clock.
    await ride(page, 14)
    const next = pauta.locator("[data-pauta-next]")
    await page.waitForFunction(() => document.querySelector("#dj-pauta-b [data-pauta-empty]").textContent === "Nada nos próximos 16 tempos.")
    assert.match(await next.innerText(), /^PRÓXIMO\s+Ping-pong\s+em 0:35\s+“Que o forró não tem hora pra acabar”$/i)
    assert.match(await page.locator("#dj-fxauto").getAttribute("title"), /^FX Auto ligado nos dois decks\. Sensibilidade Média com 2 ajustes seus: Até 8 efeitos principais/)
    await page.waitForFunction(() => /^0 de \d+$/.test(document.getElementById("dj-copilot-count-b").textContent))
    const total = Number((await count.innerText()).split(" de ")[1])
    assert.equal(total, 8, "Média respects the DJ’s eight-move limit")
    assert.ok(await count.isVisible(), "Auto's count reads over the pauta at this width")
    assert.equal(await pauta.locator(".booth-pauta-tally").innerText(), `FX Auto tocou 0 de ${total}`)
    assert.deepEqual(await sound(), [], `${size}: nothing in the window`)

    // Only the voice answer is due in this chorus.
    await page.evaluate(() => window.__djEngine.decks.b.seek(26))
    const echo = pauta.locator('.booth-pauta-chip[data-id="voz@5"]')
    await chipState("voz@5", "next")
    assert.equal(await pauta.locator('[data-id="subida@28800"]').count(), 0)
    const [name, beats, line] = await parts(echo)
    assert.equal(name, "Ping-pong")
    assert.match(beats, /^1\d$/)
    assert.equal(line, "“Que o forró não tem hora pra acabar”")
    assert.match(await next.innerText(), /^PRÓXIMO\s+Ping-pong\s+em 1\d tempos\s+“Que o forró não tem hora pra acabar”$/i)
    assert.deepEqual(await sound(), [], `${size}: the next moves on the pauta`)

    // N takes the next move out; N again brings it back before the needle gets there.
    await page.locator("body").focus()
    await page.keyboard.press("n")
    await chipState("voz@5", "skipped")
    assert.deepEqual((await parts(echo)).slice(1), ["", "fora do roteiro"])
    assert.equal(await feed.innerText(), "Ping-pong saiu do roteiro · “Que o forró não tem hora pra acabar”")
    await page.waitForFunction(total => document.getElementById("dj-copilot-count-b").textContent === `0 de ${total - 1}`, total)
    await page.keyboard.press("n")
    await chipState("voz@5", "next")
    await page.waitForFunction(total => document.getElementById("dj-copilot-count-b").textContent === `0 de ${total}`, total)

    // The keyboard takes the echo out and brings it back, and the focus never leaves the chip.
    await echo.focus()
    await page.keyboard.press("Enter")
    const panel = page.locator("#dj-pauta-decision-b")
    await panel.waitFor({state: "visible"})
    assert.match(await panel.innerText(), /respiro medido/)
    assert.notEqual(await echo.getAttribute("data-state"), "skipped", "opening explains without touching the score")
    await panel.getByRole("button", {name: "Retirar do roteiro"}).press("Enter")
    await chipState("voz@5", "skipped")
    assert.equal(await feed.innerText(), "Ping-pong saiu do roteiro · “Que o forró não tem hora pra acabar”")
    assert.equal(await feed.getAttribute("title"), await feed.innerText())
    assert.equal(await feed.getAttribute("data-tone"), "auto")
    assert.deepEqual(await sound(), [], `${size}: a move out of the roteiro`)
    // The ring of a focused chip is whole: no ancestor up to the booth clips it.
    const ring = await echo.evaluate(el => {
      const style = getComputedStyle(el), chip = el.getBoundingClientRect()
      const reach = parseFloat(style.outlineWidth) + parseFloat(style.outlineOffset)
      const clipped = []
      for (let up = el.parentElement; up && up.id !== "dj-booth"; up = up.parentElement) {
        const box = up.getBoundingClientRect(), css = getComputedStyle(up)
        const clips = [css.overflowX, css.overflowY].some(v => v !== "visible")
        if (clips && (chip.left - reach < box.left || chip.right + reach > box.right || chip.top - reach < box.top ||
          chip.bottom + reach > box.bottom)) clipped.push(up.id || up.className)
      }
      return {style: style.outlineStyle, width: style.outlineWidth, clipped, focused: document.activeElement === el}
    })
    assert.deepEqual(ring, {style: "solid", width: "2px", clipped: [], focused: true})
    if (shots) await page.locator("#dj-padbank-b").screenshot({path: `${shots}/pauta-${size}-focus.png`})
    await page.keyboard.press("Enter")
    await panel.getByRole("button", {name: "Devolver ao roteiro"}).press("Enter")
    await chipState("voz@5", "next")
    assert.equal(await feed.innerText(), "Ping-pong voltou ao roteiro · “Que o forró não tem hora pra acabar”")

    // Auto arms the echo: its chip stops being a button but keeps the focus it had, and
    // Auto's own move is never doubled as a hand's chip.
    await until("dj-throw-b-pingpong", "armed")
    await chipState("voz@5", "armed")
    assert.equal(await echo.getAttribute("aria-haspopup"), "dialog")
    assert.equal(await echo.evaluate(el => el.disabled), false, "aria-disabled, not disabled")
    assert.ok(await echo.evaluate(el => document.activeElement === el), "the armed chip kept the focus")
    assert.deepEqual((await parts(echo)).slice(2), ["armado"])
    await page.keyboard.press("Enter")
    // Most kinds have no pad: the panel offers to take out the move Auto holds armed.
    assert.deepEqual(await decisionPanelProblems(page, "b", '#dj-pauta-b [data-id="voz@5"]'), [], `${size}: the panel of an armed move`)
    assert.ok(await panel.locator("[data-decision-action]").isVisible())
    assert.equal(await panel.locator("[data-decision-action]").innerText(), "Retirar do roteiro")
    await panel.getByRole("button", {name: "Fechar"}).click()
    assert.equal(await echo.getAttribute("data-state"), "armed", "reading the decision takes nothing out")
    assert.equal(await feed.innerText(), "FX Auto armou Ping-pong · “Que o forró não tem hora pra acabar”")
    assert.equal(await pauta.locator('.booth-pauta-chip[data-hand="true"]').count(), 0)
    await shot("armed")

    // The first answer reaches the measured rest in the hook with the band untouched.
    const caption = page.locator("#dj-fxcaption-b")
    await until("dj-throw-b-pingpong", "on")
    await chipState("voz@5", "on")
    await page.waitForFunction(() => document.querySelector("#dj-fxcaption-b [data-caption-voz]").textContent === "Ping-pong")
    assert.deepEqual(await parts(caption), ["Ping-pong", ""])
    assert.deepEqual((await parts(echo)).slice(2), ["soando"])
    await page.waitForFunction(total => document.getElementById("dj-copilot-count-b").textContent === `1 de ${total}`, total)
    assert.equal(await pauta.locator('.booth-pauta-chip[data-hand="true"]').count(), 0)
    assert.deepEqual(await sound(), [], `${size}: the chorus answer`)
    await shot("sounding")
    await until("dj-throw-b-pingpong", "off")
    await caption.waitFor({state: "hidden", timeout: 5_000})

    // The focused chip leaves the pauta two beats after its word: the focus goes on, not to the page.
    await page.waitForFunction(() => !document.querySelector('#dj-pauta-b [data-id="voz@5"]'), null, {timeout: 8_000})
    assert.ok(await page.evaluate(() => document.getElementById("dj-pauta-b").contains(document.activeElement)),
      "the focus stayed in the pauta when its chip left")

    // After the final hook line, its echo and an instrumental phaser can share the break.
    await page.evaluate(() => window.__djEngine.decks.b.seek(37))
    await until("dj-throw-b-eco", "on")
    // The Phaser has no pad: its chip on the band lane is what says it runs.
    await page.waitForFunction(() => [...document.querySelectorAll('#dj-pauta-b [data-lane=banda] [data-state="on"]')]
      .some(chip => chip.children[0].textContent === "Phaser"))
    await page.waitForFunction(() => {
      const [voz, banda] = document.getElementById("dj-fxcaption-b").children
      return !voz.hidden && !banda.hidden
    })
    assert.deepEqual(await parts(caption), ["Eco voz", "+ Phaser"])
    await page.waitForFunction(total => document.getElementById("dj-copilot-count-b").textContent === `3 de ${total}`, total)
    assert.deepEqual(await sound(), [], `${size}: two layers in the break`)
    await shot("layers")
    await stopPhaser(page, size)

    // The feed leaves at once, never half-faded: opaque while shown, then not painted.
    await page.waitForFunction(() => document.getElementById("dj-fxfeed-b").dataset.show === "false", null, {timeout: 12_000})
    assert.deepEqual(await feed.evaluate(el => [getComputedStyle(el).opacity, getComputedStyle(el).visibility]), ["1", "hidden"])
    assert.deepEqual(await sound(), [], `${size}: after the feed left`)

    assert.deepEqual(errors, [])
    await context.close()
  }

  // The two screens the booth is played on, the notebook and the ultrawide: the panel opens at
  // the control that asked for it, never across the window, and its opener is easy to press.
  for (const viewport of [{width: 1512, height: 860}, {width: 3440, height: 1300}]) {
    const size = `${viewport.width}x${viewport.height}`
    const {context, page, errors} = await booth(viewport)
    await loadFromLibrary(page, track, "b")
    await page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")
    assert.deepEqual(await decisionOpenerProblems(page, "b"), [], `${size}: the opener's press area`)
    await ride(page, 37)
    await stopPhaser(page, size)
    const opener = "#dj-pauta-b [data-decision-open]"
    await page.locator(opener).click()
    await page.locator("#dj-pauta-decision-b").waitFor({state: "visible"})
    assert.deepEqual(await decisionPanelProblems(page, "b", opener), [], `${size}: the panel from “Por que aqui?”`)
    if (shots) await page.screenshot({path: `${shots}/decision-${size}.png`})
    await page.keyboard.press("Escape")
    assert.deepEqual(errors, [])
    await context.close()
  }

  // One visible band row. Two band moves ahead of the needle share the lane (which two is this
  // load's remix: the walk reads them from the pauta), so Tab must scroll the same time axis to
  // the other button while the name, beat count and focus stay usable.
  {
    const {context, page} = await booth({width: 1440, height: 865}, 1, 1)
    assert.deepEqual(await fxBankProblems(page, "b"), [], "both lanes fit just below the tall bank")
    await page.setViewportSize({width: 1280, height: 710})
    await loadFromLibrary(page, track, "b")
    await page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")
    await autoLevel(page, "alta")
    await autoOn(page)
    await page.locator("#dj-play-b").click()
    await page.waitForFunction(() => !document.querySelector("#dj-audio-b").paused)
    const lane = page.locator("#dj-pauta-b [data-lane=banda]")
    let ahead = []
    for (const at of [40, 34, 46, 52, 58, 64, 70, 76, 82, 88, 94]) {
      await page.evaluate(s => window.__djEngine.decks.b.seek(s), at)
      await page.waitForTimeout(700)
      ahead = await lane.evaluate(el => [...el.children].filter(chip => ["next", "later"].includes(chip.dataset.state))
        .map(chip => ({id: chip.dataset.id, name: chip.children[0].textContent})))
      if (ahead.length >= 2) break
    }
    assert.ok(ahead.length >= 2, `two band moves ahead of the needle somewhere in the song (${JSON.stringify(ahead)})`)
    // Park the record: on a slow runner a chip that slides on every frame is never still for
    // the pointer, and the click lands after the move's window has closed.
    await page.locator("#dj-play-b").click()
    await page.waitForFunction(() => !window.__djEngine.decks.b.audible())
    const bed = lane.locator(`[data-id="${ahead[0].id}"]`), chop = lane.locator(`[data-id="${ahead[1].id}"]`)
    const chopState = value => page.waitForFunction(([id, value]) =>
      (document.querySelector(`#dj-pauta-b [data-id="${id}"]`).dataset.state === "skipped") === value, [ahead[1].id, value])
    await chop.waitFor()
    assert.equal(await lane.getAttribute("data-rows"), "1")
    await bed.focus()
    // WebKit on macOS uses Option-Tab for all controls with the default keyboard preference.
    await page.keyboard.press(engineName === "webkit" && process.platform === "darwin" ? "Alt+Tab" : "Tab")
    assert.ok(await chop.evaluate(el => el === document.activeElement))
    const accessibleName = await chop.getAttribute("aria-label")
    assert.ok(accessibleName.startsWith(ahead[1].name), accessibleName)
    assert.match(accessibleName, /, em \d+ tempos?, ver decisão$/)
    assert.ok(await chop.evaluate(el => {
      const chip = el.getBoundingClientRect(), lane = el.parentElement.getBoundingClientRect()
      return chip.top >= lane.top - 1 && chip.bottom <= lane.bottom + 1 &&
        el.children[0].scrollWidth <= el.children[0].clientWidth + 1
    }), "the focused chop and its full name are visible")
    await page.keyboard.press("Enter")
    await page.locator("#dj-pauta-b [data-decision-action]").click()
    await chopState(true)
    assert.notEqual(await bed.getAttribute("data-state"), "skipped")
    await chop.click()
    await page.locator("#dj-pauta-b [data-decision-action]").click()
    await chopState(false)
    await context.close()
  }

  // On a 2× screen the upcoming phrase answer has one readable feed entry.
  const {context, page, errors} = await booth({width: 1440, height: 900}, 2)
  await loadFromLibrary(page, track, "b")
  await page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")
  // Leave several beats before the planned capture; Linux WebKit can take a frame to settle a seek.
  await ride(page, 29.5)
  await page.waitForFunction(() => document.getElementById("dj-fxfeed-b").textContent.includes("FX Auto armou Ping-pong"))
  assert.equal(await page.locator("#dj-fxfeed-b").innerText(), "FX Auto armou Ping-pong · “Que o forró não tem hora pra acabar”")
  assert.deepEqual(await fxBankProblems(page, "b"), [], "2×: the chorus answer on the feed")
  assert.equal(await page.locator('#dj-pauta-b .booth-pauta-chip[data-hand="true"]').count(), 0)
  if (shots) await page.locator("#dj-padbank-b").screenshot({path: `${shots}/pauta-2x-feed.png`})
  // The roteiro's names on the wave are 10 CSS px, drawn on a canvas twice as dense: the
  // armed answer's lit plate is 14 CSS px tall (it was 14 device px).
  const ink = await page.locator("#dj-wave-b").evaluate(canvas => {
    const ratio = window.devicePixelRatio
    const band = canvas.getContext("2d").getImageData(0, 0, canvas.width, 19 * ratio)
    const rows = new Set()
    for (let i = 0; i < band.data.length; i += 4) {
      const [r, g, b, a] = band.data.subarray(i, i + 4)
      if (a > 120 && r > 200 && g > 130 && g < 200 && b < 90) rows.add(Math.floor(i / 4 / canvas.width))
    }
    return {ratio, dense: canvas.width / canvas.clientWidth, rows: rows.size}
  })
  assert.equal(ink.ratio, 2)
  assert.equal(Math.round(ink.dense), 2, "the wave's canvas has two pixels per CSS pixel")
  assert.ok(ink.rows >= 24, `the roteiro's names are drawn at 2× (${ink.rows} amber rows)`)
  if (shots) await page.locator("#dj-wave-b").screenshot({path: `${shots}/wave-2x.png`})
  assert.deepEqual(errors, [])
  await context.close()

  // Alta remixes the whole record: beds and cuts under the throws, up to three at once. Along
  // the song, at both screens, the pauta stays whole (nothing clipped, overlapped or cut), the
  // remix's own effects show on it, and the jog names what sounds.
  const remixKinds = ["Varredura", "Jato", "Repete", "Dub", "Queda do grave", "Reverso", "Phaser", "Tremolo"]
  for (const viewport of [{width: 1280, height: 800}, {width: 1440, height: 900}]) {
    const size = `${viewport.width}x${viewport.height}`
    const playing = async () => {
      const alta = await booth(viewport, 1, 4)
      await loadFromLibrary(alta.page, track, "b")
      await alta.page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")
      await autoLevel(alta.page, "alta")
      await autoOn(alta.page)
      await alta.page.locator("#dj-play-b").click()
      await alta.page.waitForFunction(() => !document.querySelector("#dj-audio-b").paused)
      return alta
    }
    const parked = await playing()
    await checkCrowdedVoice(parked.page)
    assert.deepEqual(parked.errors, [])
    await parked.context.close()
    const alta = await playing()
    const seen = new Set()
    let widest = 0
    for (const at of [12, 21, 30, 44, 53, 62, 80, 99]) {
      await alta.page.evaluate(s => window.__djEngine.decks.b.seek(s), at)
      await alta.page.waitForTimeout(700)
      assert.deepEqual(await fxBankProblems(alta.page, "b"), [], `${size}: the Alta pauta at ${at} s`)
      const names = await alta.page.locator("#dj-pauta-b .booth-pauta-chip .booth-pauta-chip-name").allInnerTexts()
      for (const name of names) seen.add(name)
      widest = Math.max(widest, names.length)
      if (shots && (at === 30 || at === 53)) await alta.page.locator("#dj-padbank-b").screenshot({path: `${shots}/pauta-alta-${size}-${at}s.png`})
    }
    assert.ok(remixKinds.filter(name => seen.has(name)).length >= 3, `${size}: the remix effects show on the pauta (${[...seen]})`)
    assert.ok(!seen.has("Picote"), `${size}: Picote never appears in the roteiro`)
    assert.ok(!seen.has("Plateia"), `${size}: the audience pedal stays manual`)
    assert.ok(widest >= 3, `${size}: the pauta held a busy stretch (${widest} chips at once)`)
    if (shots) await alta.page.screenshot({path: `${shots}/booth-alta-${size}.png`})

    // The bandeja: one setting for both decks, tuned while the record plays. Every pedal's
    // name reads whole, the sheet stays inside the window, and a pedal switched off leaves
    // the roteiro at once.
    const sheet = alta.page.locator("#dj-fxsheet")
    await alta.page.locator("#dj-fxsheet-toggle").click()
    assert.ok(await sheet.isVisible(), `${size}: the bandeja opens`)
    const box = await sheet.boundingBox()
    assert.ok(box.y >= 0 && box.y + box.height <= viewport.height + 1, `${size}: the bandeja fits the window (${JSON.stringify(box)})`)
    await sheet.getByRole("tab", {name: "Perfis"}).click()
    await sheet.locator("[data-profile-choice=pulse]").click()
    const score = sheet.locator("[data-score]")
    assert.ok(await score.isVisible(), "the loaded deck has a silent comparison")
    const lanes = score.locator(".fx-score-track")
    await lanes.first().waitFor({state: "visible"})
    assert.equal(await lanes.count(), 2)
    const nextDiff = score.getByRole("button", {name: "Próxima diferença"})
    const readMix = () => alta.page.evaluate(() => [window.__djEngine.snapshot().xfadePos,
      document.documentElement.dataset.fxProfile, localStorage.getItem("beatgrid:fx-auto-settings")])
    await nextDiff.waitFor({state: "visible"})
    const beforeBrowse = await readMix()
    const firstDiff = await score.locator("output").textContent()
    await nextDiff.press("Enter")
    assert.notEqual(await score.locator("output").textContent(), firstDiff)
    assert.ok(await nextDiff.evaluate(el => document.activeElement === el))
    await lanes.last().click({position: {x: 1, y: 5}})
    assert.match(await score.locator("output").textContent(), /· 1\//)
    await lanes.last().press("End")
    const [, last, total] = (await score.locator("output").textContent()).match(/· (\d+)\/(\d+)/)
    assert.equal(last, total)
    assert.deepEqual(await readMix(), beforeBrowse, "browsing differences leaves the mix and profile alone")
    assert.ok(await sheet.locator("[data-profile-desk]").evaluate(el => el.scrollWidth <= el.clientWidth + 1 &&
      el.scrollHeight <= el.clientHeight + 1), size + ": the score and actions fit")
    const fits = await score.evaluate(el => {
      const title = el.querySelector(".fx-score-head strong")
      const saved = title.textContent
      title.textContent = saved.repeat(12)
      const totals = Array.from(el.querySelectorAll(".fx-score-row > span:last-child"))
      const visible = totals.every(total => total.getBoundingClientRect().right <= el.getBoundingClientRect().right + 1)
      title.textContent = saved
      return visible
    })
    assert.ok(fits, size + ": long titles leave both score totals visible")
    if (shots) await alta.page.screenshot({path: `${shots}/profiles-${size}.png`})
    await sheet.getByRole("tab", {name: "Efeitos"}).click()
    const cut = await alta.page.$$eval("#dj-fxsheet .booth-fxpedal-name", els => els.filter(el => el.scrollWidth > el.clientWidth + 1).map(el => el.textContent))
    assert.deepEqual(cut, [], `${size}: every pedal name reads whole`)
    if (shots) await alta.page.screenshot({path: `${shots}/bandeja-${size}.png`})
    const recommended = sheet.locator('[data-pedal="suspensao"] [data-amount="muito"]')
    const normal = sheet.locator('[data-pedal="suspensao"] [data-amount="normal"]')
    assert.equal(await recommended.getAttribute("aria-checked"), "true", `${size}: the recommended frequency is shown`)
    await normal.click()
    assert.equal(await normal.getAttribute("aria-checked"), "true")
    await recommended.click()
    assert.equal(await recommended.getAttribute("aria-checked"), "true")
    const minimum = sheet.locator('[data-pedal="suspensao"] [data-amount="pouco"]')
    await recommended.press("Home")
    assert.equal(await minimum.getAttribute("aria-checked"), "true", size + ": Home tunes the focused pedal")
    assert.ok(await minimum.evaluate(el => el === document.activeElement))
    assert.equal(await sheet.getAttribute("data-save"), "dirty")
    assert.deepEqual(await readMix(), beforeBrowse, size + ": a live edit does not save or move the mixer")
    await minimum.press("End")
    assert.equal(await recommended.getAttribute("aria-checked"), "true", size + ": End restores the recommendation")
    assert.ok(await recommended.evaluate(el => el === document.activeElement))
    assert.deepEqual(await readMix(), beforeBrowse)
    const effectsTab = sheet.getByRole("tab", {name: "Efeitos"})
    const catalogTab = sheet.getByRole("tab", {name: "Catálogo"})
    const crossfader = () => alta.page.evaluate(() => window.__djEngine.snapshot().xfadePos)
    const originalPosition = await crossfader()
    await effectsTab.press("ArrowRight")
    assert.ok(await catalogTab.evaluate(el => el === document.activeElement), `${size}: Right focuses Catálogo`)
    assert.equal(await crossfader(), originalPosition, `${size}: switching tabs keeps the mix in place`)
    assert.equal(await sheet.locator('[data-catalog-row="picote"], [data-pedal="picote"]').count(), 0, `${size}: Picote is retired`)
    assert.ok(await sheet.locator('[data-catalog-row="repete"]').isVisible())
    if (shots) await alta.page.screenshot({path: `${shots}/bandeja-catalogo-${size}.png`})
    await catalogTab.press("ArrowLeft")
    assert.ok(await effectsTab.evaluate(el => el === document.activeElement), `${size}: Left focuses Efeitos`)
    const slider = sheet.locator("[data-mix=atOnce]")
    const originalLimit = await slider.inputValue()
    const atMax = await slider.evaluate(el => el.valueAsNumber === Number(el.max))
    await slider.press(atMax ? "ArrowLeft" : "ArrowRight")
    assert.notEqual(await slider.inputValue(), originalLimit, `${size}: the slider responds to its own arrow`)
    assert.equal(await crossfader(), originalPosition, `${size}: changing a setting keeps the mix in place`)
    await slider.press(atMax ? "ArrowRight" : "ArrowLeft")
    await sheet.locator('[data-pedal="jato"] [role="switch"]').click()
    assert.equal(await levelShown(alta.page), "Alta*", `${size}: the header stars a tuned level`)
    await sheet.locator('[data-pedal="repete"] [data-pedal-name]').click()
    assert.ok(await sheet.locator("[data-sheet-detail]").isVisible(), `${size}: the pedal's detail opens`)
    if (shots) await alta.page.screenshot({path: `${shots}/bandeja-detalhe-${size}.png`})
    await alta.page.keyboard.press("Escape")
    await alta.page.keyboard.press("Escape")
    assert.equal(await sheet.isVisible(), false, `${size}: Escape closes the detail, then the bandeja`)
    for (const at of [12, 30, 53, 80]) {
      await alta.page.evaluate(s => window.__djEngine.decks.b.seek(s), at)
      await alta.page.waitForTimeout(500)
      const names = await alta.page.locator("#dj-pauta-b .booth-pauta-chip .booth-pauta-chip-name").allInnerTexts()
      assert.ok(!names.includes("Jato"), `${size}: Jato switched off leaves the pauta at ${at} s (${names})`)
    }
    // With Baixa the opening 32 beats are free. Ask in the first vocal
    // (12–15 s), cancel once, then cross the measured breath on the same load.
    await autoLevel(alta.page, "baixa")
    await alta.page.locator("#dj-fxsheet-toggle").click()
    await sheet.getByRole("tab", {name: "Perfis"}).click()
    await alta.page.evaluate(() => window.__djEngine.decks.b.seek(11))
    // A predecoded entry can lead the backing media element after a seek.
    await alta.page.waitForFunction(() => window.__djEngine.decks.b.positionMs() >= 12000)
    const header = alta.page.locator(".dj-session-header")
    const initialHeight = (await header.boundingBox()).height
    const opener = alta.page.locator("#dj-fxsheet-toggle")
    const auto = alta.page.locator("#dj-fxauto")
    const initialTarget = await auto.boundingBox()
    const load = await alta.page.evaluate(() => window.__djEngine.decks.b.loadToken)
    await sheet.locator("[data-profile-apply]").click()
    assert.equal(await alta.page.locator("html").getAttribute("data-fx-pending"), "pulse")
    assert.equal((await header.boundingBox()).height, initialHeight, "queuing a profile keeps the decks in place")
    assert.deepEqual(await auto.boundingBox(), initialTarget, "the pending name leaves FX Auto under the pointer")
    assert.match(await opener.getAttribute("aria-description"), /deck B/)
    assert.equal(await opener.evaluate(el => getComputedStyle(el, "::after").height), "2px")
    assert.equal(await alta.page.locator("html").getAttribute("data-fx-profile"), "classic")
    await sheet.locator("[data-profile-cancel]").click()
    assert.equal(await alta.page.locator("html").getAttribute("data-fx-pending"), null)
    assert.equal(await opener.getAttribute("aria-description"), null)
    assert.equal(await opener.evaluate(el => el.style.getPropertyValue("--fx-phrase-progress")), "")
    const apply = sheet.locator("[data-profile-apply]")
    const target = await apply.boundingBox()
    await apply.click()
    assert.deepEqual(await apply.boundingBox(), target, "a second click on Usar must not land on Cancelar")
    if (shots) await alta.page.screenshot({path: `${shots}/pending-${size}.png`})
    await alta.page.waitForFunction(() => document.documentElement.dataset.fxProfile === "pulse", null, {timeout: 12000})
    const after = await alta.page.evaluate(() => {
      const deck = window.__djEngine.decks.b
      return {at: deck.positionMs(), playing: deck.audible(), load: deck.loadToken}
    })
    assert.ok(after.at >= 15000 && after.at < 20400 && after.playing && after.load === load, JSON.stringify(after))
    assert.deepEqual(await auto.boundingBox(), initialTarget, "the handover leaves FX Auto under the pointer")
    assert.equal(await sheet.locator("[data-profile-current]").getAttribute("data-style"), "pulse")
    assert.equal(await sheet.locator("[data-profile-candidate]").getAttribute("data-style"), "classic")
    if (shots) {
      await sheet.locator("[data-profile-choice=psy]").click()
      await sheet.locator("[data-profile-candidate] ul").evaluate(el => Promise.all(el.getAnimations({subtree: true}).map(a => a.finished)))
      await alta.page.screenshot({path: `${shots}/zabumba-${size}.png`})
    }
    assert.deepEqual(alta.errors, [])
    await alta.context.close()
  }

  console.log("booth pauta: empty reasons, tooltips from the levels, next move by clock and by beats, count read, N and Enter skip and restore, focus kept through arming and leaving, no hand duplicate of Auto's moves, two layers and one effect named on the jog, one sounding effect stopped from its panel, the panel at its control on the notebook and the ultrawide, chorus answer in the feed, opaque then gone, 2× wave, Alta's remix whole on the pauta at 1280 and 1440")
} catch (error) {
  console.error(diagnose())
  throw error
} finally {
  await browser.close()
}
