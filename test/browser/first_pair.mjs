// Run from import_versions.exs on a temporary empty library. Both WAVs are silent.
import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {muteSpeakers} from "./mute_speakers.mjs"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const [base, folder] = process.argv.slice(2)
assert.match(base, /^http:\/\/localhost:\d+$/)
const browser = await webkit.launch()
let context
try {
  context = await browser.newContext({viewport: {width: 1280, height: 720}})
  const page = await context.newPage()
  await page.addInitScript(muteSpeakers)
  await page.route("**/*", route =>
    new URL(route.request().url()).origin === base ? route.continue() : route.abort())
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.goto(base)
  await page.locator("[data-phx-main].phx-connected").waitFor()
  const importLink = page.getByRole("link", {name: "Importar arquivos", exact: true})
  await page.locator("#library-empty a:focus").waitFor()
  assert.ok(await importLink.evaluate(el => el === document.activeElement))
  await page.keyboard.press("Enter")
  await page.locator("#local-source:focus").waitFor()
  await page.keyboard.insertText(folder)
  await page.keyboard.press("Enter")
  await page.locator("#import-preview-title:focus").waitFor()
  await page.keyboard.press("Tab")
  const confirm = page.locator("#import-run").getByRole("button", {name: /Importar 2 faixas/})
  assert.ok(await confirm.evaluate(button => button === document.activeElement))

  // Leaving an editor with a held Enter only focuses the copy decision.
  const title = page.locator('#import-run input[name$="[title]"]').first()
  await title.focus()
  try {
    await page.keyboard.down("Enter")
    await page.keyboard.down("Enter")
  } finally {
    await page.keyboard.up("Enter")
  }
  assert.ok(await confirm.evaluate(button => button === document.activeElement))
  await page.keyboard.press("Enter")
  const receipt = page.locator("#local-import-receipt")
  await receipt.waitFor()
  const ids = await receipt.locator("a[href^='/track/']").evaluateAll(links =>
    links.map(link => new URL(link.href).pathname.split("/").at(-1)))
  assert.equal(new Set(ids).size, 2)
  await page.locator("#local-pair-title:focus").waitFor()
  await page.keyboard.press("Tab")
  assert.ok(await page.locator("#local-first-pair").evaluate(el => el === document.activeElement))
  await page.keyboard.press("Enter")
  await page.waitForURL(url => url.pathname === "/discotecagem" && url.searchParams.has("set"))
  await page.waitForFunction(() => !!window.__djEngine)
  await page.getByRole("button", {name: "Tocar set do início"}).waitFor()
  assert.ok(await page.evaluate(() => ["a", "b"].every(d => document.querySelector("#dj-audio-" + d).paused)))
  await page.keyboard.press("t")
  await page.waitForFunction(([first, second]) => {
    const {a, b, hintReady} = window.__djEngine.snapshot()
    return a.trackId === first && b.trackId === second && hintReady &&
      document.querySelector("#dj-audio-a").currentTime > 0.2 && document.querySelector("#dj-audio-b").paused
  }, ids)
  await page.keyboard.press("t")
  await page.locator("#dj-log p").filter({hasText: "(manual) → deck B"}).first().waitFor({state: "attached"})
  await page.waitForFunction(second => {
    const {activeDeck, transitioning, b} = window.__djEngine.snapshot()
    return activeDeck === "b" && !transitioning && b.trackId === second && b.playing
  }, ids[1])
  const start = await page.locator("#dj-audio-b").evaluate(el => el.currentTime)
  await page.waitForFunction(([second, from]) => {
    const el = document.querySelector("#dj-audio-b")
    return window.__djEngine.snapshot().b.trackId === second && !el.paused && el.currentTime > from + 0.3
  }, [ids[1], start], {timeout: 10_000})
  assert.deepEqual(errors, [])
  console.log("Empty library → two local copies → A playing, B armed → T starts B")
} finally {
  try { await context?.close() } finally { await browser.close() }
}
