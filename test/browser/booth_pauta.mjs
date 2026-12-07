// The effects bank as a pedal score, on a real-length song at Média: the next move read
// standing still, chips that never clip or overlap, the feed, Auto's count, the legenda
// no jog, the skip key, and the roteiro on a 2× wave. The hardware output stays muted.
import assert from "node:assert/strict"
import {autoLevel, autoOn, levelShown} from "./fx_auto.mjs"
import {muteSpeakers} from "./mute_speakers.mjs"
import {createRequire} from "node:module"
import {loadFromLibrary, watchPage} from "./diagnostics.mjs"
import {fxBankProblems} from "./fx_geometry.mjs"

const require = createRequire(import.meta.url)
const engineName = process.env.BEATGRID_BROWSER || "webkit"
const engine = require(process.env.PLAYWRIGHT_MODULE || "playwright")[engineName]
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_TRACK: track, BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && track, "Start through the SQL sandbox in booth_pauta.exs")
const browser = await engine.launch()
let diagnose = () => ""
// TEMPORARY DEBUG
const debugDir = process.env.BEATGRID_TRACE_DIR, live = new Set()
async function dump(page, name, extra = {}) {
  const state = await page.evaluate(() => {
    const el = document.getElementById("dj-audio-b"), deck = window.__djEngine.decks.b
    const box = n => { const r = n.getBoundingClientRect(); return [r.x, r.y, r.width, r.height].map(Math.round) }
    return {paused: el.paused, readyState: el.readyState, seeking: el.seeking, currentTime: el.currentTime, error: el.error && el.error.message,
      entry: !!deck.entry, audible: deck.audible(), wantsPlayback: deck.wantsPlayback, playPending: deck.playPending,
      pendingSeek: deck._pendingSeekMs, positionMs: deck.positionMs(), ctx: deck.ctx.state,
      focus: document.activeElement?.id || document.activeElement?.dataset?.id || document.activeElement?.tagName,
      popover: document.querySelector("#dj-pauta-decision-b").matches(":popover-open"),
      panel: document.querySelector("#dj-pauta-decision-b").innerText,
      actionHidden: document.querySelector("#dj-pauta-b [data-decision-action]").hidden,
      chips: [...document.querySelectorAll("#dj-pauta-b .booth-pauta-chip")].map(c => ({id: c.dataset.id, lane: c.parentElement.dataset.lane,
        state: c.dataset.state, row: c.dataset.row, label: c.getAttribute("aria-label"), box: box(c)})),
      events: window.__mediaLog}
  }).catch(error => ({error: String(error)}))
  console.log(`DEBUG ${name} ${process.platform} ${JSON.stringify({...extra, ...state, chips: undefined, events: undefined})}`)
  if (!debugDir) return
  const {writeFileSync} = await import("node:fs")
  writeFileSync(`${debugDir}/${name}.json`, JSON.stringify({...extra, ...state}, null, 1))
  await page.screenshot({path: `${debugDir}/${name}.png`}).catch(() => {})
}

async function booth(viewport, deviceScaleFactor = 1, seed = 5) {
  const context = await browser.newContext({viewport, deviceScaleFactor})
  if (debugDir) await context.tracing.start({screenshots: true, snapshots: true})
  const page = await context.newPage()
  live.add(page)
  context.on("close", () => live.delete(page))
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
  await autoOn(page)
  await page.locator("#dj-play-b").click()
  await page.waitForFunction(() => !document.querySelector("#dj-audio-b").paused)
  await page.evaluate(s => window.__djEngine.decks.b.seek(s), seconds)
}

// Park between two answering phrases so the keyboard
// and pointer act on the same planned move even when the runner is busy.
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
  await play.click()
  await page.waitForFunction(() => !document.getElementById("dj-audio-b").paused, null, {timeout: 5_000})
}

