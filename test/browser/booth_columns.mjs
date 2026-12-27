// The booth at the DJ's two real screens, a 14" MacBook browser (1512×860) and the
// 3440 ultrawide (3440×1300), plus a 1024×768 window. Both decks loaded, hardware output muted.
import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {muteSpeakers} from "./mute_speakers.mjs"
import {checkTransport} from "./booth_transport.mjs"
import {checkKnobDrag} from "./booth_knobs.mjs"
import {checkFxNavigation} from "./fx_navigation.mjs"
import {loadFromLibrary, watchPage} from "./diagnostics.mjs"
import {fxBankProblems} from "./fx_geometry.mjs"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_TRACK: track, BEATGRID_FIXTURE_OTHER: other,
  BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && track && other, "Start through the SQL sandbox in booth_columns.exs")
const browser = await webkit.launch()
let diagnose = () => ""

try {
  const page = await browser.newPage({viewport: {width: 1512, height: 860}})
  await page.addInitScript(muteSpeakers)
  diagnose = watchPage(page)
  const fonts = ["https://fonts.googleapis.com", "https://fonts.gstatic.com"]
  await page.route(/^https?:/, route => {
    const origin = new URL(route.request().url()).origin
    return origin === new URL(base).origin || fonts.includes(origin) ? route.continue() : route.abort()
  })
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.goto(new URL("/discotecagem", base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  for (const [id, deck] of [[track, "a"], [other, "b"]]) {
    await loadFromLibrary(page, id, deck)
    await page.waitForFunction(d => document.querySelector(`#dj-media-status-${d}`).dataset.state === "ready", deck)
  }
  await page.evaluate(() => document.fonts.ready)

  // At rest the booth has nothing to read out: no file path under a title only one
  // recording has, no open filter, no silent echo, no disarmed pulse lane.
  const shown = selector => page.locator(selector).evaluate(el =>
    el.checkVisibility({visibilityProperty: true, opacityProperty: true}))
  assert.equal(await page.locator(".booth-deck-face [data-version-path]").count(), 0, "the title already names the record")
  for (const idle of ["#dj-filter-response-a", "#dj-filter-response-b", "#dj-echo-light", "[data-show-empty]"]) {
    assert.equal(await shown(idle), false, `${idle} stays quiet at rest`)
  }
  await page.locator("#dj-filter-a").press("ArrowRight")
  assert.deepEqual([await shown("#dj-filter-response-a"), await shown("#dj-filter-response-b")], [true, false], "a turned filter shows on its deck")
  await page.locator("#dj-filter-a").press("0")
  assert.equal(await shown("#dj-filter-response-a"), false)
  await page.locator("#dj-filter-a").blur() // a focused knob keeps the keys to itself

  // "?" puts each key on its control, and the booth still answers them. A click on the record
  // map leaves the focus there for fine seeking: the letters reach the booth all the same.
  const map = page.locator("#dj-strip-a input")
  await map.click()
  assert.ok(await map.evaluate(el => document.activeElement === el))
  await page.keyboard.press("Shift+?")
  const caps = await page.locator("#dj-keys .dj-keymark").allTextContents()
  for (const cap of ["E", "⇧E", "A", "/", "← →"]) assert.ok(caps.includes(cap), `the ${cap} key shows on the booth: ${caps}`)
  const said = await page.locator("#dj-keys li:not(.sr-only) kbd").allTextContents()
  assert.deepEqual(said, ["T", "W", "X", "N", ",", ".", "0", "?"], "the bar repeats no key drawn on its control")
  assert.equal(await page.locator("#dj-keys li").count(), 12, "a screen reader still hears every key")
  await map.blur() // on the map the arrows seek
  const fader = () => page.locator("#dj-xfader").inputValue()
  const rest = await fader()
  await page.keyboard.press("ArrowRight")
  await page.waitForFunction(was => document.querySelector("#dj-xfader").value !== was, rest)
  await page.keyboard.press("ArrowLeft")
  await page.keyboard.press("Escape")
  assert.ok(await page.locator("#dj-keys").isHidden(), "Escape puts the keys away")
  await map.click()
  await map.press("Home") // the needle back where the record was loaded
  await page.waitForFunction(() => /^0:00/.test(document.querySelector("#dj-strip-a [data-map-time]").textContent) &&
    !document.querySelector("#dj-audio-a").seeking)
  await map.blur()

  // At 1920px both crates dock, leaving less room for each deck than on the notebook.
  await page.setViewportSize({width: 1920, height: 1080})
  assert.ok(await page.locator("#dj-lib-query").isVisible())
  for (const deck of ["a", "b"]) {
    const spill = await page.locator(`#dj-deck-${deck} .booth-deck-readout`).evaluate(el => el.scrollWidth - el.clientWidth)
    assert.ok(spill <= 1, `deck ${deck} readings stay clear of pitch with both crates docked (${spill}px overflow)`)
  }

  for (const [name, width, height] of [["mbp14", 1512, 860], ["ultrawide", 3440, 1300], ["narrow", 1024, 768]]) {
    await page.setViewportSize({width, height})
    await page.waitForTimeout(300)
    // Nothing of the booth scrolls sideways, and the page itself does not scroll at the MacBook.
    const overflow = await page.evaluate(() => ({x: document.documentElement.scrollWidth - innerWidth,
      y: document.documentElement.scrollHeight - innerHeight}))
    assert.ok(overflow.x <= 0, `no horizontal scroll at ${name} (${overflow.x}px)`)
    if (shots) await page.screenshot({path: `${shots}/booth-columns-${name}.png`})
    // The Próxima card heads the Passagem, under the mixer it used to lengthen.
    const [card, tools] = [await page.locator(".dj-passage-next").boundingBox(), await page.locator("#dj-tools").boundingBox()]
    assert.ok(card.y + card.height <= tools.y && Math.abs(card.x - tools.x) < 2, `the Próxima card heads the Passagem at ${name}`)
    // Each deck stands over its own pads; the mixer over the Passagem.
    const box = id => page.locator(id).boundingBox()
    for (const [top, bottom] of [["#dj-deck-a", "#dj-padbank-a"], ["#dj-mixer", "#dj-tools"], ["#dj-deck-b", "#dj-padbank-b"]]) {
      const [upper, lower] = [await box(top), await box(bottom)]
      assert.ok(Math.abs(upper.x - lower.x) < 24 && lower.y > upper.y + upper.height - 1,
        `${bottom} stands under ${top} at ${name}`)
    }
    // The effects bank holds at both of the DJ's screens: pads readable while they sound, the jog's caption on its platter.
    for (const d of ["a", "b"]) assert.deepEqual(await fxBankProblems(page, d), [], `deck ${d.toUpperCase()}'s effects bank at ${name}`)
    // The FX labels are whole in the pads.
    const clipped = await page.$$eval(".booth-pads button", buttons =>
      buttons.filter(b => b.offsetParent && b.scrollWidth > b.clientWidth + 1).map(b => b.id))
    assert.deepEqual(clipped, [], `no clipped pad at ${name}`)
    // The mixer: captions side by side, and the channel knobs no taller than the fader.
    const mixer = await page.evaluate(() => {
      const box = s => document.querySelector(s).getBoundingClientRect()
      const [a, master, b] = ["label[for=dj-level-a]", ".dj-mix-signal > span", "label[for=dj-level-b]"].map(box)
      const reading = document.querySelector("#dj-master-rms"), saved = reading.textContent
      reading.textContent = "-21"
      const rms = box(".dj-mix-rms")
      const clear = box("#dj-pfl-a").right < rms.left && rms.right < box("#dj-pfl-b").left
      reading.textContent = saved
      return {clear, apart: a.right <= master.left && master.right <= b.left,
        knobs: box(".dj-mix-knobs").height, fader: box(".dj-mix-channel").height}
    })
    assert.ok(mixer.clear, `a live master reading clears both headphone keys at ${name}`)
    assert.ok(mixer.apart, `the mixer captions do not overlap at ${name}`)
    // A | B ride the crossfader's own line, whole, inside the mixer (a 1024 window wraps them).
    const cross = await page.evaluate(() => {
      const line = document.querySelector(".dj-mix-cross > div").getBoundingClientRect()
      const stops = document.querySelector(".dj-mix-stops").getBoundingClientRect()
      return {inline: stops.top >= line.top - 1 && stops.bottom <= line.bottom + 1, inside: stops.right <= line.right + 1}
    })
    assert.ok(cross.inside && (cross.inline || name === "narrow"), `the crossfader stops sit whole on its line at ${name}`)
    // The open Transições tab shows every transition and Ensaiar without scrolling.
    if (name !== "narrow") {
      const spill = await page.locator("#dj-details-trans .dj-tool-body").evaluate(el => el.scrollHeight - el.clientHeight)
      assert.ok(spill <= 1, `the Passagem does not scroll at ${name} (${spill}px)`)
    }
    assert.ok(mixer.knobs <= mixer.fader + 1, `the channel knobs do not set the mixer height at ${name}`)
    // A score arriving must not push a tool off the strip or move a click target.
    const tabGeometry = async () => page.locator("#dj-tools").evaluate(strip => {
      const bounds = strip.getBoundingClientRect()
      return Array.from(strip.querySelectorAll(".dj-tool-trigger"), trigger => {
        const label = trigger.querySelector(".dj-tool-label")
        const rect = label.getBoundingClientRect(), hit = trigger.getBoundingClientRect()
        return {
          name: label.textContent, left: hit.left, right: hit.right,
          legible: rect.width > 25 && rect.height > 10 && label.scrollWidth <= label.clientWidth + 1 &&
            rect.left >= bounds.left && rect.right <= bounds.right && hit.right <= bounds.right + 1
        }
      })
    })
    const initial = await tabGeometry()
    const report = page.locator("#dj-passage-glance")
    await report.evaluate(el => {
      el.hidden = false
      el.dataset.compact = "100/100"
      el.textContent = "Última · 100/100"
    })
    const scored = await tabGeometry()
    if (shots) await page.locator("#dj-tools").screenshot({path: `${shots}/tools-${name}.png`})
    await report.evaluate(el => { el.hidden = true; el.textContent = ""; delete el.dataset.compact })
    assert.deepEqual(scored, initial, `a score leaves all three tabs in place at ${name}`)
    assert.ok(scored.every(tab => tab.legible), JSON.stringify(scored))
    // All three icons stay visible alongside their names.
    const icons = await page.$$eval("#dj-tools .dj-tool-trigger > [class*=hero-]:first-child",
      icons => icons.map(icon => icon.getBoundingClientRect().width))
    assert.ok(icons.length === 3 && icons.every(w => w >= 12), `the Passagem tabs keep their icons at ${name}`)
    // The crates: behind Faixas on the notebook, beside the bank on the wide screen.
    const library = page.locator("#dj-lib-query")
    if (name !== "ultrawide") {
      assert.equal(await library.isVisible(), false, "Mesa keeps the crates out of the instrument bay")
      await page.locator("#dj-source-focus").click()
      await library.waitFor()
      if (shots) await page.screenshot({path: `${shots}/booth-columns-${name}-faixas.png`})
      await page.locator("#dj-mix-focus").click()
    } else {
      assert.equal(await library.isVisible(), true, "The wide screen keeps the library open beside the bank")
    }
  }

  // The clock must not move the live BPM or the key under the DJ's hand when
  // either elapsed or remaining time crosses ten minutes.
  for (const width of [1024, 1064, 1112]) {
    await page.setViewportSize({width, height: 800})
    const [before, after, ending] = await page.locator("#dj-deck-a").evaluate(deck => {
      const rem = deck.querySelector("#dj-rem-a"), elapsed = deck.querySelector("#dj-el-a")
      const saved = [rem.textContent, elapsed.textContent]
      const positions = (left, played) => {
        rem.textContent = left
        elapsed.textContent = played
        return ["#dj-jogbpm-a", "#dj-cue-a", "#dj-play-a", "#dj-sync-a"].map(id => deck.querySelector(id).getBoundingClientRect().top)
      }
      const result = [positions("−10:05", "0:00"), positions("−9:59", "0:06"), positions("−0:05", "10:00")]
      positions(...saved)
      return result
    })
    assert.deepEqual(after, before, `remaining time leaves BPM and transport stationary at ${width}px`)
    assert.deepEqual(ending, after, `elapsed time leaves BPM and transport stationary at ${width}px`)
  }

  // The pads: three banks behind tabs, FX first; arrows move between them; Marcar
  // keeps a cue at the needle and the Cues bank shows it.
  await page.setViewportSize({width: 1512, height: 860})
  const tab = (d, mode) => page.locator(`#dj-padmode-${d}-${mode}`)
  assert.equal(await tab("a", "fx").getAttribute("aria-selected"), "true")
  assert.ok(await page.locator("#dj-throw-a-eco").isVisible())
  await tab("a", "fx").focus()
  await page.keyboard.press("ArrowRight")
  assert.equal(await tab("a", "cues").getAttribute("aria-selected"), "true", "ArrowRight wraps to Cues")
  assert.ok(await page.locator("#dj-pad-a-8").isVisible(), "eight cue pads")
  assert.equal(await page.locator("#dj-throw-a-eco").isVisible(), false)
  await page.locator("#dj-markcue-a").click()
  await page.waitForFunction(() => !document.getElementById("dj-pad-a-1").disabled)
  assert.match(await page.locator("#dj-padlab-a-1").innerText(), /0:00/)
  if (shots) await page.locator("#dj-padbank-a").screenshot({path: `${shots}/booth-columns-pads-cues.png`})
  await tab("a", "cues").focus()
  await page.keyboard.press("ArrowRight")
  assert.equal(await tab("a", "loop").getAttribute("aria-selected"), "true")
  for (const id of ["#dj-loop-a-0\\.5", "#dj-loop-a-8", "#dj-loopctl-a-half", "#dj-loopctl-a-double", "#dj-loopctl-a-reloop"]) {
    assert.ok(await page.locator(id).isVisible(), `${id} on the Loop bank`)
  }
  if (shots) await page.locator("#dj-padbank-a").screenshot({path: `${shots}/booth-columns-pads-loop.png`})
  await checkTransport(page)
  // The choice survives a reload; the other deck keeps its own.
  await page.reload()
  await page.locator("[data-phx-main].phx-connected").waitFor()
  assert.equal(await tab("a", "loop").getAttribute("aria-selected"), "true")
  assert.equal(await tab("b", "fx").getAttribute("aria-selected"), "true")

  // Docked, the Passagem's tools are tabs: clicking the open one keeps it open.
  const transitions = page.locator("#dj-details-trans")
  await transitions.locator("> summary").click()
  await page.waitForTimeout(100)
  assert.equal(await transitions.evaluate(el => el.open), true, "The open Passagem tab stays open")

  // The idle console should tell the DJ how to enable the keys, without
  // rewriting its status or every disabled attribute on each paint.
  const idle = await transitions.evaluate(async panel => {
    let mutations = 0
    const observer = new MutationObserver(records => { mutations += records.length })
    const label = document.querySelector("#dj-tdir")
    observer.observe(label, {childList: true, attributes: true})
    const readouts = "#dj-scratch-target, [id^=dj-el-], [id^=dj-rem-], [id^=dj-jogbpm-], [id^=dj-pitchlab-]"
    for (const el of document.querySelectorAll(readouts)) observer.observe(el, {childList: true})
    for (const key of panel.querySelectorAll("[data-dj-fire]")) {
      observer.observe(key, {attributes: true, attributeFilter: ["disabled"]})
    }
    for (let i = 0; i < 18; i++) await new Promise(resolve => requestAnimationFrame(resolve))
    observer.disconnect()
    return {mutations, label: label.textContent}
  })
  assert.deepEqual(idle, {mutations: 0, label: "Dê play"})

  // The AUTO note beside "Troca de faixa" follows the switch, though the banks are client-owned.
  const note = page.locator("#dj-details-trans .dj-fire-legend-note")
  assert.ok(await note.isVisible(), "AUTO starts on and the note shows")
  const auto = page.locator("button[data-dj-auto]")
  const lastLine = () => page.locator("#dj-log p").first().textContent()
  const toast = page.locator("#dj-toast")
  await auto.click()
  await note.waitFor({state: "hidden"})
  assert.match(await lastLine(), /AUTO desligado/)
  assert.notEqual(await toast.textContent(), "AUTO desligado", "online clicks only log")
  await page.keyboard.press("a")
  await note.waitFor({state: "visible"})
  assert.match(await lastLine(), /AUTO ligado/)
  assert.equal(await toast.textContent(), "AUTO ligado")
  // It covers nothing the DJ may want to press while it shows.
  const size = page.viewportSize()
  for (const [width, height] of [[1280, 720], [1512, 860], [3440, 1300]]) {
    await page.setViewportSize({width, height})
    const covered = await toast.evaluate(el => {
      const notice = el.getBoundingClientRect()
      return [...document.querySelectorAll("#dj-booth :is(button, select, input, a)")].filter(control => {
        const box = control.getBoundingClientRect()
        return control.checkVisibility() && box.right > notice.left && box.left < notice.right &&
          box.bottom > notice.top && box.top < notice.bottom
      }).map(control => control.id || control.ariaLabel || control.textContent.trim())
    })
    assert.deepEqual(covered, [], `the notice is clear of the controls at ${width}x${height}`)
  }
  await page.setViewportSize(size)

  await checkFxNavigation(page)
  await checkKnobDrag(page)

  // The drag test navigated away with the pointer down. Disconnect a fresh booth.
  await page.goto(new URL("/discotecagem", base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await page.evaluate(() => new Promise(done => window.liveSocket.disconnect(done)))
  await page.waitForFunction(() => document.querySelector("#dj-log").textContent.includes("sem servidor"))
  await auto.click()
  assert.match(await lastLine(), /AUTO desligado/)
  assert.equal(await toast.textContent(), "AUTO desligado")
  await page.keyboard.press("a")
  assert.match(await lastLine(), /AUTO ligado/)
  assert.equal(await toast.textContent(), "AUTO ligado")
  assert.deepEqual(errors, [])
  console.log("booth columns: pad banks with tabs and Marcar; decks over their pads, mixer over the Passagem, crates behind Faixas on the notebook and open on the ultrawide, mixer and Passagem tabs whole at 1024")
} catch (error) {
  console.error(diagnose())
  throw error
} finally {
  await browser.close()
}
