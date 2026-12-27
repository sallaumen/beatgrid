// One-click effects on a playing deck: refused while stopped, armed on the next sung
// line, sounding, then back to rest; a second press cancels. The hardware output stays muted.
import assert from "node:assert/strict"
import {autoLevel, autoOn, levelShown} from "./fx_auto.mjs"
import {muteSpeakers} from "./mute_speakers.mjs"
import {checkStereoLevels} from "./booth_levels.mjs"
import {createRequire} from "node:module"
import {boothState, loadFromLibrary, watchDecks, watchPage} from "./diagnostics.mjs"
import {fxBankProblems} from "./fx_geometry.mjs"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_TRACK: track, BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && track, "Start through the SQL sandbox in booth_throws.exs")
const browser = await webkit.launch()
let diagnose = () => "", page

try {
  page = await browser.newPage({viewport: {width: 1440, height: 900}})
  await page.addInitScript(muteSpeakers)
  diagnose = watchPage(page)
  // The app's own origin, plus its web fonts: the FX row is measured in the real typeface
  // (a wider fallback font on Linux clips labels the booth never clips).
  const fonts = ["https://fonts.googleapis.com", "https://fonts.gstatic.com"]
  await page.route(/^https?:/, route => {
    const origin = new URL(route.request().url()).origin
    return origin === new URL(base).origin || fonts.includes(origin) ? route.continue() : route.abort()
  })
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.goto(new URL("/discotecagem", base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await watchDecks(page)
  await checkStereoLevels(page)
  await loadFromLibrary(page, track, "b")
  await page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")

  const eco = page.locator("#dj-throw-b-eco"), radio = page.locator("#dj-throw-b-radio")
  const state = locator => locator.getAttribute("data-state")
  const until = (id, value) => page.waitForFunction(([id, value]) =>
    document.getElementById(id).dataset.state === value, [id, value], {timeout: 15_000})

  // Docking both crates at full HD gives each pad bank less width than a notebook.
  await page.setViewportSize({width: 1920, height: 1080})
  await page.evaluate(() => document.fonts.ready)
  for (const d of ["a", "b"]) {
    const ping = page.locator(`#dj-throw-${d}-pingpong`)
    await ping.press("ArrowUp")
    const picker = page.locator(`#dj-blocks-${d}`)
    await picker.waitFor()
    const problems = await page.locator(`#dj-throws-${d} button`).evaluateAll(buttons => buttons.filter(button => {
      const {x, y, width, height} = button.getBoundingClientRect()
      const hit = document.elementFromPoint(x + width / 2, y + height / 2)
      return width < 24 || height < 24 || button.scrollWidth > button.clientWidth + 1 || !button.contains(hit)
    }).map(button => button.id || button.dataset.beats))
    assert.deepEqual(problems, [], `deck ${d} keeps the effect names and beat targets whole at 1920px`)
    await page.keyboard.press("Escape")
    await picker.waitFor({state: "hidden"})
  }
  await page.setViewportSize({width: 1440, height: 900})

  await eco.click()
  assert.equal(await state(eco), "refused", "A stopped deck refuses to arm")
  // The reason reads by the pads, where the DJ is looking, then fades.
  const feed = page.locator("#dj-fxfeed-b")
  assert.equal(await feed.innerText(), "Eco voz: toque o deck para armar")
  assert.equal(await feed.getAttribute("data-tone"), "refused")
  assert.ok(await feed.isVisible(), "the feed line sits inside the pad bank")
  if (shots) await page.locator("#dj-padbank-b").screenshot({path: `${shots}/booth-fx-feed.png`})

  await page.locator("#dj-play-b").click()
  await page.waitForFunction(() => !document.querySelector("#dj-audio-b").paused)

  await eco.focus()
  await page.keyboard.press("Space")
  assert.equal(await state(eco), "armed", "The keyboard arms it on the next sung line")
  assert.equal(await eco.getAttribute("aria-pressed"), "true")
  // "Vem dançar comigo" ends ~6.9 s in: just armed, the wait bar has barely started.
  const start = await eco.evaluate(el => Number(el.style.getPropertyValue("--throw-progress") || 0))
  assert.ok(start < 0.2, `the wait bar starts empty (${start})`)
  const ring = () => page.locator("#dj-fxring-b").getAttribute("data-mode")
  await page.waitForFunction(() => document.getElementById("dj-fxring-b").dataset.mode === "count", null, {timeout: 15_000})
  assert.ok(await page.locator("#dj-fxring-b [data-mark][data-on=true]").count() >= 1, "the jog charges toward the word")
  const progress = () => eco.evaluate(el => Number(el.style.getPropertyValue("--throw-progress")))
  const early = await progress()
  // The bar follows the record's clock, and Linux WebKit moves a media element's clock in
  // steps of a decoded block (256 ms for this 8 kHz file): wait for the bar itself to move.
  const filled = await page.waitForFunction(([id, early]) =>
    Number(document.getElementById(id).style.getPropertyValue("--throw-progress")) > early, ["dj-throw-b-eco", early], {timeout: 5_000})
    .then(() => true, () => false)
  const later = await progress()
  assert.ok(filled && early > 0 && later < 1, `the wait bar fills with the record (${early} → ${later})`)
  const shot = async name => {
    if (!shots) return
    await page.locator("#dj-deck-b").screenshot({path: `${shots}/booth-throws-${name}.png`})
    await page.locator("#dj-waves").screenshot({path: `${shots}/booth-throws-${name}-wave.png`})
  }
  await shot("count")
  await until("dj-throw-b-eco", "on")
  // The pad captures the phrase before the return. The ring and the
  // score should report the audible answer together.
  await page.waitForFunction(() => document.getElementById("dj-fxring-b").dataset.mode === "tail" &&
    document.querySelector('#dj-pauta-b [data-id="mao:eco"]')?.dataset.state === "on", null, {timeout: 5_000})
  await page.waitForTimeout(700)
  await shot("echo")
  await until("dj-throw-b-eco", "off")
  assert.equal(await ring(), "idle")

  await page.locator("body").focus()
  await page.keyboard.press("r") // the deck playing gets it: nothing is on air in a free load
  await until("dj-throw-b-radio", "on")
  await page.waitForTimeout(900)
  await shot("radio")
  await radio.click()
  assert.equal(await state(radio), "off", "A second press cancels and opens the filter")
  await page.waitForFunction(() => window.__djEngine.decks.b.hpf.frequency.value < 100)
  await page.waitForFunction(() => window.__djEngine.decks.b.input.gain.value > 0.99)

  // Holding a throw opens its blocks with the suggested one lit; lifting over 8 arms eight beats.
  const blocks = page.locator("#dj-blocks-b")
  const centre = async locator => {
    const box = await locator.boundingBox()
    return [box.x + box.width / 2, box.y + box.height / 2]
  }
  await page.mouse.move(...await centre(radio))
  await page.mouse.down()
  await blocks.waitFor({state: "visible", timeout: 1_000})
  assert.equal(await radio.getAttribute("aria-expanded"), "true")
  assert.equal(await blocks.locator("[data-recommended=true]").count(), 1, "one block is suggested")
  if (shots) await page.locator("#dj-deck-b").screenshot({path: `${shots}/booth-throws-blocks.png`})
  await page.mouse.move(...await centre(blocks.locator('[data-beats="8"]')), {steps: 4})
  await page.mouse.up()
  assert.ok(await blocks.isHidden(), "lifting over a block closes the picker")
  await until("dj-throw-b-radio", "on")
  const beatMs = await page.evaluate(() => 60_000 / window.__djEngine.decks.b.bpm)
  const ringMs = await radio.evaluate(el => parseFloat(el.style.getPropertyValue("--throw-ring")))
  // "on" is reported when the effect is scheduled, 150 ms ahead of the spot and up to 450 ms
  // on a slow clock (the engine re-arms past that), so the ring includes that lead.
  assert.ok(ringMs > 8 * beatMs && ringMs <= 8 * beatMs + 450, `eight beats of radio (${ringMs} ms, beat ${beatMs} ms)`)
  await radio.click()
  assert.equal(await state(radio), "off")
  await page.waitForFunction(() => window.__djEngine.decks.b.input.gain.value > 0.99)

  // WebKit can move focus to the workspace between press and release.
  // Switching from the keyboard to a pointer must still arm the selected block.
  await radio.press("ArrowUp")
  await blocks.locator('[data-beats="8"]').click()
  assert.ok(["armed", "on"].includes(await state(radio)), "the click reached the eight-beat block")
  assert.equal(await radio.getAttribute("data-origin"), "hand")
  await radio.click()
  assert.equal(await state(radio), "off")

  // The second row: Plateia dips the next sung line's voice band, Subida climbs the
  // high-pass to the next phrase downbeat, Ping-pong throws across the ears.
  await page.locator("body").focus()
  await page.evaluate(() => window.__djEngine.decks.b.seek(7.5))
  await page.keyboard.press("p")
  await until("dj-throw-b-plateia", "on")
  await page.waitForFunction(() => window.__djEngine.decks.b.voice.gain.value < -5, null, {timeout: 3_000})
  assert.ok(await page.evaluate(() => window.__djEngine.decks.b.voice.gain.value >= -6.01), "Plateia keeps the sung high point present")
  await page.locator("#dj-throw-b-plateia").click()
  await page.waitForFunction(() => window.__djEngine.decks.b.voice.gain.value > -1)
  // Read the active high-pass while it climbs and the dry gate that takes the beat back.
  const releaseOf = () => page.evaluate(() => new Promise((resolve, reject) => {
    const deck = window.__djEngine.decks.b, started = performance.now()
    let peak = 0
    const read = () => {
      const climb = deck.fx.rack()?.subida
      const hz = climb?.filter.frequency.value ?? 0
      if (climb?.wet.gain.value > 0.9) peak = Math.max(peak, hz)
      if (peak > 600 && climb.dry.gain.value > 0.9) return resolve({atMs: deck.positionMs(), peak})
      if (performance.now() - started > 15_000) return reject(new Error(`no climb and release (peak ${peak} Hz, now ${hz} Hz)`))
      setTimeout(read, 10)
    }
    read()
  }))
  const beat = 500, phrase = 8 * beat, phase = 1_000 // the fixture's 120 BPM, ruler from the intro at 1 s
  await page.keyboard.press("u")
  const byHand = releaseOf()
  await until("dj-throw-b-subida", "on")
  await page.waitForFunction(() => {
    const climb = window.__djEngine.decks.b.fx.rack()?.subida
    return climb?.wet.gain.value > 0.9 && climb.filter.frequency.value > 200
  }, null, {timeout: 6_000})
  if (shots) await shot("subida")
  const hand = await byHand
  const offPhrase = Math.abs(hand.atMs - phase - Math.round((hand.atMs - phase) / phrase) * phrase)
  assert.ok(offPhrase < 300, `by hand the climb releases on a phrase downbeat (${Math.round(hand.atMs)} ms, ${Math.round(offPhrase)} ms off)`)
  await until("dj-throw-b-subida", "off")
  await page.waitForFunction(() => window.__djEngine.decks.b.hpf.frequency.value < 100)
  await page.keyboard.press("g")
  assert.equal(await state(page.locator("#dj-throw-b-pingpong")), "armed")
  await page.locator("#dj-throw-b-pingpong").click()
  assert.equal(await state(page.locator("#dj-throw-b-pingpong")), "off")

  // The next phrase is outside the one-beat loop. Reach the top of the
  // sweep and restore the dry mix without having to let the loop go.
  await page.evaluate(() => window.__djEngine.decks.b.seek(9.1))
  await page.waitForFunction(() => window.__djEngine.decks.b.positionMs() > 9_100)
  const loopBank = page.locator("#dj-padmode-b-loop"), fxBank = page.locator("#dj-padmode-b-fx")
  const loop = page.locator("#dj-loop-b-1")
  await loopBank.click()
  await loop.click()
  await fxBank.click()
  await page.locator("#dj-throw-b-subida").click()
  await releaseOf()
  await until("dj-throw-b-subida", "off")
  assert.equal(await loop.getAttribute("aria-pressed"), "true")
  const quick = page.locator("#dj-quickloop-b")
  assert.equal(await quick.getAttribute("aria-pressed"), "true")
  assert.equal(await quick.getAttribute("aria-label"), "Sair do loop de 1 tempo no deck B")
  await quick.press("Enter")
  assert.equal(await quick.getAttribute("aria-pressed"), "false")
  assert.ok(await page.locator("#dj-quickloop-a").isDisabled(), "no loop on an unloaded deck")

  // Stay on FX while resizing. A rejected double must keep the original loop.
  await page.evaluate(() => window.__djEngine.decks.b.seek(27.1))
  await page.waitForFunction(() => window.__djEngine.decks.b.positionMs() > 27_000)
  const double = page.locator("#dj-loopdouble-b")
  await double.click()
  await double.click()
  await quick.click()
  assert.equal(await quick.getAttribute("aria-label"), "Sair do loop de 4 tempos no deck B")
  await double.click()
  assert.equal(await quick.getAttribute("aria-label"), "Sair do loop de 4 tempos no deck B")
  await page.locator("#dj-loophalf-b").click()
  assert.equal(await quick.getAttribute("aria-label"), "Sair do loop de 2 tempos no deck B")
  assert.equal(await fxBank.getAttribute("aria-selected"), "true")
  await quick.click()
  await loopBank.click()
  await page.locator("#dj-loopctl-b-reloop").click()
  assert.equal(await quick.getAttribute("aria-label"), "Sair do loop de 2 tempos no deck B")
  await quick.click()
  await fxBank.click()

  // Copiloto. Its Subida climbs into the section the roteiro planned (the voice's return at
  // 20 s), which is no phrase downbeat of the ruler: armed from the plan, it releases there
  // and not at 21 s.
  await autoOn(page)
  assert.equal(await page.locator("#dj-fxauto").getAttribute("aria-pressed"), "true")
  await page.evaluate(() => window.__djEngine.decks.b.seek(16.5))
  await page.waitForFunction(() => document.getElementById("dj-throw-b-subida").dataset.state === "armed", null, {timeout: 6_000})
  assert.equal(await page.locator("#dj-throw-b-subida").getAttribute("data-origin"), "auto")
  assert.equal(await page.locator("#dj-fxfeed-b").innerText(), "FX Auto armou Subida · “Luz no salão”")
  assert.equal(await page.locator("#dj-copilot-count-b").textContent(), "0 de 2", "Armed costs nothing yet (Média: the climb into the voice's return, and the room)")
  const planned = await releaseOf()
  assert.ok(Math.abs(planned.atMs - 20_000) < 300,
    `Auto's climb releases on the planned section's first beat (${Math.round(planned.atMs)} ms, peak ${Math.round(planned.peak)} Hz)`)
  await until("dj-throw-b-subida", "off")

  // With the climb over (the room may already be armed beside it: Média stacks two), Auto
  // throws the last sung line's rest in the room by itself.
  await page.waitForFunction(() => document.getElementById("dj-throw-b-salao").dataset.state === "armed", null, {timeout: 6_000})
  assert.equal(await page.locator("#dj-throw-b-salao").getAttribute("data-origin"), "auto")
  // Auto's count reads over the pauta, at every width.
  const played = text => page.waitForFunction(text => document.getElementById("dj-copilot-count-b").textContent === text, text, {timeout: 2_000})
  await played("1 de 2") // the Subida sounded; the room is armed
  await until("dj-throw-b-salao", "on")
  await played("2 de 2") // the count pays for what sounded
  assert.equal(await page.locator("#dj-pauta-b .booth-pauta-tally").innerText(), "FX Auto tocou 2 de 2")
  await page.waitForTimeout(500)
  await shot("room")
  await page.waitForFunction(() => document.getElementById("dj-now-auto-b").innerText === "Salão", null, {timeout: 3_000})

  // The Placar counts only the hand echo that rang to its end in the voice's rest: the
  // cancelled radio and plateia, the climb off the lyric and Auto's room are no lances.
  assert.equal(await page.locator("#dj-placar-badge").innerText(), "+1")
  await page.locator("#dj-placar-toggle").click()
  const placar = page.locator("#dj-placar")
  assert.ok(await placar.isVisible(), "the Placar opens over the booth")
  assert.match(await placar.locator("li").first().innerText(), /\+1[\s\S]*Eco voz no respiro depois da linha “Vem dançar comigo”/)
  assert.equal(await placar.locator("li").count(), 1)
  assert.equal(await placar.locator("[data-placar-bad]").innerText(), "0", "nothing went wrong in this set")
  if (shots) await placar.screenshot({path: `${shots}/booth-placar.png`})
  await page.locator("#dj-placar-toggle").click()
  assert.equal(await placar.isVisible(), false)

  // Sensitivity: one level for both decks, picked in the bandeja and named in the header;
  // the pads say it and the budget follows it.
  const honest = async why => {
    const [used, total] = (await page.locator("#dj-copilot-count-b").textContent()).split(" de ").map(Number)
    assert.ok(Number.isInteger(used) && used <= total, `${why}: ${used}/${total}`)
  }
  assert.equal(await levelShown(page), "Média")
  await autoLevel(page, "baixa")
  assert.equal(await levelShown(page), "Baixa")
  assert.match(await page.locator("#dj-fxfeed-b").innerText(), /^Sensibilidade Baixa · .*até 4 por faixa/)
  await honest("Baixa has no band layer: the Subida that sounded is not in its count")
  await autoLevel(page, "alta")
  assert.equal(await levelShown(page), "Alta")
  assert.match(await page.locator("#dj-fxfeed-b").innerText(), /roteiro desta faixa: \d+ na voz/)
  await honest("Alta never shows more sounded than planned")
  if (shots) await page.locator("#dj-wave-b").screenshot({path: `${shots}/booth-roteiro-wave.png`})

  // The pauta under the pads: the roteiro sliding toward the needle, each move a button.
  // The record is at its last line by now, and how far past it depends on the machine's
  // speed: stop it and put the needle back before the room's word, which sounded, so the
  // pauta holds that move still while it is measured.
  const pauta = page.locator("#dj-pauta-b")
  // A slow machine may already have played it to its end, and then a press would restart it.
  if (!(await page.evaluate(() => document.querySelector("#dj-audio-b").paused))) await page.locator("#dj-play-b").click()
  await page.waitForFunction(() => document.querySelector("#dj-audio-b").paused)
  await page.evaluate(() => window.__djEngine.decks.b.seek(22))
  // A sounding return remains visible through its tail. Wait for the
  // post-seek paint before inspecting the parked chip, not the stale frame.
  await page.waitForFunction(() => {
    const chips = document.querySelectorAll("#dj-pauta-b .booth-pauta-chip")
    return window.__djEngine.decks.b.positionMs() === 22_000 && chips.length > 0 &&
      [...chips].every(el => !["on", "armed"].includes(el.dataset.state))
  })
  if (shots) await page.locator("#dj-padbank-b").screenshot({path: `${shots}/booth-pauta.png`})
  // Taking a move out and bringing it back is checked on a full song in booth_pauta.mjs.
  assert.ok(await pauta.locator(".booth-pauta-chip").first().isVisible())
  const inspectChip = pauta.locator(".booth-pauta-chip").first()
  const inspectedState = await inspectChip.getAttribute("data-state")
  await inspectChip.focus()
  await inspectChip.press("Enter")
  const decision = page.locator("#dj-pauta-decision-b")
  assert.ok(await decision.isVisible())
  assert.match(await decision.locator("[data-decision-title]").innerText(), /Deck B · decisão em \d+:\d{2}/)
  assert.ok((await decision.locator("[data-decision-body]").innerText()).length > 30)
  assert.equal(await inspectChip.getAttribute("data-state"), inspectedState, "reading leaves the parked move alone")
  await decision.locator("[data-decision-close]").press("Escape")
  assert.ok(await decision.isHidden())
  await pauta.locator("[data-decision-open]").click()
  assert.ok(await decision.isVisible(), "an explanation is accessible even without picking a chip")
  await decision.locator("[data-decision-close]").click()

  assert.deepEqual(await fxBankProblems(page, "b"), [], "the bank under Auto at Alta")
  await shot("level")

  // The FX row keeps every label whole on a notebook and on a desktop.
  await page.evaluate(() => document.fonts.ready)
  const typeface = await page.evaluate(() => document.fonts.check("700 10px 'Space Grotesk'"))
  assert.ok(typeface, "Space Grotesk loaded before measuring the FX row")
  for (const width of [1024, 1280, 1440]) {
    await page.setViewportSize({width, height: 800})
    // The browser resizes the lane before the booth's next frame places its chips.
    await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))))
    const clipped = await page.$$eval("#dj-throws-a button, #dj-throws-b button, .booth-loop-strip button",
      buttons => buttons.filter(b => b.scrollWidth > b.clientWidth + 1).map(b => b.id))
    assert.deepEqual(clipped, [], `no clipped FX label at ${width}px`)
    // The feed, the pauta and Auto's count hold at every width too.
    for (const d of ["a", "b"]) assert.deepEqual(await fxBankProblems(page, d), [], `deck ${d.toUpperCase()}'s bank at ${width}px`)
    assert.ok(await page.locator("#dj-copilot-count-b").isVisible(), `Auto's count is on screen at ${width}px`)
    assert.match(await page.locator("#dj-pauta-b .booth-pauta-tally").innerText(), /^FX Auto tocou \d+ de \d+$/)
    if (shots) await page.locator("#dj-padbank-b").screenshot({path: `${shots}/booth-fx-bank-${width}.png`})
    if (shots) await page.locator("#dj-throws-b").screenshot({path: `${shots}/booth-throws-row-${width}.png`})
  }

  if (shots) {
    for (const [width, height] of [[1280, 800], [1440, 900]]) {
      await page.setViewportSize({width, height})
      await page.screenshot({path: `${shots}/booth-fx-pilot-${width}x${height}.png`})
    }
  }

  assert.deepEqual(errors, [])
  console.log("booth throws: refused, armed by keyboard, jog count and tail, radio level restored, eight beats picked by holding, plateia dipped the voice, subida released on a phrase downbeat by hand and on the planned section for Auto, ping-pong armed, copilot armed the room")
} catch (error) {
  console.error(diagnose())
  if (page) console.error(await boothState(page))
  throw error
} finally {
  await browser.close()
}
