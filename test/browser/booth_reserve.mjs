// The server dies in the middle of a set. The booth plays the next records from its reserve,
// with Auto and their media clocks running, and hands the queue back when the server returns.
// Hardware output muted.
import assert from "node:assert/strict"
import net from "node:net"
import {createRequire} from "node:module"
import {watchPage} from "./diagnostics.mjs"
import {muteSpeakers} from "./mute_speakers.mjs"

const require = createRequire(import.meta.url)
const playwright = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_FIXTURE_SET: set, BEATGRID_TRACKS, BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && set && BEATGRID_TRACKS, "Start through the SQL sandbox in booth_reserve.exs")
const tracks = BEATGRID_TRACKS.split(",")

// The page reaches the app only through this door. Closing it is the server going away.
function door() {
  const {hostname: host, port} = new URL(base), open = new Set()
  let server, at = 0
  return {
    async open() {
      server = net.createServer(inside => {
        const outside = net.connect({host, port})
        for (const [from, to] of [[inside, outside], [outside, inside]]) {
          open.add(from)
          from.pipe(to)
          from.on("error", () => to.destroy()).on("close", () => { open.delete(from); to.destroy() })
        }
      })
      await new Promise(resolve => server.listen(at, "127.0.0.1", resolve))
      at = server.address().port
      return `http://${host}:${at}`
    },
    async close() {
      const closed = new Promise(resolve => server.close(resolve))
      for (const socket of open) socket.destroy()
      await closed
    },
  }
}

const playing = (page, trackId, fromS = 0, timeout = 30_000) => page.waitForFunction(([id, from]) => {
  const engine = window.__djEngine
  const deck = ["a", "b"].find(d => engine.snapshot()[d].trackId === id && engine.decks[d].audible())
  const at = deck && engine.decks[deck].positionMs() / 1000
  return at > from ? {deck, at} : null
}, [trackId, fromS], {timeout, polling: 100}).then(handle => handle.jsonValue())

for (const name of ["webkit", "chromium"]) {
  const app = door(), browser = await playwright[name].launch()
  let diagnose = () => ""
  try {
    const page = await browser.newPage({viewport: {width: 1440, height: 900}})
    await page.addInitScript(muteSpeakers)
    diagnose = watchPage(page)
    const errors = []
    page.on("pageerror", error => errors.push(error.message))
    await page.goto(`${await app.open()}/discotecagem?set=${set}`)
    await page.locator("[data-phx-main].phx-connected").waitFor()
    await page.waitForFunction(() => window.__djEngine)
    await page.getByRole("button", {name: "Tocar set do início"}).click()
    await playing(page, tracks[0])
    const reserve = page.locator("#dj-reserve")
    // With the server there, the reserve fills in silence.
    const stocked = async () => {
      await page.locator('#dj-reserve[data-records="6"]').waitFor({state: "attached", timeout: 15_000})
      assert.equal(await reserve.textContent(), "")
    }
    await stocked()

    if (shots) await page.screenshot({path: `${shots}/reserve-${name}.png`})
    await app.close()
    await reserve.getByText("Sem servidor").waitFor({timeout: 15_000})

    // Near the end of each record, the next one comes in by itself. Repetir set goes around.
    let previous = tracks[0]
    for (const next of [...tracks.slice(1), tracks[0], tracks[1]]) {
      await page.evaluate(id => {
        const {decks} = window.__djEngine
        Object.values(decks).find(deck => deck.trackId === id).seek(9)
      }, previous)
      const start = await playing(page, next)
      await playing(page, next, start.at + 0.5, 10_000)
      previous = next
    }
    await page.locator("#dj-next-card summary").getByText("Terceira").waitFor({timeout: 10_000})

    if (shots) await page.screenshot({path: `${shots}/reserve-offline-${name}.png`})
    const before = await playing(page, previous)
    await app.open()
    await page.locator("[data-phx-main].phx-connected").waitFor({timeout: 30_000})
    await stocked()
    const after = await playing(page, previous, before.at)
    assert.equal(after.deck, before.deck, "the return of the server moves nothing")
    await page.locator("#dj-queue-title").getByText("Fila 2/5").waitFor({state: "attached", timeout: 10_000})

    // It leaves again just as a passage starts, before the booth has heard what comes after it.
    await page.evaluate(id => {
      const {decks} = window.__djEngine
      Object.values(decks).find(deck => deck.trackId === id).seek(9)
    }, previous)
    await playing(page, tracks[2])
    await app.close()
    await page.evaluate(id => {
      const {decks} = window.__djEngine
      Object.values(decks).find(deck => deck.trackId === id).seek(9)
    }, tracks[2])
    const last = await playing(page, tracks[3])
    await playing(page, tracks[3], last.at + 0.5, 10_000)
    assert.deepEqual(errors, [])
    console.log(`booth reserve in ${name}: five passages without a server past a broken file, the queue back in place, and one more outage mid-passage`)
  } catch (error) {
    console.error(diagnose())
    throw error
  } finally {
    await browser.close()
    await app.close().catch(() => {})
  }
}
