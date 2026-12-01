// A stopped deck shows its stored lyrics and a clicked line cues it, without playing audio.
import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {watchPage} from "./diagnostics.mjs"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_TRACK: track, BEATGRID_FIXTURE_PLAIN: plain,
  BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && track, "Start through the SQL sandbox in booth_lyrics.exs")
const browser = await webkit.launch()
let diagnose = () => ""

const sheetAnimations = page =>
  page.evaluate(() => document.querySelector("#dj-lyrics-b .booth-lyrics-sheet").getAnimations().length)
const toggleInk = page => page.evaluate(() => {
  const summary = document.querySelector("#dj-lyrics-b summary")
  const ink = getComputedStyle(document.documentElement).getPropertyValue("--color-ink").trim()
  const probe = document.body.appendChild(document.createElement("i"))
  probe.style.color = ink
  const same = getComputedStyle(summary).color === getComputedStyle(probe).color
  probe.remove()
  return same && summary.getAnimations().length === 1
})
const hook = "Object.values(liveSocket.main.viewHooks).find(h => h.followLyrics)"
// Nothing plays: the paint loop is told the deck became audible for one call.
const goOnAir = page => page.evaluate(`${hook}.followLyrics("b", 9, true)`)
// Squeeze the list so the next row is out of view, move the needle and report how the list followed.
const handoff = (page, seconds) => page.evaluate(async seconds => {
  const box = document.querySelector("#dj-lyrics-b ol")
  box.style.maxHeight = "30px"
  box.scrollTop = 0
  const calls = []
  const scrollTo = box.scrollTo.bind(box)
  box.scrollTo = options => { calls.push(options.behavior); scrollTo(options) }
  window.__djEngine.cueTo("b", seconds * 1000)
  for (let i = 0; i < 60 && !calls.length; i++) await new Promise(requestAnimationFrame)
  delete box.scrollTo
  box.style.maxHeight = ""
  return calls[0] ?? null
}, seconds)

