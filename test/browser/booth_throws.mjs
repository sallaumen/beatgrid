// One-click effects on a playing deck: refused while stopped, armed on the next sung
// line, sounding, then back to rest; a second press cancels. The master stays at zero.
import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {loadFromLibrary, watchPage} from "./diagnostics.mjs"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_TRACK: track, BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && track, "Start through the SQL sandbox in booth_throws.exs")
const browser = await webkit.launch()
let diagnose = () => ""

try {
  const page = await browser.newPage({viewport: {width: 1440, height: 900}})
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
  await loadFromLibrary(page, track, "b")
  await page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")

  const eco = page.locator("#dj-throw-b-eco"), radio = page.locator("#dj-throw-b-radio")
  const state = locator => locator.getAttribute("data-state")
  const until = (id, value) => page.waitForFunction(([id, value]) =>
    document.getElementById(id).dataset.state === value, [id, value], {timeout: 15_000})

  await eco.click()
  assert.equal(await state(eco), "refused", "A stopped deck refuses to arm")
  // The reason reads by the pads, where the DJ is looking, then fades.
  const feed = page.locator("#dj-fxfeed-b")
  assert.equal(await feed.innerText(), "Eco voz: toque o deck para armar")
  assert.equal(await feed.getAttribute("data-tone"), "refused")
  assert.ok(await feed.isVisible(), "the feed line sits inside the pad bank")
  if (shots) await page.locator("#dj-padbank-b").screenshot({path: `${shots}/booth-fx-feed.png`})

  await page.evaluate(() => window.__djEngine.setMasterLevel(0))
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
  await page.waitForTimeout(300)
  const later = await progress()
  assert.ok(early > 0 && later > early && later < 1, `the wait bar fills with the record (${early} → ${later})`)
  const shot = async name => {
    if (!shots) return
    await page.locator("#dj-deck-b").screenshot({path: `${shots}/booth-throws-${name}.png`})
    await page.locator("#dj-waves").screenshot({path: `${shots}/booth-throws-${name}-wave.png`})
  }
  await shot("count")
  await until("dj-throw-b-eco", "on")
  // The engine reports "on" when it schedules, ~150 ms early; the ring hits on the word itself.
  await page.waitForFunction(() => document.getElementById("dj-fxring-b").dataset.mode === "tail", null, {timeout: 1_000})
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

  // The second row: Plateia dips the next sung line's voice band, Subida climbs the
  // high-pass to the next phrase downbeat, Ping-pong throws across the ears.
  await page.locator("body").focus()
  await page.evaluate(() => window.__djEngine.decks.b.seek(7.5))
  await page.keyboard.press("p")
  await until("dj-throw-b-plateia", "on")
  await page.waitForFunction(() => window.__djEngine.decks.b.voice.gain.value < -10, null, {timeout: 3_000})
  await page.locator("#dj-throw-b-plateia").click()
  await page.waitForFunction(() => window.__djEngine.decks.b.voice.gain.value > -1)
  await page.keyboard.press("u")
  await until("dj-throw-b-subida", "on")
  await page.waitForFunction(() => window.__djEngine.decks.b.hpf.frequency.value > 200, null, {timeout: 6_000})
  if (shots) await shot("subida")
  await until("dj-throw-b-subida", "off")
  await page.waitForFunction(() => window.__djEngine.decks.b.hpf.frequency.value < 100)
  await page.keyboard.press("g")
  assert.equal(await state(page.locator("#dj-throw-b-pingpong")), "armed")
  await page.locator("#dj-throw-b-pingpong").click()
  assert.equal(await state(page.locator("#dj-throw-b-pingpong")), "off")

  // Copiloto: past the first 16 bars it arms the last sung line's rest in the room by itself.
  await page.locator("#dj-copilot-b").click()
  assert.equal(await page.locator("#dj-copilot-b").getAttribute("aria-pressed"), "true")
  await page.evaluate(() => window.__djEngine.decks.b.seek(19.4))
  await page.waitForFunction(() => document.getElementById("dj-throw-b-salao").dataset.state === "armed", null, {timeout: 6_000})
  assert.equal(await page.locator("#dj-throw-b-salao").getAttribute("data-origin"), "auto")
  assert.equal(await page.locator("#dj-copilot-count-b").textContent(), "0/2", "Armed costs nothing yet (Média: a climb into the voice's return, already behind the needle, and this room)")
  await until("dj-throw-b-salao", "on")
  assert.equal(await page.locator("#dj-copilot-count-b").textContent(), "1/2", "The count pays for what sounded")
  await page.waitForTimeout(500)
  await shot("room")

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

  // Sensitivity: one level for both decks, said by the pads, and the budget follows it.
  const level = page.locator("#dj-autolevel-b [data-level-value]")
  assert.equal(await level.innerText(), "Média")
  await page.locator("#dj-autolevel-b").click()
  assert.equal(await level.innerText(), "Alta")
  assert.equal(await page.locator("#dj-autolevel-a [data-level-value]").innerText(), "Alta")
  assert.match(await page.locator("#dj-copilot-count-b").textContent(), /^1\/[2-9]$/, "Alta plans more for the same record")
  assert.match(await page.locator("#dj-fxfeed-b").innerText(), /roteiro desta faixa: \d+ na voz/)
  if (shots) await page.locator("#dj-wave-b").screenshot({path: `${shots}/booth-roteiro-wave.png`})

  // The pauta under the pads: the roteiro sliding toward the needle, each move a button.
  const pauta = page.locator("#dj-pauta-b")
  await page.waitForFunction(() => document.querySelectorAll("#dj-pauta-b .booth-pauta-chip").length > 0)
  if (shots) await page.locator("#dj-padbank-b").screenshot({path: `${shots}/booth-pauta.png`})
  const open = pauta.locator(".booth-pauta-chip:not([disabled])").first()
  if (await open.count()) {
    await open.click()
    await page.waitForFunction(() => document.querySelector("#dj-pauta-b .booth-pauta-chip[data-state=skipped]"))
    assert.match(await page.locator("#dj-fxfeed-b").innerText(), /saiu do roteiro$/)
  }
  await shot("level")

  // The FX row keeps every label whole on a notebook and on a desktop.
  await page.evaluate(() => document.fonts.ready)
  const typeface = await page.evaluate(() => document.fonts.check("700 10px 'Space Grotesk'"))
  assert.ok(typeface, "Space Grotesk loaded before measuring the FX row")
  for (const width of [1024, 1280, 1440]) {
    await page.setViewportSize({width, height: 800})
    const clipped = await page.$$eval("#dj-throws-a button, #dj-throws-b button",
      buttons => buttons.filter(b => b.scrollWidth > b.clientWidth + 1).map(b => b.id))
    assert.deepEqual(clipped, [], `no clipped FX label at ${width}px`)
    if (shots) await page.locator("#dj-throws-b").screenshot({path: `${shots}/booth-throws-row-${width}.png`})
  }

  assert.deepEqual(errors, [])
  console.log("booth throws: refused, armed by keyboard, jog count and tail, radio level restored, eight beats picked by holding, plateia dipped the voice, subida climbed and snapped open, ping-pong armed, copilot armed the room")
} catch (error) {
  console.error(diagnose())
  throw error
} finally {
  await browser.close()
}