try {
  // TEMPORARY DEBUG: the Alta entry over and over, to catch the resume that stays paused.
  for (let round = 0; round < Number(process.env.BEATGRID_DEBUG_LOOP || 0); round++) {
    const alta = await booth(round % 2 ? {width: 1440, height: 900} : {width: 1280, height: 800}, 1, 4)
    await alta.page.evaluate(() => {
      window.__mediaLog = []
      const log = text => window.__mediaLog.push(`${Math.round(performance.now())} ${text}`)
      const el = document.getElementById("dj-audio-b"), engine = window.__djEngine, deck = engine.decks.b
      const brief = () => `entry=${!!deck.entry} audible=${deck.audible()} pending=${deck.playPending} wants=${deck.wantsPlayback} rs=${el.readyState} paused=${el.paused} seeking=${el.seeking} t=${el.currentTime.toFixed(2)} pos=${deck.positionMs()} resumeRec=${deck.resumeFromRecording} cue=${deck.cueState} pendSeek=${deck._pendingSeekMs} cued=${deck._cued}`
      for (const name of ["play", "playing", "pause", "seeking", "seeked", "waiting", "stalled", "canplay", "error", "emptied", "abort", "ended"]) {
        el.addEventListener(name, () => log(`${name} ${brief()}`))
      }
      const playPause = engine.playPause
      engine.playPause = function (d) {
        log(`playPause> ${brief()}`)
        const out = playPause.call(this, d)
        log(`playPause< ${brief()}`)
        return out
      }
      document.getElementById("dj-play-b").addEventListener("click", e => log(`click trusted=${e.isTrusted}`), true)
    })
    await loadFromLibrary(alta.page, track, "b")
    await alta.page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")
    await autoLevel(alta.page, "alta")
    await autoOn(alta.page)
    await alta.page.locator("#dj-play-b").click()
    await alta.page.waitForFunction(() => !document.querySelector("#dj-audio-b").paused)
    const ok = await checkCrowdedVoice(alta.page).then(() => true, async error => {
      await dump(alta.page, `loop-${round}-failed`, {message: String(error.message).slice(0, 200)})
      console.log(`DEBUG loop ${round} events\n` + (await alta.page.evaluate(() => window.__mediaLog)).join("\n"))
      await alta.page.context().tracing.stop({path: `${debugDir}/loop-${round}.zip`}).catch(() => {})
      return false
    })
    console.log(`DEBUG loop ${round} ${ok ? "ok" : "FAILED"}`)
    await alta.context.close()
  }
  if (process.env.BEATGRID_DEBUG_LOOP) process.exit(0)
  for (const viewport of [{width: 1440, height: 900}, {width: 1280, height: 800}, {width: 2560, height: 1080}]) {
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
    await page.waitForFunction(() => /^Auto desligado/.test(document.querySelector("#dj-pauta-b [data-pauta-empty]").textContent))
    assert.match(await empty.innerText(), /^Auto desligado: o roteiro desta faixa tem \d+ efeitos\.$/)
    assert.deepEqual(await sound(), [], `${size}: the bank with Auto off`)

    // FX Auto's title is the level's own description.
    assert.match(await page.locator("#dj-fxauto").getAttribute("title"), /^Auto desligado nos dois decks\. Sensibilidade Média com 1 ajuste seu: Até 10/)

    // 14 s in, at Média: the first move is the echo on “E a noite inteira era nossa” (27 s),
    // still beyond the window, so the pauta names it by the clock.
    await ride(page, 14)
    const next = pauta.locator("[data-pauta-next]")
    await page.waitForFunction(() => document.querySelector("#dj-pauta-b [data-pauta-empty]").textContent === "Nada nos próximos 16 tempos.")
    assert.match(await next.innerText(), /^PRÓXIMO\s+Eco voz\s+em 0:27\s+“E a noite inteira era nossa”$/i)
    assert.match(await page.locator("#dj-fxauto").getAttribute("title"), /^Auto ligado nos dois decks\. Sensibilidade Média com 1 ajuste seu: Até 10/)
    await page.waitForFunction(() => /^0 de \d+$/.test(document.getElementById("dj-copilot-count-b").textContent))
    const total = Number((await count.innerText()).split(" de ")[1])
    assert.ok(total > 0 && total <= 10, `Média respects the song budget (${total})`)
    assert.ok(await count.isVisible(), "Auto's count reads over the pauta at this width")
    assert.equal(await pauta.locator(".booth-pauta-tally").innerText(), `Auto tocou 0 de ${total}`)
    assert.deepEqual(await sound(), [], `${size}: nothing in the window`)

    // Only the voice answer is due before the chorus.
    await page.evaluate(() => window.__djEngine.decks.b.seek(17.5))
    const echo = pauta.locator('.booth-pauta-chip[data-id="voz@3"]')
    await chipState("voz@3", "next")
    assert.equal(await pauta.locator('[data-id="subida@28800"]').count(), 0)
    const [name, beats, line] = await parts(echo)
    assert.equal(name, "Eco voz")
    assert.match(beats, /^1\d$/)
    assert.equal(line, "“E a noite inteira era nossa”")
    assert.match(await next.innerText(), /^PRÓXIMO\s+Eco voz\s+em 1\d tempos\s+“E a noite inteira era nossa”$/i)
    assert.deepEqual(await sound(), [], `${size}: the next moves on the pauta`)

    // N takes the next move out; N again brings it back before the needle gets there.
    await page.locator("body").focus()
    await page.keyboard.press("n")
    await chipState("voz@3", "skipped")
    assert.deepEqual((await parts(echo)).slice(1), ["", "fora do roteiro"])
    assert.equal(await feed.innerText(), "Eco voz em “E a noite inteira era nossa” saiu do roteiro")
    await page.waitForFunction(total => document.getElementById("dj-copilot-count-b").textContent === `0 de ${total - 1}`, total)
    await page.keyboard.press("n")
    await chipState("voz@3", "next")
    await page.waitForFunction(total => document.getElementById("dj-copilot-count-b").textContent === `0 de ${total}`, total)

    // The keyboard takes the echo out and brings it back, and the focus never leaves the chip.
    await echo.focus()
    await page.keyboard.press("Enter")
    const panel = page.locator("#dj-pauta-decision-b")
    await panel.waitFor({state: "visible"})
    assert.match(await panel.innerText(), /respiro medido/)
    assert.notEqual(await echo.getAttribute("data-state"), "skipped", "opening explains without touching the score")
    await panel.getByRole("button", {name: "Retirar do roteiro"}).press("Enter")
    await chipState("voz@3", "skipped")
    assert.equal(await feed.innerText(), "Eco voz em “E a noite inteira era nossa” saiu do roteiro")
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
    await chipState("voz@3", "next")
    assert.match(await feed.innerText(), /voltou ao roteiro$/)

    // Auto arms the echo: its chip stops being a button but keeps the focus it had, and
    // Auto's own move is never doubled as a hand's chip.
    await until("dj-throw-b-eco", "armed")
    await chipState("voz@3", "armed")
    assert.equal(await echo.getAttribute("aria-haspopup"), "dialog")
    assert.equal(await echo.evaluate(el => el.disabled), false, "aria-disabled, not disabled")
    assert.ok(await echo.evaluate(el => document.activeElement === el), "the armed chip kept the focus")
    assert.deepEqual((await parts(echo)).slice(2), ["armado"])
    await page.keyboard.press("Enter")
    assert.ok(await panel.locator("[data-decision-action]").isHidden())
    await panel.getByRole("button", {name: "Fechar"}).click()
    assert.equal(await echo.getAttribute("data-state"), "armed", "an armed move is cancelled on its pad")
    assert.equal(await feed.innerText(), "Auto armou Eco voz · “E a noite inteira era nossa”")
    assert.equal(await pauta.locator('.booth-pauta-chip[data-hand="true"]').count(), 0)
    await shot("armed")

    // The first answer reaches the rest before the hook with the band untouched.
    const caption = page.locator("#dj-fxcaption-b")
    await until("dj-throw-b-eco", "on")
    await chipState("voz@3", "on")
    await page.waitForFunction(() => document.querySelector("#dj-fxcaption-b [data-caption-voz]").textContent === "Eco voz")
    assert.deepEqual(await parts(caption), ["Eco voz", ""])
    assert.deepEqual((await parts(echo)).slice(2), ["soando"])
    await page.waitForFunction(total => document.getElementById("dj-copilot-count-b").textContent === `1 de ${total}`, total)
    assert.equal(await pauta.locator('.booth-pauta-chip[data-hand="true"]').count(), 0)
    assert.deepEqual(await sound(), [], `${size}: the chorus answer`)
    await shot("sounding")
    await until("dj-throw-b-eco", "off")
    await caption.waitFor({state: "hidden", timeout: 5_000})

    // The focused chip leaves the pauta two beats after its word: the focus goes on, not to the page.
    await page.waitForFunction(() => !document.querySelector('#dj-pauta-b [data-id="voz@3"]'), null, {timeout: 8_000})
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

    // The feed leaves at once, never half-faded: opaque while shown, then not painted.
    await page.waitForFunction(() => document.getElementById("dj-fxfeed-b").dataset.show === "false", null, {timeout: 12_000})
    assert.deepEqual(await feed.evaluate(el => [getComputedStyle(el).opacity, getComputedStyle(el).visibility]), ["1", "hidden"])
    assert.deepEqual(await sound(), [], `${size}: after the feed left`)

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
    // Park the record: a chip that slides every frame is never still for the pointer on a slow
    // runner, and the click would land after the move's window had closed.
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
    assert.ok((await chop.getAttribute("aria-label")).startsWith(`${ahead[1].name}, em `), await chop.getAttribute("aria-label"))
    assert.ok(await chop.evaluate(el => {
      const chip = el.getBoundingClientRect(), lane = el.parentElement.getBoundingClientRect()
      return chip.top >= lane.top - 1 && chip.bottom <= lane.bottom + 1 &&
        el.children[0].scrollWidth <= el.children[0].clientWidth + 1
    }), "the focused chop and its full name are visible")
    await page.keyboard.press("Enter")
    await dump(page, "band-after-enter", {ahead})
    await page.locator("#dj-pauta-b [data-decision-action]").click({timeout: 5_000})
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
  await ride(page, 24.2)
  await page.waitForFunction(() => document.getElementById("dj-fxfeed-b").textContent.includes("Auto armou Eco voz"))
  assert.equal(await page.locator("#dj-fxfeed-b").innerText(), "Auto armou Eco voz · “E a noite inteira era nossa”")
  assert.deepEqual(await fxBankProblems(page, "b"), [], "2×: the chorus answer on the feed")
  assert.equal(await page.locator('#dj-pauta-b .booth-pauta-chip[data-hand="true"]').count(), 0)
  if (shots) await page.locator("#dj-padbank-b").screenshot({path: `${shots}/pauta-2x-feed.png`})
  // The roteiro's names on the wave are 10 CSS px, drawn on a canvas twice as dense: the
  // armed echo's lit plate is 14 CSS px tall (it was 14 device px).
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
  const remixKinds = ["Varredura", "Jato", "Picote", "Repete", "Dub", "Queda", "Reverso", "Phaser"]
  for (const viewport of [{width: 1280, height: 800}, {width: 1440, height: 900}]) {
    const size = `${viewport.width}x${viewport.height}`
    const alta = await booth(viewport, 1, 4)
    await loadFromLibrary(alta.page, track, "b")
    await alta.page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")
    await autoLevel(alta.page, "alta")
    await autoOn(alta.page)
    await alta.page.locator("#dj-play-b").click()
    await alta.page.waitForFunction(() => !document.querySelector("#dj-audio-b").paused)
    await checkCrowdedVoice(alta.page)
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
    const cut = await alta.page.$$eval("#dj-fxsheet .booth-fxpedal-name", els => els.filter(el => el.scrollWidth > el.clientWidth + 1).map(el => el.textContent))
    assert.deepEqual(cut, [], `${size}: every pedal name reads whole`)
    if (shots) await alta.page.screenshot({path: `${shots}/bandeja-${size}.png`})
    const effectsTab = sheet.getByRole("tab", {name: "Efeitos"})
    const catalogTab = sheet.getByRole("tab", {name: "Catálogo"})
    const crossfader = () => alta.page.evaluate(() => window.__djEngine.snapshot().xfadePos)
    const originalPosition = await crossfader()
    await effectsTab.press("ArrowRight")
    assert.ok(await catalogTab.evaluate(el => el === document.activeElement), `${size}: Right focuses Catálogo`)
    assert.equal(await crossfader(), originalPosition, `${size}: switching tabs keeps the mix in place`)
    assert.ok(await sheet.locator('[data-catalog-row="picote"]').isVisible(), `${size}: the catálogo lists Picote`)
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
    await sheet.locator('[data-pedal="picote"] [data-pedal-name]').click()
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
    assert.deepEqual(alta.errors, [])
    await alta.context.close()
  }

  console.log("booth pauta: empty reasons, tooltips from the levels, next move by clock and by beats, count read, N and Enter skip and restore, focus kept through arming and leaving, no hand duplicate of Auto's moves, two layers and one effect named on the jog, chorus answer in the feed, opaque then gone, 2× wave, Alta's remix whole on the pauta at 1280 and 1440")
} catch (error) {
  let n = 0
  for (const page of live) {
    await dump(page, `failure-${n}`, {message: String(error.message).slice(0, 300)})
    await page.context().tracing.stop({path: `${debugDir}/failure-${n++}.zip`}).catch(() => {})
  }
  console.error(diagnose())
  throw error
} finally {
  await browser.close()
}
