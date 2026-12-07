// The Placar over a short set: a hand throw scores only once it has rung out, a cancelled
// throw and Auto's move score nothing, a measured transition is a lance, and the panel
// reads whole at notebook and desktop sizes. The program is measured at its real level, so
// the master cannot be at zero: instead no node is ever connected to the speakers.
import assert from "node:assert/strict"
import {autoLevel, autoOn, levelShown} from "./fx_auto.mjs"
import {createRequire} from "node:module"
import {muteSpeakers} from "./mute_speakers.mjs"
import {boothState, loadFromLibrary, watchDecks, watchPage} from "./diagnostics.mjs"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_TRACK: track, BEATGRID_FIXTURE_NEXT: next, BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && track && next, "Start through the SQL sandbox in booth_placar.exs")
const browser = await webkit.launch()
let diagnose = () => "", page

try {
  page = await browser.newPage({viewport: {width: 1280, height: 800}})
  diagnose = watchPage(page)
  const fonts = ["https://fonts.googleapis.com", "https://fonts.gstatic.com"]
  await page.route(/^https?:/, route => {
    const origin = new URL(route.request().url()).origin
    return origin === new URL(base).origin || fonts.includes(origin) ? route.continue() : route.abort()
  })
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.addInitScript(muteSpeakers)
  // A session left behind by an older build: a lance without a time, one of an unknown kind.
  await page.addInitScript(() => {
    if (sessionStorage.getItem("beatgrid:placar")) return
    sessionStorage.setItem("beatgrid:placar", JSON.stringify({startedAt: null, lances: [
      {source: "Efeito", points: 1, reason: "sem hora", where: "x"},
      {source: "Nota", points: 9, reason: "tipo desconhecido", where: "x", at: 1}]}))
  })
  await page.goto(new URL("/discotecagem", base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await watchDecks(page)
  const badge = page.locator("#dj-placar-badge"), placar = page.locator("#dj-placar")
  assert.equal(await badge.innerText(), "0", "the corrupt session was dropped, not thrown on")
  assert.deepEqual(errors, [])

  const emptySet = placar.locator("[data-placar-empty]"), emptyFilter = placar.locator("[data-placar-filter-empty]")
  await page.locator("#dj-placar-toggle").click()
  assert.match(await emptySet.innerText(), /^Nenhum lance ainda\./)
  assert.ok(await emptySet.isVisible())
  assert.equal(await emptyFilter.isVisible(), false)
  await page.locator("#dj-placar-toggle").click()

  await loadFromLibrary(page, track, "a")
  await loadFromLibrary(page, next, "b")
  for (const d of ["a", "b"]) {
    await page.waitForFunction(d => document.querySelector(`#dj-media-status-${d}`).dataset.state === "ready", d)
  }
  assert.ok(await page.evaluate(() => window.__toSpeakers) >= 1, "the booth's output was caught before the speakers")
  const startedAt = Date.now()
  await page.locator("#dj-play-a").click()
  await page.waitForFunction(() => !document.querySelector("#dj-audio-a").paused)
  const until = (kind, value) => page.waitForFunction(([id, value]) =>
    document.getElementById(id).dataset.state === value, [`dj-throw-a-${kind}`, value], {timeout: 20_000})

  // A hand echo on "Vem dançar comigo" (the voice rests 2 s after it).
  await page.locator("#dj-throw-a-eco").click()
  await until("eco", "on")
  assert.equal(await badge.innerText(), "0", "sounding is not yet a lance: it can still be cancelled")
  await until("eco", "off")
  assert.equal(await badge.innerText(), "+1", "the echo rang to its end in the voice's rest")

  // A hand radio toward "Olha pro céu", cancelled while it sounds.
  await page.locator("#dj-throw-a-radio").click()
  await until("radio", "on")
  await page.locator("#dj-throw-a-radio").click()
  await until("radio", "off")

  // Auto throws the room on the last line by itself, and it rings out.
  await autoOn(page)
  await page.evaluate(() => window.__djEngine.decks.a.seek(19.4))
  await until("salao", "armed")
  assert.equal(await page.locator("#dj-throw-a-salao").getAttribute("data-origin"), "auto")
  await until("salao", "on")
  await until("salao", "off")
  assert.equal(await badge.innerText(), "+1", "neither the cancelled radio nor Auto's room is the DJ's lance")

  // A cut into the other deck: the passage is measured on the program and becomes a lance.
  const cut = page.locator('#dj-transitions [data-dj-fire="cut"]')
  await cut.waitFor({state: "attached"})
  await page.waitForFunction(() => !document.querySelector('#dj-transitions [data-dj-fire="cut"]').disabled)
  await cut.evaluate(button => button.click())
  await page.waitForFunction(() => !document.querySelector("#dj-audio-b").paused)
  const stored = () => page.evaluate(() => JSON.parse(sessionStorage.getItem("beatgrid:placar")))
  await page.waitForFunction(() => JSON.parse(sessionStorage.getItem("beatgrid:placar")).lances.length === 2, null, {timeout: 30_000})
  const state = await stored()
  const [effect, passage] = state.lances
  // The stamp is where the echo opened to catch the words it repeats: before the voice stops at 6.9 s.
  assert.deepEqual([effect.source, effect.points, effect.reason, effect.where],
    ["Efeito", 1, "Eco voz no respiro depois da linha “Vem dançar comigo”", "Cantada 0:05"])
  assert.deepEqual([passage.source, passage.points], ["Volume", -1], `cutting into a record 18 dB quieter is a level drop (${JSON.stringify(passage)})`)
  assert.match(passage.reason, /^Entrada \d+(,\d)? dB abaixo$/)
  assert.equal(passage.where, "Cantada → Seguinte")
  // The minutes are time on air: more than nothing, never more than the clock since the first play.
  assert.ok(state.airMs > 5_000 && state.airMs <= Date.now() - startedAt, `on air ${state.airMs} ms`)

  await page.evaluate(() => document.fonts.ready)
  const sign = n => (n > 0 ? "+" : "−") + Math.abs(n)
  for (const [width, height] of [[1280, 800], [1440, 900]]) {
    await page.setViewportSize({width, height})
    await page.locator("#dj-placar-toggle").click()
    assert.ok(await placar.isVisible(), "the Placar opens over the booth")
    const rows = placar.locator("li")
    assert.equal(await rows.count(), 2, "one hand throw and one transition: nothing else happened by the DJ's hand")
    assert.match(await rows.nth(0).innerText(), new RegExp(`${sign(passage.points).replace("+", "\\+")}[\\s\\S]*${passage.source}[\\s\\S]*Cantada → Seguinte`))
    assert.match(await rows.nth(1).innerText(), /\+1[\s\S]*Eco voz no respiro depois da linha “Vem dançar comigo”[\s\S]*Efeito[\s\S]*Cantada 0:05/)
    assert.doesNotMatch(await placar.innerText(), /Auto\)|Salão|Rádio|\bnota\b/i, "no Auto move, no cancelled throw, and a lance is never a nota")
    assert.equal(await placar.locator("[data-placar-saldo]").innerText(), sign(1 + passage.points).replace(/^.0$/, "0"))
    assert.match(await placar.locator("[data-placar-air]").innerText(), /^0:[0-5]\d$/, "time on air, under a minute of it")
    assert.equal(await placar.locator("[data-placar-rate]").innerText(), "—", "no rate before a whole minute on air")
    assert.match(await placar.locator("[data-placar-criteria]").innerText(), /efeito à mão que soou até o fim na letra \+1\. Auto e efeito cancelado não pontuam\.$/)

    // Geometry and type: inside the window under its button, nothing clipped, measurements in mono.
    const measured = await page.evaluate(() => {
      const panel = document.getElementById("dj-placar"), box = panel.getBoundingClientRect()
      const type = selector => {
        const style = getComputedStyle(panel.querySelector(selector))
        return {family: style.fontFamily, size: style.fontSize}
      }
      const tokens = getComputedStyle(document.documentElement)
      const probe = Object.assign(document.createElement("i"), {style: "color: var(--green)"})
      panel.append(probe)
      const green = getComputedStyle(probe).color
      probe.remove()
      return {box: {left: box.left, right: box.right, top: box.top, bottom: box.bottom},
        toggleBottom: document.getElementById("dj-placar-toggle").getBoundingClientRect().bottom,
        heading: tokens.getPropertyValue("--text-heading").trim(), green,
        saldo: type("[data-placar-saldo]"), rate: type("[data-placar-rate]"), air: type("[data-placar-air]"),
        points: type("li [data-points]"), time: type("li time"),
        goodColor: getComputedStyle(panel.querySelector("li:last-child [data-points]")).color,
        clipped: [...panel.querySelectorAll("li [data-reason], footer p, dd, h3")].filter(el => el.scrollWidth > el.clientWidth + 1).map(el => el.textContent),
        path: panel.querySelector("[data-placar-line]").getAttribute("d")}
    })
    const {box} = measured
    assert.ok(box.left >= 0 && box.right <= width && box.bottom <= height, `the panel fits the ${width}×${height} window (${JSON.stringify(box)})`)
    assert.ok(box.top >= measured.toggleBottom, "it hangs under its own button, which stays in reach")
    for (const key of ["saldo", "rate", "air", "points", "time"]) assert.match(measured[key].family, /IBM Plex Mono/, `${key} is a measurement: mono`)
    assert.equal(measured.heading, "18px")
    assert.equal(measured.saldo.size, "18px", "totals on the heading step, not the page-title one")
    assert.equal(measured.rate.size, "18px")
    assert.equal(measured.goodColor, measured.green, "a good lance wears the green token")
    assert.deepEqual(measured.clipped, [], "no text is cut")
    assert.match(measured.path, /^M0\.0 .*L600\.0 /, "the saldo line spans the set")
    if (shots) {
      await page.screenshot({path: `${shots}/placar-open-${width}x${height}.png`})
      await placar.screenshot({path: `${shots}/placar-panel-${width}x${height}.png`})
    }
    const silence = placar.getByRole("button", {name: "Silêncio", exact: true})
    await silence.press("Enter")
    assert.equal(await rows.count(), 0)
    assert.ok(await emptyFilter.isVisible())
    assert.match(await emptyFilter.innerText(), /Nenhum lance neste filtro/)
    assert.equal(await emptySet.isVisible(), false)
    assert.equal(await silence.getAttribute("aria-pressed"), "true")
    assert.ok(await silence.evaluate(el => document.activeElement === el && el.matches(":focus-visible")))

    const effectFilter = placar.getByRole("button", {name: "Efeito", exact: true})
    await effectFilter.press("Enter")
    assert.equal(await rows.count(), 1)
    assert.match(await rows.innerText(), /Eco voz/)
    assert.equal(await emptyFilter.isVisible(), false)
    await placar.getByRole("button", {name: "Todos", exact: true}).press("Enter")
    assert.equal(await rows.count(), 2)
    await page.locator("#dj-placar-toggle").click()
    assert.equal(await placar.isVisible(), false)
  }

  // The head's clock is the set on air: it runs while a deck plays and holds when none does.
  await page.locator("#dj-placar-toggle").click()
  const onAir = async () => {
    const [m, sec] = (await placar.locator("[data-placar-air]").innerText()).split(":").map(Number)
    return m * 60 + sec
  }
  const playing = await onAir()
  await page.waitForTimeout(2_500)
  const later = await onAir()
  assert.ok(later >= playing + 2 && later <= playing + 3, `two and a half seconds of set on air (${playing} → ${later})`)
  // Deck B keeps turning for a pre-listen behind the closed channel.
  await page.evaluate(() => {
    window.__djEngine.togglePfl("b")
    window.__djEngine.setCrossfader(0)
  })
  await page.waitForTimeout(1_200)
  const privateAt = await onAir()
  await page.waitForTimeout(2_200)
  assert.equal(await onAir(), privateAt, "PFL does not add seconds to the set")
  assert.equal(await page.evaluate(() => window.__djEngine.decks.b.audible()), true)
  await page.evaluate(() => window.__djEngine.setCrossfader(1))
  // The open panel floats over deck B at this width, so the pause goes straight to its button.
  await page.locator("#dj-play-b").evaluate(button => button.click())
  await page.waitForFunction(() => document.querySelector("#dj-audio-b").paused)
  await page.waitForTimeout(1_200)
  const stopped = await onAir()
  await page.waitForTimeout(2_500)
  assert.equal(await onAir(), stopped, "with no deck playing the set's clock holds")
  await page.locator("#dj-placar-toggle").click()

  // A reload mid-set keeps the Placar.
  await page.reload()
  await page.locator("[data-phx-main].phx-connected").waitFor()
  assert.equal(await page.locator("#dj-placar-badge").innerText(), sign(1 + passage.points).replace(/^.0$/, "0"))

  await page.locator("#dj-placar-toggle").click()
  assert.equal(await onAir(), stopped, "a reload keeps every completed second on air")

  assert.deepEqual(errors, [])
  console.log(`booth placar: hand echo +1 only after it rang out, cancelled radio and Auto's room scored nothing, cut measured ${passage.source} ${passage.points}, panel whole at 1280 and 1440, session restored`)
} catch (error) {
  console.error(diagnose())
  if (page) {
    console.error(await boothState(page))
    console.error(await page.evaluate(() => ["eco", "radio", "salao"].map(kind => {
      const el = document.getElementById(`dj-throw-a-${kind}`)
      return `${kind}: ${el?.dataset.state} (${el?.dataset.origin})`
    }).join(", ") + " | feed: " + document.getElementById("dj-fxfeed-a")?.innerText).catch(error => error.message))
  }
  throw error
} finally {
  await browser.close()
}