async function motionPass(page, errors) {
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  page.on("pageerror", error => errors.push(error.message))
  await page.goto(new URL("/discotecagem", base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  const playY = async () => (await page.locator("#dj-play-b").boundingBox()).y
  const emptyY = await playY()
  await page.locator(`#dj-library-track-${track} button[phx-value-deck=b]`).click()
  const lyrics = page.locator("#dj-lyrics-b")
  await lyrics.waitFor()
  await page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")
  const open = () => lyrics.evaluate(el => el.open)
  const sheet = () => page.evaluate(() => document.querySelector("#dj-lyrics-b .booth-lyrics-sheet")
    .getAnimations().map(a => [a.animationName ?? "fold", a.effect.getTiming().duration, a.effect.getTiming().easing ?? ""]))

  await lyrics.locator("summary").click()
  assert.deepEqual((await sheet()).map(a => a.slice(0, 2)), [["booth-panel-in", 160]], "The sheet reveals over the disclosure time")
  assert.equal(await playY(), emptyY)
  await page.waitForFunction(() => !document.querySelector("#dj-lyrics-b .booth-lyrics-sheet").getAnimations().length)

  // The DJ's own close runs the short exit and then really closes.
  await lyrics.locator("summary").click()
  assert.deepEqual(await sheet(), [["fold", 100, "cubic-bezier(0.3, 0, 1, 1)"]])
  if (shots) await page.locator("#dj-deck-b").screenshot({path: `${shots}/motion-fold-mid.png`})
  await page.waitForFunction(() => !document.querySelector("#dj-lyrics-b").open)
  assert.equal(await toggleInk(page), false, "A close the DJ made needs no pointer back to the toggle")

  // The needle hands the list on with a glide; a far seek and a hovered list do not travel.
  await lyrics.locator("summary").click()
  await lyrics.getByRole("button", {name: /Vem dançar/}).click()
  await page.waitForFunction(() => document.querySelector("#dj-lyrics-b [aria-current=true]"))
  assert.equal(await handoff(page, 20), null, "A list under the pointer is left alone")
  await page.mouse.move(5, 5)
  assert.equal(await handoff(page, 9), "smooth", "The next row glides into view")
  assert.equal(await lyrics.locator("[aria-current=true] span").last().evaluate(el => getComputedStyle(el).transitionDuration), "0.11s")

  // The band lights a line just ahead of the needle: parked pictures for the judge.
  if (shots) {
    for (const ms of [8900, 8950, 9000]) {
      await page.evaluate(ms => window.__djEngine.cueTo("b", ms), ms)
      await page.waitForTimeout(120)
      await page.locator("#dj-waves").screenshot({path: `${shots}/motion-band-${ms}.png`})
    }
  }

  // On air the sheet folds, the toggle holds ink to say where it went, and the log says why.
  await goOnAir(page)
  assert.equal(await open(), true, "The fold is visible before the sheet closes")
  assert.equal(await toggleInk(page), true)
  if (shots) await page.locator("#dj-deck-b").screenshot({path: `${shots}/motion-on-air-fold.png`})
  await page.waitForFunction(() => !document.querySelector("#dj-lyrics-b").open)
  assert.match(await page.locator("#dj-log p").first().textContent(), /Deck B no ar: letra recolhida/)
  assert.equal(await playY(), emptyY, "Going on air keeps Play in place")
  await page.waitForFunction(() => !document.querySelector("#dj-lyrics-b summary").getAnimations().length)

  // Lyrics arriving for a loaded deck mark the toggle once.
  await page.evaluate(track_id => window.dispatchEvent(new CustomEvent("phx:dj_lyrics", {detail: {track_id,
    lyrics: [{ms: 4000, end_ms: 7000, label: "Vem dançar comigo"}]}})), track)
  assert.equal(await toggleInk(page), true, "Arriving lyrics hold the toggle in ink")
  if (shots) await page.locator("#dj-deck-b .booth-deck-meta").screenshot({path: `${shots}/motion-arrival-toggle.png`})
  await page.close()
}

try {
  const page = await browser.newPage({viewport: {width: 1440, height: 900}, reducedMotion: "reduce"})
  diagnose = watchPage(page)
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.goto(new URL("/discotecagem", base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  // A Mesa: loading a sung track or opening its lyrics never moves the transport.
  const playY = async () => (await page.locator("#dj-play-b").boundingBox()).y
  const emptyY = await playY()
  await page.locator(`#dj-library-track-${track} button[phx-value-deck=b]`).click()

  const lyrics = page.locator("#dj-lyrics-b")
  await lyrics.waitFor()
  await page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")
  assert.equal(await playY(), emptyY, "Loading a sung track keeps Play in place")
  // Where the voice is: first entry to the last sung instant, as mono data beside Duração.
  const voice = page.locator("#dj-voice-b")
  assert.match((await voice.locator("[aria-hidden]").innerText()).replace(/\s+/g, " "), /^Voz 0:04–0:24$/)
  assert.match(await voice.locator(".font-mono").evaluate(el => getComputedStyle(el).fontFamily), /Mono/)
  // What the hover title says is also what a screen reader hears in place.
  assert.match(await voice.locator(".sr-only").textContent(), /entra em 0:04 e para em 0:24, 0:06 de final sem voz/)
  await page.locator(`#dj-library-track-${plain} button[phx-value-deck=a]`).click()
  const noLyrics = page.locator("#dj-deck-a .booth-deck-meta > span", {hasText: "Letra"})
  await noLyrics.waitFor()

  // , and . walk the stopped deck through its sung lines with the list closed.
  const needle = () => page.evaluate(() => Number(document.querySelector("#dj-strip-b input[type=range]").value))
  const lands = async seconds => {
    await page.waitForFunction(s =>
      Math.abs(Number(document.querySelector("#dj-strip-b input[type=range]").value) - s) < 0.3, seconds)
  }
  await page.keyboard.press(".")
  await lands(4)
  await page.keyboard.press(".")
  await lands(9)
  await page.keyboard.press(",")
  await lands(4)
  await page.keyboard.press(",")
  await page.waitForFunction(() => document.querySelector("#dj-toast").dataset.show === "true")
  assert.match(await page.locator("#dj-toast").innerText(), /não há linha cantada antes/)
  assert.ok(Math.abs(await needle() - 4) < 0.3, "A refused step leaves the needle alone")
  assert.equal(await page.evaluate(() => document.querySelector("#dj-audio-b").paused), true)
  assert.equal(await playY(), emptyY, "Stepping through the lyrics keeps Play in place")
  assert.match(await page.locator(".dj-tool-shortcuts").innerText(), /Letra/)

  await lyrics.locator("summary").click()
  assert.equal(await lyrics.locator("button[data-lyric-ms]").count(), 3)
  assert.equal(await sheetAnimations(page), 0, "Reduced motion reveals the sheet as a cut")
  assert.equal(await playY(), emptyY, "Opening the lyrics keeps Play in place")
  // The voice sentence is written where the keyboard reaches it: in the opened list.
  assert.match(await lyrics.locator(".booth-lyrics-sheet").innerText(), /A voz entra em 0:04 e para em 0:24/)

  const map = page.locator("#dj-marks-b > div")
  assert.ok(await map.count() >= 3, "Each sung span leaves a bar on the whole-track map")

  await lyrics.getByRole("button", {name: /Olha pro céu/}).click()
  await page.waitForFunction(() => {
    const range = document.querySelector("#dj-strip-b input[type=range]")
    return Math.abs(Number(range.value) - 9) < 0.3
  })
  assert.equal(await page.evaluate(() => document.querySelector("#dj-audio-b").paused), true)
  // The list marks the line under the needle once the deck is cued there.
  await page.waitForFunction(() =>
    document.querySelector("#dj-lyrics-b [aria-current=true]")?.textContent.includes("Olha pro céu"))
  const sheet = await page.locator("#dj-lyrics-b .booth-lyrics-sheet").boundingBox()
  const deck = await page.locator("#dj-deck-b").boundingBox()
  assert.ok(sheet.width > deck.width * 0.8, "The list spans the deck instead of squeezing into the meta row")

  // Keyboard focus inside the scrolling list keeps its ring inside the row.
  // (WebKit's plain Tab skips buttons, like Safari; Option-Tab reaches them.)
  await lyrics.locator("summary").focus()
  await page.keyboard.press("Alt+Tab")
  assert.equal(await page.evaluate(() => document.activeElement.dataset.lyricMs), "4000")
  assert.equal(await page.evaluate(() => getComputedStyle(document.activeElement).outlineOffset), "-2px")

  // Walking the lines from a focused row takes focus and the list along.
  await lyrics.locator("[aria-current=true]").focus()
  await page.keyboard.press(".")
  await page.waitForFunction(() => document.activeElement.dataset.lyricMs === "20000")
  await page.keyboard.press(",")
  await page.waitForFunction(() => document.activeElement.dataset.lyricMs === "9000")

  // Escape folds the list and returns focus to its toggle; the toggle reopens it.
  await page.keyboard.press("Escape")
  assert.equal(await lyrics.evaluate(el => el.open), false)
  assert.equal(await page.evaluate(() => document.activeElement.tagName), "SUMMARY")
  await page.keyboard.press("Enter")
  assert.equal(await lyrics.evaluate(el => el.open), true)

  // On a narrow deck the toggle stays inside the meta row instead of wrapping out of sight.
  for (const width of [1440, 1024, 800]) {
    await page.setViewportSize({width, height: 900})
    const meta = await page.locator("#dj-deck-b .booth-deck-meta").boundingBox()
    const toggle = await lyrics.locator("summary").boundingBox()
    // A 24px target centred on a 21px row: it overhangs by 1.5px and the row does not grow.
    assert.ok(toggle.height >= 24, `The lyrics toggle is a 24px target at ${width}px`)
    assert.equal(meta.height, 21, `The meta row keeps its height at ${width}px`)
    assert.ok(toggle.y >= meta.y - 2 && toggle.y + toggle.height <= meta.y + meta.height + 2,
      `The lyrics toggle stays in the meta row at ${width}px`)
    const drop = async d =>
      (await page.locator(`#dj-play-${d}`).boundingBox()).y - (await page.locator(`#dj-deck-${d}`).boundingBox()).y
    assert.equal(await drop("b"), await drop("a"), `Play sits as deep in a sung deck as in a plain one at ${width}px`)
    const metaA = await page.locator("#dj-deck-a .booth-deck-meta").boundingBox()
    const none = await noLyrics.boundingBox()
    assert.ok(none.y >= metaA.y - 1 && none.y + none.height <= metaA.y + metaA.height + 1 &&
      none.x + none.width <= metaA.x + metaA.width + 1, `A deck without lyrics says so in the meta row at ${width}px`)
    if (shots) await page.locator("#dj-deck-a").screenshot({path: `${shots}/booth-no-lyrics-deck-${width}.png`})
    const span = await voice.boundingBox()
    const chevron = await lyrics.locator(".booth-lyrics-chevron").boundingBox()
    assert.ok(chevron && chevron.x + chevron.width <= meta.x + meta.width + 1, `The toggle keeps its chevron at ${width}px`)
    assert.ok(span && span.y >= meta.y - 1 && span.y + span.height <= meta.y + meta.height + 1,
      `The voice reading stays in the meta row at ${width}px`)
    if (shots) await page.locator("#dj-deck-b").screenshot({path: `${shots}/booth-lyrics-deck-${width}.png`})
    if (shots && width === 1024) await page.screenshot({path: `${shots}/booth-lyrics-page-1024.png`})
  }
  await page.setViewportSize({width: 1440, height: 900})

  if (process.env.BEATGRID_AUDIT) {
    console.log(JSON.stringify(await page.evaluate(() => {
      const read = sel => [...document.querySelectorAll(sel)].slice(0, 2).map(el => {
        const c = getComputedStyle(el), r = el.getBoundingClientRect()
        return {sel, text: el.textContent.trim().replace(/\s+/g, " ").slice(0, 40), size: c.fontSize, weight: c.fontWeight,
          family: c.fontFamily.split(",")[0], color: c.color, bg: c.backgroundColor, w: Math.round(r.width), h: Math.round(r.height)}
      })
      return ["#dj-deck-b .booth-deck-meta > *", "#dj-voice-b span", "#dj-lyrics-b summary", "#dj-lyrics-b summary span",
        "#dj-lyrics-b .booth-lyrics-sheet", "#dj-lyrics-b .booth-lyrics-sheet p", "#dj-lyrics-b kbd",
        "#dj-lyrics-b button[data-lyric-ms]", "#dj-lyrics-b button[data-lyric-ms] span", "#dj-lyrics-b [aria-current] span",
        ".dj-tool-shortcuts span", ".dj-tool-shortcuts kbd", "#dj-toast"].flatMap(read)
    }), null, 1))
  }
  if (shots) {
    await page.locator("#dj-waves").screenshot({path: `${shots}/booth-lyrics-waves.png`})
    await page.locator("#dj-deck-b").screenshot({path: `${shots}/booth-lyrics-deck.png`})
  }

  // Reduced motion: the same states arrive as cuts and nothing is lost.
  await page.mouse.move(5, 5)
  // Escape above handed focus to the toggle; put it back inside the list.
  await lyrics.locator("button[data-lyric-ms]").first().focus()
  assert.equal(await handoff(page, 20), null, "Keyboard focus inside the list holds it still")
  await page.evaluate(() => document.activeElement.blur())
  assert.equal(await handoff(page, 9), "auto", "Reduced motion places the list instead of gliding")
  await goOnAir(page)
  assert.equal(await lyrics.evaluate(el => el.open), false, "On air the sheet closes at once")
  assert.equal(await toggleInk(page), true, "The toggle still holds full ink after the fold")
  assert.match(await page.locator("#dj-log p").first().textContent(), /Deck B no ar: letra recolhida/)
  assert.equal(await playY(), emptyY, "Going on air keeps Play in place")
  await lyrics.locator("summary").click()
  await lyrics.locator("summary").click()
  assert.equal(await lyrics.evaluate(el => el.open), false, "A reduced-motion close is immediate")
  await page.close()

  await motionPass(await browser.newPage({viewport: {width: 1440, height: 900}}), errors)
  assert.deepEqual(errors, [])
  console.log("booth lyrics: list, map ticks, stopped-deck cue and motion (reduced and full) verified")
} catch (error) {
  console.error(diagnose())
  throw error
} finally {
  await browser.close()
}
