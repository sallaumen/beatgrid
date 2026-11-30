import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {renameSync} from "node:fs"
import {observeStudioSignal, measure} from "./vocal_preview_signal.mjs"

const require = createRequire(import.meta.url)
const {url, sides} = JSON.parse(process.argv[2])
const engineNames = process.env.PREVIEW_BROWSER ? [process.env.PREVIEW_BROWSER] : ["chromium", "webkit"]

for (const name of engineNames) {
  const browser = await require(process.env.PLAYWRIGHT_MODULE || "playwright")[name].launch()
  try {
    const page = await browser.newPage()
    page.setDefaultTimeout(10000)
    const errors = []
    page.on("pageerror", e => errors.push(e.message))
    await page.addInitScript(observeStudioSignal)
    await page.goto(url)
    await page.locator("[data-phx-main].phx-connected").waitFor()
    const row = page.locator("[data-vocal-pair]").first()
    const buttons = ["Saída", "Entrada"].map(label => row.getByRole("button", {name: new RegExp("Ouvir " + label)}))
    const control = label => row.getByRole("button", {name: label, exact: true})
    let next = 0
    for (const [index, side] of sides.entries()) {
      for (const mode of ["context", "cue"]) {
        const button = mode === "cue" ? control("Ouvir do CUE") : buttons[index]
        await button.press("Enter")
        const start = mode === "cue" ? side.cue : Math.max(0, side.cue - 1000)
        const duration = await measure(page, next++, side.path, start, name + "/" + index + "/" + mode)
        assert(Math.abs(duration - (Math.min(side.duration || 12000, side.cue + 4000) - start) / 1000) < 0.002)
        assert(await button.evaluate(el => el === document.activeElement), "keyboard focus moved")
      }
    }
    const closed = () => page.waitForFunction(() => window.studioTaps.every(t => t.context.state === "closed"))
    await control("Parar prévia").press("Space")
    await closed()
    await control("Repetir trecho").press("Enter")
    await page.waitForFunction(n => window.studioTaps.length === n + 1, next++)
    await row.getByText("Prévia concluída.").waitFor()
    await closed()

    // Both a real player start and a failed decode must leave the show and the next audition usable.
    await buttons[0].press("Enter")
    await row.getByText("Ouvindo saída.").waitFor()
    await page.getByRole("button", {name: "Ouvir faixas inteiras"}).click()
    await closed()
    await page.waitForFunction(() => document.body.dataset.playing === "true" && !document.querySelector("#player-audio").paused)
    await buttons[1].press("Enter")
    await row.getByText(/Encerre a reprodução/).waitFor()
    await closed()
    await page.locator("#player-bar").getByRole("button", {name: "Fechar"}).click()
    await page.locator("#player-bar").waitFor({state: "hidden"})

    const file = sides[1].path
    renameSync(file, file + ".away")
    try {
      await buttons[1].press("Enter")
      await row.getByText(/Não foi possível ouvir/).waitFor()
    } finally { renameSync(file + ".away", file) }
    await control("Repetir trecho").press("Enter")
    await row.getByText("Ouvindo entrada.").waitFor()
    await page.locator('a[data-phx-link][href="/"]').first().click()
    await page.locator("[data-phx-main].phx-connected #library-workspace").waitFor()
    await closed()
    assert.deepEqual(errors, [])
    await page.close()
    console.log(name + " keyboard, stop, repeat, natural end, show guard, missing file, recovery and unmount passed")
  } finally { await browser.close() }
}
