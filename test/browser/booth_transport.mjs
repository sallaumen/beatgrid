import assert from "node:assert/strict"
import {boothState, watchDecks} from "./diagnostics.mjs"

export async function checkTransport(page) {
  const play = page.locator("#dj-play-a"), cue = page.locator("#dj-cue-a")
  await watchDecks(page)
  const until = async state => {
    try {
      await page.locator(`#dj-media-status-a[data-state="${state}"]`).waitFor({timeout: 5000})
    } catch (error) {
      console.error(await boothState(page))
      throw error
    }
  }
  const pressed = key => key.getAttribute("aria-pressed")

  await page.emulateMedia({reducedMotion: "reduce"})
  await cue.focus()
  await page.keyboard.down("Space")
  await until("preview")
  assert.equal(await pressed(play), "false", "Play will latch the preview")
  assert.equal(await pressed(cue), "true", "Cue owns the preview")
  assert.deepEqual(await cue.evaluate(key => ({
    focus: key.matches(":focus-visible"), mark: getComputedStyle(key).textDecorationLine,
    motion: getComputedStyle(key.firstElementChild).transform
  })), {focus: true, mark: "underline", motion: "none"}, "Cue remains marked and stationary")
  // A keycap change alone is not evidence of a working preview. Let the
  // platter advance past the first decoded block before releasing CUE.
  await page.waitForFunction(() => window.__djEngine.snapshot().a.posMs >= 300)
  await page.keyboard.up("Space")
  await until("ready")
  assert.equal(await pressed(cue), "false")
  // The status turns "ready" as the deck pauses; the media seek back to the cue lands a
  // moment later in WebKit. Wait for the parked platter instead of reading it at once.
  try {
    await page.waitForFunction(() => {
      const deck = window.__djEngine.decks.a
      return !deck.audible() && Math.abs(deck.positionMs() - deck.cueMs) < 20
    }, null, {timeout: 5000})
  } catch {
    const {audible, positionMs, cueMs} = await page.evaluate(() => {
      const deck = window.__djEngine.decks.a
      return {audible: deck.audible(), positionMs: deck.positionMs(), cueMs: deck.cueMs}
    })
    assert.fail(`releasing Cue parks the platter on the original cue (audible ${audible}, at ${positionMs} ms, cue ${cueMs} ms)`)
  }
  await page.emulateMedia({reducedMotion: "no-preference"})

  // A mouse press on the keyboard-focused key must survive WebKit's focus change.
  const bounds = await cue.boundingBox()
  await cue.hover()
  await page.mouse.down()
  await until("preview")
  assert.deepEqual(await cue.boundingBox(), bounds, "the key stays under the pointer")
  // Activate Play without transferring focus away from the held key.
  await play.evaluate(button => button.click())
  await until("playing")
  await page.mouse.up()
  assert.equal(await pressed(cue), "false")
  assert.equal(await pressed(play), "true")
  // Prove the latched deck keeps moving after the pointer is released.
  // A playing label alone can still be the first block after the cue seek.
  const latchedAt = await page.evaluate(() => window.__djEngine.snapshot().a.posMs)
  await page.waitForFunction(at => window.__djEngine.snapshot().a.posMs >= at + 300, latchedAt)
  await play.press("Enter")
  await until("ready")
  assert.equal(await pressed(play), "false")

  // The ready label promises PLAY can resume even if the media backup
  // stalled during the seek that parked the decoded record.
  const parkedAt = await page.evaluate(() => window.__djEngine.snapshot().a.posMs)
  await play.press("Enter")
  await until("playing")
  await page.waitForFunction(at => window.__djEngine.snapshot().a.posMs >= at + 300, parkedAt)
  await play.press("Enter")
  await until("ready")
  assert.equal(await pressed(play), "false")

  const target = page.locator("#dj-target-a")
  assert.equal(await target.innerText(), "alvo 118.0")
  const sync = page.locator("#dj-sync-a")
  const syncBounds = await sync.boundingBox()
  await sync.click()
  await page.waitForFunction(() => document.getElementById("dj-jogbpm-a").textContent === "118.0")
  assert.equal(await target.innerText(), "Mesmo BPM")
  assert.deepEqual(await sync.boundingBox(), syncBounds, "the match never moves Sync")
  await page.locator("#dj-pitch-b").press("ArrowUp")
  await page.waitForFunction(() => document.getElementById("dj-jogbpm-b").textContent !== "118.0")
  assert.match(await target.innerText(), /^alvo /, "a pitch change breaks the match")
}
