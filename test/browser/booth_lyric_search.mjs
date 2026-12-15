// A sung phrase finds the recording and loads it cued on that line, without playing audio.
import assert from "node:assert/strict"
import {muteSpeakers} from "./mute_speakers.mjs"
import {createRequire} from "node:module"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_TRACK: track, BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && track, "Start through the SQL sandbox in booth_lyric_search.exs")
const browser = await webkit.launch()

try {
  const page = await browser.newPage({viewport: {width: 1440, height: 900}, reducedMotion: "reduce"})
  await page.addInitScript(muteSpeakers)
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.goto(new URL("/discotecagem", base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()

  // The crates live behind Faixas in the booth's Mesa view.
  if (!(await page.locator("#dj-lib-query").isVisible())) {
    await page.locator("#dj-source-focus").focus()
    await page.keyboard.press("Enter")
  }
  // A matched row has two B buttons. Arrows keep the intent to load at the
  // verse and Enter must use the new row's cue, without starting either deck.
  await page.locator("#dj-lib-query").fill("vem dançar comigo")
  const verses = page.locator('#dj-lib-list .dj-source-lyric button[phx-value-deck="b"]')
  await verses.nth(1).waitFor()
  const cue = Number(await verses.nth(1).getAttribute("phx-value-at_ms")) / 1000
  assert.ok([4, 14].includes(cue))
  await verses.first().focus()
  await page.keyboard.press("ArrowDown")
  assert.ok(await verses.nth(1).evaluate(el => el === document.activeElement), "Down stays on the verse load")
  await page.keyboard.press("ArrowUp")
  assert.ok(await verses.first().evaluate(el => el === document.activeElement), "Up stays on the verse load")
  await page.keyboard.press("ArrowDown")
  await page.keyboard.press("Enter")
  await page.waitForFunction(s => Math.abs(Number(document.querySelector("#dj-strip-b input[type=range]").value) - s) < 0.3, cue)
  assert.ok(await page.evaluate(() => ["a", "b"].every(d => document.getElementById("dj-audio-" + d).paused)))

  await page.locator("#dj-lib-query").fill("olha pro ceu")
  await page.locator('#dj-lib-list[data-query="olha pro ceu"]').waitFor()
  const line = page.locator(`#dj-library-track-${track} .dj-source-lyric`)
  await line.waitFor()
  assert.equal(await page.locator("#dj-lib-list > li").count(), 2, "Title hit and lyric hit")
  assert.equal(await page.locator("#dj-lib-list .dj-source-lyric").count(), 1, "Only the sung hit shows a line")
  assert.match(await line.innerText(), /0:09/)
  const mark = line.locator("mark")
  assert.equal(await mark.innerText(), "Olha, pro céu")
  // The matched words differ by weight and underline, not by colour alone.
  const style = await mark.evaluate(el => {
    const own = getComputedStyle(el), around = getComputedStyle(el.parentElement)
    return {weight: own.fontWeight, around: around.fontWeight, line: own.textDecorationLine, size: own.fontSize}
  })
  assert.ok(Number(style.weight) > Number(style.around) && style.line === "underline", JSON.stringify(style))
  assert.ok(parseFloat(style.size) <= 13, "The line stays in the cockpit type band")

  // The time leads its verse on one line, also when the verse wraps.
  const stamp = await line.locator(".font-mono").first().boundingBox()
  const verse = await line.locator("mark").boundingBox()
  assert.ok(Math.abs(stamp.y - verse.y) < 6, "The time and the verse share a line")

  for (const width of [1440, 1024, 800]) {
    await page.setViewportSize({width, height: 900})
    const row = await page.locator(`#dj-library-track-${track}`).boundingBox()
    const box = await line.boundingBox()
    assert.ok(box.x >= row.x && box.x + box.width <= row.x + row.width + 1, `The line stays inside its row at ${width}px`)
    for (const step of await line.locator("button[phx-value-dir]").all()) {
      const target = await step.boundingBox()
      assert.ok(target.width >= 24 && target.height >= 24 && target.x + target.width <= row.x + row.width,
        `The verse steps are 24px targets inside the row at ${width}px`)
    }
    if (shots) await page.locator("#dj-library-panel").screenshot({path: `${shots}/lyric-search-${width}.png`})
  }
  await page.setViewportSize({width: 1440, height: 900})
  if (!(await page.locator("#dj-lib-query").isVisible())) {
    await page.locator("#dj-source-focus").focus()
    await page.keyboard.press("Enter")
  }

  // Keyboard: the load is a real button with a name that says where the deck will stop.
  const load = line.getByRole("button", {name: /no deck B, parado no verso de 0:09/})
  await load.focus()
  assert.notEqual(await load.evaluate(el => getComputedStyle(el).outlineStyle), "none")
  await page.keyboard.press("Enter")

  await page.waitForFunction(() => document.querySelector("#dj-media-status-b").dataset.state === "ready")
  await page.waitForFunction(() =>
    Math.abs(Number(document.querySelector("#dj-strip-b input[type=range]").value) - 9) < 0.3)
  assert.equal(await page.evaluate(() => document.querySelector("#dj-audio-b").paused), true)
  assert.equal(await page.evaluate(() => document.querySelector("#dj-audio-a").paused), true)

  // The phrase is sung twice: the row steps to the other verse and loads there.
  assert.match(await line.innerText(), /1\/2/)
  const next = line.getByRole("button", {name: "Próximo verso com a frase"})
  await next.focus()
  await page.keyboard.press("Enter")
  await line.getByRole("button", {name: /no deck A, parado no verso de 0:20/}).waitFor()
  assert.match(await line.innerText(), /0:20[\s\S]*2\/2/)
  assert.equal(await page.evaluate(() => document.activeElement.getAttribute("aria-label")), "Próximo verso com a frase",
    "Stepping keeps keyboard focus on the step")
  // The controller's LOAD on that row lands on the verse it shows.
  await page.evaluate(id => {
    const booth = Object.values(liveSocket.main.viewHooks).find(hook => hook.loadCursor)
    booth.railTab = "biblioteca"
    booth.cursorTrackId = id
    booth.loadCursor("a")
  }, track)
  await page.waitForFunction(() => document.querySelector("#dj-media-status-a").dataset.state === "ready")
  await page.waitForFunction(() =>
    Math.abs(Number(document.querySelector("#dj-strip-a input[type=range]").value) - 20) < 0.3)
  assert.equal(await page.evaluate(() => document.querySelector("#dj-audio-a").paused), true)

  if (shots) await page.screenshot({path: `${shots}/lyric-search-loaded.png`})

  // A filter may still be debouncing when the DJ presses LOAD. The previous
  // selection must not replace B's nine-second cue with A's twenty-second one.
  const filters = page.locator("#dj-lib-filters")
  const min = filters.locator("[name=bpm_min]")
  await filters.locator("summary").click()
  await min.evaluate(input => {
    input.value = "121"
    input.dispatchEvent(new Event("input", {bubbles: true}))
    window.dispatchEvent(new CustomEvent("dj:midi", {detail: {type: "load_b", pressed: true}}))
  })
  await line.waitFor({state: "detached"})
  assert.equal(await page.evaluate(() => window.__djEngine.decks.b.platterTime()), 9)

  // Down just after closing the filters waits for the remaining recording,
  // even though the search text is unchanged. The first old row was 96 BPM.
  await min.fill("")
  await page.locator("#dj-lib-list > li:nth-child(2)").waitFor()
  await min.evaluate(input => {
    input.value = "120"
    input.dispatchEvent(new Event("input", {bubbles: true}))
    input.closest("details").querySelector(".dj-lib-filter-actions button:last-child").click()
    document.activeElement.dispatchEvent(new KeyboardEvent("keydown", {key: "ArrowDown", bubbles: true, cancelable: true}))
  })
  await page.locator(`#dj-library-track-${track}:only-child .dj-source-identity a:focus`).waitFor({timeout: 3000})
  await page.evaluate(() => {
    for (const detail of [{type: "browse", delta: 1}, {type: "load_a", pressed: true}]) {
      window.dispatchEvent(new CustomEvent("dj:midi", {detail}))
    }
  })
  await page.waitForFunction(() => window.__djEngine.decks.a.platterTime() === 9, null, {timeout: 3000})
  assert.ok(await page.evaluate(() => ["a", "b"].every(d => document.getElementById("dj-audio-" + d).paused)))

  // LiveView leaves a refocused input alone. Clearing and entering the list
  // before the reply must still agree with the cleared results.
  await page.locator("#dj-lib-clear").evaluate(button => {
    button.click()
    const query = document.getElementById("dj-lib-query")
    query.focus()
    query.dispatchEvent(new KeyboardEvent("keydown", {key: "ArrowDown", bubbles: true, cancelable: true}))
  })
  await page.locator('#dj-lib-list[data-query=""]').waitFor({timeout: 3000})
  assert.equal(await page.locator("#dj-lib-query").inputValue(), "")
  await page.locator("#dj-lib-list li:first-child .dj-source-identity a:focus").waitFor({timeout: 3000})

  // Reversing the order sends immediately. A simultaneous browse turn must
  // not select a recording from the order about to disappear.
  const cursor = await page.locator("#dj-lib-direction").evaluate(button => {
    button.click()
    window.dispatchEvent(new CustomEvent("dj:midi", {detail: {type: "browse", delta: 1}}))
    return Object.values(liveSocket.main.viewHooks).find(hook => hook.loadCursor).cursorTrackId
  })
  assert.equal(cursor, null)
  await page.locator('#dj-lib-direction[aria-label="Usar ordem crescente"]').waitFor({timeout: 3000})

  assert.deepEqual(errors, [])
  console.log("booth lyric search: phrase hit, emphasis, verse steps and stopped cue on the line verified")
} finally {
  await browser.close()
}
