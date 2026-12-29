// drive.mjs <phase> <music folder> <out>. The person's browser keeps its data between phases.
import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {writeFileSync, readFileSync} from "node:fs"
const {webkit} = createRequire(import.meta.url)(process.env.PLAYWRIGHT_MODULE)
const [phase, folder, out] = process.argv.slice(2)
const base = process.env.BASE || "http://localhost:4317"
const browser = await webkit.launchPersistentContext(`${out}/../.profile-${phase === "fresh" ? "fresh" : "kept"}`, {viewport: {width: 1440, height: 900}})
const page = browser.pages()[0] ?? await browser.newPage()
page.setDefaultTimeout(30_000)
const errors = [], say = (...words) => console.log("  ·", ...words)
page.on("pageerror", error => errors.push(error.message))
page.on("dialog", dialog => { say("dialog:", dialog.message().split("\n")[0]); dialog.accept() })
const shot = name => page.screenshot({path: `${out}/${phase}-${name}.png`})
const go = async path => { await page.goto(base + path); await page.locator("[data-phx-main].phx-connected").waitFor() }
const settled = () => page.waitForTimeout(1500)
const plays = async id => {
  const at = () => page.evaluate(id => { const el = document.getElementById(id); return {paused: el.paused, at: el.currentTime, error: el.error?.code ?? null} }, id)
  await page.waitForFunction(id => { const el = document.getElementById(id); return !el.paused && el.currentTime > 0.5 }, id)
  const one = await at(); await page.waitForTimeout(1500); const two = await at()
  assert.ok(two.at > one.at, `${id} stands still`)
  return `${one.at.toFixed(1)}s → ${two.at.toFixed(1)}s`
}
async function bring(count) {
  await go("/importados?origem=local")
  const source = page.getByLabel("Caminho da pasta ou arquivo")
  await source.fill(folder)
  for (const name of [/Refinar títulos com IA/, /Resolver no Soundcharts depois/]) {
    const box = page.getByLabel(name)
    say(`${name.source}: ${await box.isChecked() ? "marcado" : "desmarcado"} de fábrica`)
    await box.setChecked(false)
  }
  await page.getByRole("button", {name: "Pré-visualizar caminho"}).click()
  const go_on = page.locator("#import-run").getByRole("button", {name: new RegExp(`Importar ${count} faixas`)})
  await go_on.waitFor(); await shot("import-preview"); await go_on.click()
  await page.locator("#local-import-receipt").waitFor({timeout: 120_000}); await shot("import-done")
  say("importou", count)
}
const ids = async () => { await go("/"); await page.locator("[data-select]").first().waitFor(); return page.locator("[data-select]").evaluateAll(all => all.map(el => el.dataset.select)) }
const kept = () => page.evaluate(() => JSON.stringify(Object.fromEntries(Object.entries(localStorage).sort()), null, 1))
try {
  if (phase === "fresh") {
    // README, "Ouvir a primeira música sem criar contas"
    await go("/"); await shot("empty"); say("título:", await page.title())
    await bring(3)
    const all = await ids(); assert.equal(all.length, 3)
    await page.locator(`#library-track-${all[0]}`).locator("button").nth(1).click()
    say("player da Biblioteca:", await plays("player-audio")); await shot("first-song")
    // README, "Montar o primeiro set"
    for (const id of all) await page.locator(`[data-select="${id}"]`).click()
    await settled(); await page.locator("#batch-set select").focus()
    await page.locator("#batch-set select").selectOption({label: "Novo set"})
    await page.locator("#batch-set").getByRole("button", {name: "Pôr"}).click()
    await page.waitForURL(/\/set\//)
    const name = page.getByLabel("Nome do set", {exact: true}).first()
    await name.fill("Primeiro set"); await name.press("Enter"); await settled(); await shot("first-set")
    await page.getByText("Ouvir faixas inteiras").first().click()
    say("set no player:", await plays("player-audio"))
    await page.getByRole("link", {name: "Abrir na cabine"}).click()
    await page.waitForURL(/discotecagem/); await page.locator("[data-phx-main].phx-connected").waitFor()
    await page.locator("#dj-preflight-toggle").click(); await page.locator("#dj-preflight").waitFor(); await shot("booth-check")
    await page.locator("#dj-preflight-toggle").click()
    await page.locator('button[phx-click="play_set"]').click()
    say("cabine, deck A:", await plays("dj-audio-a")); await shot("booth-playing")
    await page.getByRole("button", {name: /^Parar/}).first().click().catch(() => say("sem botão Parar visível"))
  }
  if (phase === "old") {
    await bring(4)
    const all = await ids(); assert.equal(all.length, 4)
    await go(`/track/${all[0]}`)
    await page.locator('#track-note textarea').fill("Abre a pista. Não perder."); await settled()
    await page.locator('#track-add-tag input[name="tag"]').fill("Pico da Pista"); await page.locator('#track-add-tag input[name="tag"]').press("Enter"); await settled(); await shot("track")
    await go("/"); await page.locator(`[data-select="${all[1]}"]`).click(); await settled()
    await page.locator("#batch-folder").focus(); await page.locator("#batch-folder").selectOption("mpb")
    await page.locator("#batch-folder").evaluate(el => el.form.requestSubmit()); await settled(); await shot("moved")
    assert.equal(await (await go(`/track/${all[1]}`), page.locator("#track-folder-select").inputValue()), "mpb"); say("faixa movida para MPB")
    await go("/set"); await page.locator("#set-create").click(); await page.locator("#set-title-input").waitFor()
    await page.locator("#set-title-input").fill("Noite de sexta"); await page.locator("#set-title-input").press("Enter"); await settled()
    const set = await page.locator('#set-name input[name="set_id"]').getAttribute("value")
    for (const id of [all[2], all[0], all[3]]) {
      await go(`/set/${set}?track_id=${id}&library=%2F`)
      await page.locator("#set-add-proposed-track").click(); await settled()
    }
    await go("/set"); await shot("set")
    await go("/ajustes"); await page.locator("#ajuste-value-breather_gap_s").fill("7"); await page.locator("#ajuste-save-breather_gap_s").click(); await settled(); await shot("settings")
    await go("/manutencao"); await page.locator("button, a, summary", {hasText: /^\s*Backup/}).first().click(); await page.getByRole("button", {name: "Fazer backup agora"}).click(); await settled(); await shot("backup")
    await go(`/discotecagem?set=${set}`); await page.locator("#dj-set-loop").click(); await settled(); await shot("booth")
    writeFileSync(`${out}/people.json`, JSON.stringify({all, set}))
    writeFileSync(`${out}/browser-before.json`, await kept())
  }
  if (phase === "after" || phase === "oldagain") {
    const {all, set} = JSON.parse(readFileSync(`${out}/people.json`, "utf8"))
    writeFileSync(`${out}/browser-${phase}.json`, await (await go("/"), kept()))
    assert.deepEqual((await ids()).sort(), [...all].sort()); await shot("library")
    await go(`/track/${all[0]}`)
    assert.equal(await page.locator("#track-note textarea").inputValue(), "Abre a pista. Não perder.")
    assert.ok(await page.getByText("Pico da Pista").count(), "the tag is gone"); await shot("track")
    await go(`/track/${all[1]}`); assert.equal(await page.locator("#track-folder-select").inputValue(), "mpb")
    await go(`/set/${set}`); assert.equal(await page.locator("#set-title-input").inputValue(), "Noite de sexta"); await shot("set")
    await go("/ajustes"); assert.equal(parseFloat((await page.locator("#ajuste-value-breather_gap_s").inputValue()).replace(",", ".")), 7)
    await go(`/discotecagem?set=${set}`); await settled()
    assert.equal(await page.locator("#dj-set-loop").getAttribute("aria-pressed"), "false", "Repetir set came back on")
    await page.locator('button[phx-click="play_set"]').click()
    say("cabine, deck A:", await plays("dj-audio-a")); await shot("booth")
    if (phase === "after") for (const path of ["/vistoria", "/grupos", "/painel", "/revisao", "/manutencao", "/jobs", "/sets-online"]) await go(path)
    say("biblioteca, nota, etiqueta, pasta, set, ajuste e Repetir set conferem")
  }
  assert.deepEqual(errors, [])
} catch (error) { await shot("failed").catch(() => {}); say("em", page.url(), "erros da página:", errors); throw error }
finally { await browser.close() }
