// The Fila is the selected set's running order, edited from the booth at the
// ultrawide (both crates visible) and checked whole at the 14" MacBook.
import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {muteSpeakers} from "./mute_speakers.mjs"
import {observeDrag, checkDrag} from "./order_drag.mjs"
import {watchPage} from "./diagnostics.mjs"

const require = createRequire(import.meta.url)
const {webkit, chromium} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_SET: set, BEATGRID_FIXTURE_EXTRA: extra,
  BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && set && extra, "Start through the SQL sandbox in booth_queue.exs")
const browser = await (process.env.BEATGRID_BROWSER === "chromium" ? chromium : webkit).launch()
let diagnose = () => ""

try {
  const page = await browser.newPage({viewport: {width: 3440, height: 1300}})
  await page.addInitScript(muteSpeakers)
  diagnose = watchPage(page)
  await page.route(/^https?:/, route =>
    new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.goto(new URL(`/discotecagem?set=${set}`, base).href)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await page.locator("#dj-queue-list [data-dj-entry]").first().waitFor()

  const order = () => page.$$eval("#dj-queue-list [data-dj-entry] .dj-source-identity a",
    links => links.map(a => a.textContent.trim()))
  const until = async expected => {
    await page.waitForFunction(names => {
      const now = [...document.querySelectorAll("#dj-queue-list [data-dj-entry] .dj-source-identity a")]
        .map(a => a.textContent.trim())
      return JSON.stringify(now) === JSON.stringify(names)
    }, expected)
    assert.deepEqual(await order(), expected)
  }
  const notice = page.locator("#dj-queue-panel .dj-source-legend")
  const confirmed = async text => {
    await page.waitForFunction(value =>
      document.querySelector("#dj-queue-panel .dj-source-legend")?.dataset.queueNotice === value, text)
    assert.ok(await notice.isVisible())
    const style = await notice.evaluate(el => {
      const cue = getComputedStyle(el, "::after")
      return {motion: cue.animationName, content: cue.content}
    })
    assert.equal(style.motion, "none")
    assert.notEqual(style.content, "none")
  }
  await page.emulateMedia({reducedMotion: "reduce"})
  const row = title => page.locator("#dj-queue-list [data-dj-entry]", {hasText: title})
  await until(["Um", "Dois", "Três"])

  // ⇧ + in the library makes the record the Próxima; no deck is armed.
  await page.locator(`#dj-library-track-${extra} [data-queue-add]`).click({modifiers: ["Shift"]})
  await until(["Logo", "Um", "Dois", "Três"])
  await confirmed("Logo é a Próxima, nº 1")
  assert.match(await page.locator("#dj-queue-announce").textContent(), /Logo é a Próxima, nº 1/)
  assert.equal(await page.locator(`#dj-library-track-${extra} [data-queue-add]`).count(), 0)
  for (const deck of ["a", "b"]) {
    assert.notEqual(await page.locator(`#dj-media-status-${deck}`).getAttribute("data-state"), "ready",
      `deck ${deck} stays empty`)
  }

  // Alt+↓ moves the focused record one place and keeps the focus on it.
  await row("Logo").locator(".dj-source-identity a").focus()
  await page.keyboard.press("Alt+ArrowDown")
  await until(["Um", "Logo", "Dois", "Três"])
  await confirmed("Logo na fila, nº 2")
  assert.equal(await page.evaluate(() => document.activeElement.textContent.trim()), "Logo")

  // A title is still a link on click, but must drag a record instead of a URL.
  await observeDrag(page)
  const link = row("Logo").locator(".dj-source-identity a")
  await link.dragTo(page.locator("#dj-queue-title"))
  await checkDrag(page, "Logo", "Faixa 02")
  assert.deepEqual(await order(), ["Um", "Logo", "Dois", "Três"])
  const [sheet] = await Promise.all([page.waitForEvent("popup"), link.click()])
  await sheet.waitForURL(url => url.pathname === "/track/" + extra)
  await sheet.close()
  await page.locator(`#dj-library-track-${extra} .dj-source-identity a`).dragTo(row("Três"), {
    sourcePosition: {x: 8, y: 8}, targetPosition: {x: 8, y: 4}
  })
  await checkDrag(page, "Logo", "Faixa")
  await page.waitForFunction(id => document.getElementById(`dj-queue-track-${id}`).dataset.position !== "2", extra)
  assert.deepEqual(await order(), ["Um", "Dois", "Logo", "Três"])
  await confirmed("Logo na fila, nº 3")
  await row("Logo").locator(".dj-source-identity a").press("Alt+ArrowUp")
  await until(["Um", "Logo", "Dois", "Três"])

  // Dragging a record onto the upper half of another puts it there.
  await row("Três").locator(".dj-source-identity a").dragTo(row("Um"), {sourcePosition: {x: 8, y: 8}, targetPosition: {x: 8, y: 4}})
  await checkDrag(page, "Três", "Faixa 04")
  await until(["Três", "Um", "Logo", "Dois"])

  // Delete takes the focused record out of the Fila (it stays in the library).
  await row("Dois").locator(".dj-source-identity a").focus()
  await page.keyboard.press("Delete")
  await until(["Três", "Um", "Logo"])

  await confirmed("Dois saiu da fila")
  await page.locator("#dj-queue-panel .dj-source-legend:not([data-queue-notice])").waitFor({timeout: 5000})

  // Keyboard Undo returns to the restored title, ready for the next edit.
  await page.locator("#dj-queue-undo").press("Enter")
  await until(["Três", "Um", "Logo", "Dois"])
  assert.ok(await row("Dois").locator(".dj-source-identity a:focus").count(), "focus on restored title")
  await page.keyboard.press("Alt+ArrowUp")
  await until(["Três", "Um", "Dois", "Logo"])
  await page.keyboard.press("Delete")
  await until(["Três", "Um", "Logo"])

  // At the MacBook the crates live behind Faixas; the row actions stay whole.
  await page.setViewportSize({width: 1512, height: 860})
  await page.locator("#dj-source-focus").click()
  await page.waitForTimeout(300)
  const spill = await page.$$eval(".dj-source-load", groups => groups.filter(g => g.offsetParent).map(g => {
    const row = g.closest("[data-dj-entry]").getBoundingClientRect()
    return g.getBoundingClientRect().right - row.right
  }).filter(over => over > 0.5))
  assert.deepEqual(spill, [], "the row actions stay inside their rows at 1512×860")
  if (shots) await page.screenshot({path: `${shots}/booth-queue-mbp14.png`})

  // From the keyboard alone: find a song over the booth and make it the Próxima.
  await page.keyboard.press("Control+k")
  await page.locator("#find-input").waitFor()
  await page.keyboard.type("Dois")
  await page.locator("#find-options [role=option]", {hasText: "Dois"}).first().waitFor()
  await page.keyboard.press("Enter")
  await page.locator("#find-options [role=option]", {hasText: "Tocar em seguida"}).waitFor()
  await page.keyboard.press("Enter")
  await until(["Dois", "Três", "Um", "Logo"])
  await page.locator("dialog[open]").waitFor({state: "detached"})
  await row("Dois").locator(".dj-source-identity a").focus()
  await page.keyboard.press("Delete")
  await until(["Três", "Um", "Logo"])

  // Use the queue number without dragging, even on a phone.
  await page.setViewportSize({width: 390, height: 844})
  const position = row("Um").getByRole("combobox", {name: /Mover Um na fila/})
  assert.equal(await position.count(), 1, "the queue ordinal doubles as a move control")
  await position.focus()
  await page.keyboard.press("ArrowUp")
  await until(["Um", "Três", "Logo"])
  assert.equal(await position.locator("option:checked").textContent(), "1")
  assert.equal(await position.locator("option[value=up]").count(), 0)
  assert.equal(await position.evaluate(el => document.activeElement === el), true)
  await position.selectOption("down")
  await until(["Três", "Um", "Logo"])
  await page.reload()
  await page.locator("[data-phx-main].phx-connected").waitFor()
  await until(["Três", "Um", "Logo"])

  assert.deepEqual(errors, [])
  console.log("booth queue: ok")
} catch (error) {
  console.error(diagnose())
  throw error
} finally {
  await browser.close()
}
