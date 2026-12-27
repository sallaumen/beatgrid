// Run from import_versions.exs on a temporary empty library.
import assert from "node:assert/strict"
import {createRequire} from "node:module"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const [base, folder] = process.argv.slice(2)
assert.match(base, /^http:\/\/localhost:\d+$/)
const browser = await webkit.launch()
let context
try {
  context = await browser.newContext({viewport: {width: 1280, height: 720}})
  const page = await context.newPage()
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
  assert.deepEqual(errors, [])
  console.log("Empty library → two local copies on the receipt, by the keyboard alone")
} finally {
  try { await context?.close() } finally { await browser.close() }
}
