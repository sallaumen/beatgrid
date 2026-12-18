import test from "node:test"
import assert from "node:assert/strict"
import {mountFxBooth} from "../../assets/js/dj/fx_booth.js"
import {fakeDocument} from "./fixtures/fake_dom.mjs"
import {mountFxSheet, mixText, citation} from "../../assets/js/dj/fx_sheet.js"
import {catalogList, FX_CATALOG} from "../../assets/js/dj/fx_catalog.js"
import {MIX_CONTROLS, defaultFxSettings, tunedRules, tuningCount} from "../../assets/js/dj/fx_settings.js"

// The bandeja's skeleton as the HEEx renders it (discotecagem_live.ex #dj-fxsheet).
function sheetDoc() {
  const doc = fakeDocument()
  const el = (attrs = {}, children = []) => doc.el(attrs, children)
  const levels = ["baixa", "media", "alta"].map(level => el({"data-level": level, "aria-pressed": "false"}))
  const tabs = ["efeitos", "catalogo"].map(tab => el({"data-sheet-tab": tab, "aria-selected": String(tab === "efeitos")}))
  const panels = {efeitos: el({"data-sheet-panel": "efeitos"}, [el({"data-sheet-mix": ""}), el({"data-sheet-pedals": "voz"}),
    el({"data-sheet-pedals": "banda"}), el({"data-sheet-hint": ""})]), catalogo: el({"data-sheet-panel": "catalogo"}, [el({"data-sheet-catalog": ""})])}
  panels.catalogo.hidden = true
  const root = doc.add("dj-fxsheet", {}, [el({"data-sheet-on": "", "aria-checked": "false"}), ...levels,
    el({"data-sheet-tuning": ""}), el({"data-sheet-clear": ""}), el({"data-previous-medium": ""}), ...tabs, el({"data-sheet-close": ""}),
    panels.efeitos, panels.catalogo, el({"data-sheet-detail": ""})])
  root.hidden = true
  doc.add("dj-fxsheet-toggle", {"aria-expanded": "false"}, [el({"data-fxauto-level": ""})])
  return {doc, root, find: s => root.querySelector(s), all: s => root.querySelectorAll(s)}
}

function mount(settings = defaultFxSettings()) {
  const view = sheetDoc()
  let current = settings
  const writes = []
  const sheet = mountFxSheet({doc: view.doc, read: () => current, write: next => {
    writes.push(next)
    current = next
    sheet.paint()
  }})
  return {...view, sheet, writes, now: () => current}
}

test("every effect in the registry gets one pedal on its lane and one row in the catalog, in catalog order", () => {
  const {all, find} = mount()
  const kinds = all("[data-pedal]").map(el => el.dataset.pedal)
  assert.deepEqual(kinds, catalogList().map(entry => entry.kind))
  for (const entry of catalogList()) {
    assert.equal(find(`[data-sheet-pedals=${entry.layer}]`).querySelector(`[data-pedal=${entry.kind}]`)?.dataset.pedal, entry.kind)
  }
  assert.deepEqual(all("[data-catalog-row]").map(row => row.dataset.catalogRow), kinds)
  // Each row cites where the effect lives in the code, as the registry names it.
  assert.equal(all("[data-catalog-row=picote]").length, 0)
  assert.equal(all("[data-pedal=picote]").length, 0)
  const repete = find("[data-catalog-row=repete]")
  assert.equal(repete.children.at(-1).textContent, citation(FX_CATALOG.repete))
  assert.match(citation(FX_CATALOG.repete), /one_click_fx\.js · REPETE/)
})

test("a pedal's switch takes the effect out of Auto and back, and the tuning is counted and undone", () => {
  const {find, now} = mount({...defaultFxSettings(), level: "alta"})
  const jato = find("[data-pedal=jato]")
  const power = jato.querySelector("[role=switch]")
  assert.equal(power.getAttribute("aria-checked"), "true")
  power.click()
  assert.ok(tunedRules(now()).off.has("jato"))
  assert.equal(jato.dataset.on, "false")
  assert.equal(find("[data-sheet-tuning]").textContent, "1 ajuste seu")
  assert.equal(find("[data-sheet-tuning]").hidden, false)
  assert.equal(find("[data-sheet-clear]").hidden, false)
  find("[data-sheet-clear]").click()
  assert.equal(tuningCount(now()), 0)
  assert.equal(jato.dataset.on, "true")
  assert.equal(find("[data-sheet-tuning]").hidden, true)
})

test("the three bars say how much: one checked, the ones below it lit, and the header stars a tuned level", () => {
  const {find, doc, now} = mount({...defaultFxSettings(), level: "alta"})
  const bars = find("[data-pedal=eco]").querySelectorAll("[data-amount]")
  assert.deepEqual(bars.map(b => b.getAttribute("aria-checked")), ["false", "true", "false"], "normal by default")
  bars[2].click()
  assert.equal(now().effects.eco.amount, "muito")
  assert.deepEqual(bars.map(b => b.dataset.lit), ["true", "true", "true"])
  assert.deepEqual(bars.map(b => b.getAttribute("aria-checked")), ["false", "false", "true"])
  assert.equal(doc.ids["dj-fxsheet-toggle"].querySelector("[data-fxauto-level]").textContent, "Alta*")
  bars[0].click()
  assert.deepEqual(bars.map(b => b.dataset.lit), ["true", "false", "false"])
})

test("the panel names the bars that also change the next sound in Forrodélico Média and Alta", () => {
  const {find} = mount({...defaultFxSettings(), profile: "psy", level: "alta", on: true})
  const group = kind => find(`[data-pedal=${kind}]`).querySelector("[role=radiogroup]")
  const hint = find("[data-sheet-hint]")
  assert.match(hint.textContent, /Horizonte e Reverso.*intensidade/)
  assert.match(hint.textContent, /próximos FX de A e B/)
  assert.equal(group("horizonte").getAttribute("aria-label"), "Horizonte · prioridade e abertura estéreo")
  assert.equal(group("reverso").getAttribute("aria-label"), "Reverso · prioridade e força da preparação")
  assert.equal(group("jato").getAttribute("aria-label"), "Jato · prioridade")
  const maximum = group("horizonte").querySelector("[data-amount=muito]")
  assert.match(maximum.title, /abertura estéreo · Muito/)
  find("[data-sheet-on]").click()
  assert.match(hint.textContent, /Ligue o Auto/)
  find("[data-level=media]").click()
  assert.match(hint.textContent, /intensidade/)
  assert.match(maximum.title, /abertura estéreo/)
  const previous = find("[data-previous-medium]")
  assert.equal(previous.hidden, false)
  previous.click()
  assert.doesNotMatch(hint.textContent, /intensidade/)
  previous.click()
  assert.match(hint.textContent, /intensidade/)
  find("[data-level=baixa]").click()
  assert.doesNotMatch(hint.textContent, /intensidade/)
  assert.equal(group("horizonte").getAttribute("aria-label"), "Horizonte · prioridade")
  assert.equal(maximum.title, "Horizonte · prioridade · Muito")
  const other = mount({...defaultFxSettings(), profile: "space", level: "alta", on: true})
  assert.doesNotMatch(other.find("[data-sheet-hint]").textContent, /intensidade/)
})

test("bar keyboard endpoints move focus with the value without rewriting at the limits", () => {
  const {find, doc, now, writes} = mount({...defaultFxSettings(), profile: "psy", level: "alta", on: true})
  const bars = find("[data-pedal=horizonte]").querySelectorAll("[data-amount]")
  const press = (key, modifiers = {}) => {
    const event = Object.assign(new Event("keydown", {cancelable: true}), {key, ...modifiers})
    doc.activeElement.dispatchEvent(event)
    return event.defaultPrevented
  }
  bars[1].click()
  bars[1].focus()
  assert.equal(press("End"), true)
  assert.equal(doc.activeElement, bars[2])
  assert.equal(now().effects.horizonte.amount, "muito")
  const count = writes.length
  assert.equal(press("ArrowRight"), true)
  assert.equal(press("Home", {ctrlKey: true}), false)
  assert.equal(writes.length, count)
  assert.equal(press("Home"), true)
  assert.equal(doc.activeElement, bars[0])
  assert.equal(now().effects.horizonte.amount, "pouco")
  assert.equal(press("ArrowUp"), true)
  assert.equal(doc.activeElement, bars[1])
  assert.equal(bars[1].getAttribute("aria-checked"), "true")
})

test("a ceiling shows on the rare effects only and follows the detail's choice", () => {
  const {find, now} = mount({...defaultFxSettings(), level: "alta"})
  assert.equal(find("[data-pedal=eco]").querySelector("[data-pedal-cap]"), null)
  const repete = find("[data-pedal=repete]")
  const cap = repete.querySelector("[data-pedal-cap]")
  assert.equal(cap.textContent, `≤${tunedRules(now()).repeteMax}`)
  repete.querySelector("[data-pedal-name]").click()
  const detail = find("[data-sheet-detail]")
  assert.equal(detail.hidden, false)
  const one = detail.querySelectorAll("[aria-pressed]").find(b => b.textContent === "1")
  one.click()
  assert.equal(tunedRules(now()).repeteMax, 1)
  assert.equal(cap.textContent, "≤1")
  assert.equal(find("[data-catalog-row=repete]").children[4].textContent, "até 1")
})

test("the level buttons and the mix ranges write new settings; the ranges read the tuned rules", () => {
  const {find, all, now} = mount()
  all("[data-level]").find(b => b.dataset.level === "alta").click()
  assert.equal(now().level, "alta")
  assert.deepEqual(all("[data-level]").map(b => b.getAttribute("aria-pressed")), ["false", "false", "true"])
  const atOnce = find("[data-mix=atOnce]")
  assert.equal(String(atOnce.value), String(tunedRules(now()).atOnce))
  atOnce.value = "1"
  atOnce.dispatchEvent(new Event("input"))
  assert.equal(tunedRules(now()).atOnce, 1)
})

test("the per-track control announces the effective limit, including instrumental fills", () => {
  const {find} = mount()
  const input = find("[data-mix=budget]")
  const output = input.parentNode.children[0].children[0]
  const reads = expected => {
    assert.equal(output.textContent, expected)
    assert.equal(input.getAttribute("aria-valuetext"), expected)
  }
  reads("até 14")
  find("[data-level=alta]").click()
  reads("até 20")
  input.value = "48"
  input.dispatchEvent(new Event("input"))
  reads("até 48")
  find("[data-sheet-clear]").click()
  reads("até 20")
})

test("open, Escape and the close button: the opener says whether the sheet is open", () => {
  const {root, doc, find} = mount()
  const opener = doc.ids["dj-fxsheet-toggle"]
  opener.click()
  assert.equal(root.hidden, false)
  assert.equal(opener.getAttribute("aria-expanded"), "true")
  const escape = Object.assign(new Event("keydown"), {key: "Escape", preventDefault() {}})
  root.dispatchEvent(escape)
  assert.equal(root.hidden, true)
  assert.equal(opener.getAttribute("aria-expanded"), "false")
  opener.click()
  find("[data-sheet-close]").click()
  assert.equal(root.hidden, true)
})

test("the Catálogo tab swaps the panels", () => {
  const {find, all} = mount()
  all("[data-sheet-tab]").find(t => t.dataset.sheetTab === "catalogo").click()
  assert.equal(find("[data-sheet-panel=catalogo]").hidden, false)
  assert.equal(find("[data-sheet-panel=efeitos]").hidden, true)
})

test("tab navigation owns its arrows and leaves the other booth keys alone", () => {
  const {doc, all, find} = mount()
  const [effects, catalog] = all("[data-sheet-tab]")
  const press = (tab, key) => {
    const event = Object.assign(new Event("keydown", {cancelable: true}), {key})
    tab.dispatchEvent(event)
    return event.defaultPrevented
  }

  assert.equal(press(effects, "ArrowRight"), true)
  assert.equal(doc.activeElement, catalog)
  assert.equal(catalog.getAttribute("aria-selected"), "true")
  assert.equal(catalog.tabIndex, 0)
  assert.equal(effects.tabIndex, -1)
  assert.equal(find("[data-sheet-panel=catalogo]").hidden, false)
  for (const [from, key, to] of [[catalog, "ArrowRight", effects], [effects, "ArrowLeft", catalog],
    [catalog, "Home", effects], [effects, "End", catalog]]) {
    assert.equal(press(from, key), true)
    assert.equal(doc.activeElement, to)
  }
  assert.equal(press(catalog, "e"), false)
})

test("thresholds read as the DJ says them", () => {
  const control = key => MIX_CONTROLS.find(c => c.key === key)
  assert.equal(mixText(control("minGapBeats"), 1), "1 tempo")
  assert.equal(mixText(control("minGapBeats"), 1.5), "1,5 tempo")
  assert.equal(mixText(control("introBeats"), 16), "16 tempos")
  assert.equal(mixText(control("introBeats"), 0), "0 tempos")
  assert.equal(mixText(control("budget"), 44), "até 44")
  assert.equal(mixText(control("atOnce"), 3), "3")
})

test("comparing profiles leaves playback untouched until confirmation and allows cancelling a pending switch", () => {
  const {doc, root, find} = sheetDoc()
  const views = ["current", "candidate"].map(side => doc.el({["data-profile-" + side]: ""}))
  const buttons = ["apply", "cancel", "status", "choices"].map(name => doc.el({["data-profile-" + name]: ""}))
  root.append(doc.el({"data-profile-desk": ""}, [...views, ...buttons]))
  let current = {...defaultFxSettings(), on: true}
  let pending = null
  const sheet = mountFxSheet({doc, read: () => current, write: next => { pending = next; sheet.paint() },
    pending: () => pending, cancelPending: () => { pending = null; sheet.paint() }})
  sheet.open()
  find("[data-profile-choice=pulse]").click()
  assert.equal(pending, null)
  assert.equal(views[0].dataset.style, "classic")
  assert.equal(views[1].dataset.style, "pulse")
  const state = () => views[1].querySelector("[data-profile-state]").textContent
  assert.equal(state(), "Comparação")
  const priorities = views[1].querySelectorAll("[data-weight]")
  assert.deepEqual(priorities.map(el => el.textContent), ["Muito", "Normal", "Normal"])
  find("[data-profile-apply]").focus()
  find("[data-profile-apply]").click()
  assert.ok(doc.activeElement === find("[data-profile-cancel]"))
  assert.equal(pending.profile, "pulse")
  assert.equal(views[0].dataset.style, "classic")
  assert.match(find("[data-profile-status]").textContent, /frase segura/)
  assert.equal(state(), "Próxima frase segura")
  find("[data-profile-choice=voice]").click()
  assert.equal(state(), "Comparação")
  assert.equal(find("[data-profile-choice=pulse]").getAttribute("aria-label"), "Zabumba · próxima frase segura")
  assert.equal(pending.profile, "pulse")
  find("[data-profile-cancel]").click()
  assert.equal(find("[data-profile-choice=pulse]").getAttribute("aria-label"), "Zabumba")
  assert.equal(pending, null)
  assert.equal(find("[data-profile-cancel]").hidden, true)
  assert.ok(doc.activeElement === find("[data-profile-apply]"))
  find("[data-profile-apply]").click()
  current = {...pending, effects: {eco: {on: false}, pingpong: {amount: "muito"}, salao: {on: false}}}
  pending = null
  sheet.paint()
  assert.match(find("[data-profile-status]").textContent, /Cantador/)
  const shown = views[0].querySelectorAll("[data-priority]").filter(el => !el.parentNode.hidden)
  assert.deepEqual(shown.map(el => el.dataset.priority), ["pingpong", "phaser", "subida"])
  assert.equal(shown[0].querySelector("[data-weight]").textContent, "Muito")
  sheet.destroy()
})

test("the pending handover returns to the queued comparison without replacing or applying it", () => {
  const {doc, root, find} = sheetDoc()
  const keys = ["current", "candidate", "apply", "cancel", "status", "choices", "handover", "from", "to"]
  root.append(doc.el({"data-profile-desk": ""}, keys.map(key => doc.el({["data-profile-" + key]: ""}))))
  const handover = find("[data-profile-handover]")
  handover.hidden = true
  let current = {...defaultFxSettings(), on: true}, queued = null
  const sheet = mountFxSheet({doc, read: () => current, pending: () => queued,
    write: next => { queued = next; sheet.paint() },
    cancelPending: () => { queued = null; sheet.paint() }})
  sheet.open()
  assert.equal(handover.hidden, true)
  const choose = id => find(`[data-profile-choice=${id}]`).click()
  const use = () => find("[data-profile-apply]").click()
  choose("pulse")
  use()
  const original = queued
  choose("voice")
  assert.equal(handover.hidden, false)
  assert.equal(find("[data-profile-from]").textContent, "Minha mesa")
  assert.equal(find("[data-profile-to]").textContent, "Zabumba")
  handover.click()
  assert.equal(find("[data-profile-candidate]").dataset.style, "pulse")
  assert.ok(doc.activeElement === find("[data-profile-choice=pulse]"))
  assert.equal(queued, original)
  assert.equal(find("[data-profile-current]").dataset.style, "classic")

  choose("psy")
  use()
  assert.equal(find("[data-profile-to]").textContent, "Forrodélico")
  find("[data-profile-cancel]").click()
  assert.equal(handover.hidden, true)
  use()
  handover.click()
  current = queued
  queued = null
  sheet.paint()
  assert.equal(handover.hidden, true)
  assert.equal(find("[data-profile-current]").dataset.style, "psy")
  assert.ok(doc.activeElement === find("[data-profile-choice=classic]"))
  sheet.destroy()
})

test("a switch with no safe phrase left on the record reads as waiting for the next record", () => {
  const {doc, root, find} = sheetDoc()
  const keys = ["current", "candidate", "apply", "cancel", "status", "choices", "handover", "from", "to", "when"]
  root.append(doc.el({"data-profile-desk": ""}, keys.map(key => doc.el({["data-profile-" + key]: ""}))))
  const current = {...defaultFxSettings(), on: true}
  let queued = null, onLoad = true
  const sheet = mountFxSheet({doc, read: () => current, pending: () => queued, pendingOnLoad: () => onLoad,
    write: next => { queued = next; sheet.paint() }, cancelPending: () => { queued = null; sheet.paint() }})
  sheet.open()
  find("[data-profile-choice=pulse]").click()
  find("[data-profile-apply]").click()
  const texts = () => [find("[data-profile-candidate]").querySelector("[data-profile-state]").textContent, find("[data-profile-when]").textContent,
    find("[data-profile-status]").textContent, find("[data-profile-choice=pulse]").getAttribute("aria-label"),
    find("[data-profile-handover]").getAttribute("aria-label")]
  assert.deepEqual(texts(), ["Próxima faixa", "Próxima faixa", "Zabumba na próxima faixa", "Zabumba · próxima faixa",
    "Comparar troca de Minha mesa para Zabumba na próxima faixa"])
  onLoad = false
  sheet.paint()
  assert.deepEqual(texts(), ["Próxima frase segura", "Próxima frase segura", "Zabumba na próxima frase segura", "Zabumba · próxima frase segura",
    "Comparar troca de Minha mesa para Zabumba na próxima frase segura"])
  sheet.destroy()
})

test("following a priority locates the current pedal without applying the comparison or touching Auto", () => {
  const {doc, root, find} = sheetDoc()
  const keys = ["current", "candidate", "apply", "cancel", "status", "choices"]
  root.append(doc.el({"data-sheet-tab": "perfis"}),
    doc.el({"data-profile-desk": "", "data-sheet-panel": "perfis"}, keys.map(key => doc.el({["data-profile-" + key]: ""}))))
  const current = {...defaultFxSettings(), profile: "voice", on: true}
  const sheet = mountFxSheet({doc, read: () => current, write: () => assert.fail("navigation must be silent")})
  sheet.open()
  for (const [side, kind] of [["current", "eco"], ["candidate", "acento"]]) {
    find("[data-sheet-tab=perfis]").click()
    find("[data-profile-choice=pulse]").click()
    const priority = find(`[data-profile-${side}]`).querySelector(`[data-priority=${kind}]`)
    assert.match(priority.getAttribute("aria-label"), /Cantador/)
    priority.click()
    assert.equal(find("[data-sheet-tab=efeitos]").getAttribute("aria-selected"), "true")
    const pedal = find(`[data-pedal=${kind}]`)
    assert.ok(doc.activeElement === pedal.querySelector("[data-pedal-name]"))
    assert.equal(pedal.querySelector("[role=switch]").disabled, side === "candidate")
  }
  assert.equal(find("[data-profile-candidate]").dataset.style, "pulse")
  sheet.destroy()
})

test("a profile never offers a switch, a weight or a new ceiling for an excluded effect", () => {
  const {find} = mount({...defaultFxSettings(), profile: "voice"})
  assert.equal(find("[data-catalog-row=salao]").children[4].textContent, "até 2")
  const repete = find("[data-pedal=repete]")
  assert.equal(repete.querySelector("[role=switch]").disabled, true)
  assert.ok(repete.querySelectorAll("[data-amount]").every(button => button.disabled))
  repete.querySelector("[data-pedal-name]").click()
  assert.equal(find("[data-sheet-detail]").querySelector("[aria-pressed]"), null)
  assert.equal(find("[data-pedal=eco]").querySelector("[role=switch]").disabled, false)
})

test("Forrodélico at Baixa has no fills, so the sheet greys Varredura instead of offering a switch that plays nothing", () => {
  const sweep = level => mount({...defaultFxSettings(), profile: "psy", level}).find("[data-pedal=varredura]")
  for (const [level, greyed] of [["baixa", true], ["media", false], ["alta", false]]) {
    const pedal = sweep(level)
    assert.equal(pedal.dataset.uses, String(!greyed), level)
    assert.equal(pedal.querySelector("[role=switch]").disabled, greyed, level)
    assert.ok(pedal.querySelectorAll("[data-amount]").every(button => button.disabled === greyed), level)
  }
  assert.equal(sweep("baixa").querySelector("[role=radiogroup]").dataset.amountLabel, "Fora do perfil")
  assert.equal(mount({...defaultFxSettings(), profile: "psy", level: "baixa"}).find("[data-pedal=phaser]").dataset.uses, "true")
})

test("a profile handover returns focus from a retired control to its pedal or open detail", () => {
  const {doc, find} = sheetDoc()
  const original = {...defaultFxSettings(), level: "alta"}
  let current = original
  const sheet = mountFxSheet({doc, read: () => current, write: () => assert.fail("focus must not change a setting")})
  const pedal = find("[data-pedal=repete]"), name = pedal.querySelector("[data-pedal-name]")
  const detail = find("[data-sheet-detail]")
  sheet.open()
  pedal.querySelector("[data-amount=normal]").focus()
  current = {...original, profile: "voice"}
  sheet.paint()
  assert.ok(doc.activeElement === name)
  current = original
  sheet.paint()
  name.click()
  detail.querySelector("[aria-pressed]").focus()
  current = {...original, profile: "voice"}
  sheet.paint()
  assert.ok(doc.activeElement === detail)
})

test("a locked comparison follows the recording across decks and refreshes, even without storage", async () => {
  const {mountProfileDraw} = await import("../../assets/js/dj/fx_profile_panel.js")
  const checkbox = fakeDocument().el()
  const prefs = new Map()
  const storage = {getItem: k => prefs.get(k), setItem: (k,v) => prefs.set(k, v)}
  const draw = mountProfileDraw(checkbox, storage)
  checkbox.checked = true
  checkbox.dispatchEvent(new Event("change"))
  const again = mountProfileDraw(fakeDocument().el(), storage)
  assert.equal(draw("record-1"), again("record-1"))
  assert.notEqual(draw("record-1"), draw("record-2"))
  assert.equal(mountProfileDraw(checkbox, storage, 12)("record-2"), 12)
  const refused = mountProfileDraw(checkbox, {getItem() { throw Error() }, setItem() { throw Error() }})
  checkbox.checked = true
  checkbox.dispatchEvent(new Event("change"))
  assert.equal(refused("record-1"), draw("record-1"))
})

test("changing sets while a profile save is in flight isolates busy state and late failures", async () => {
  const {doc, root, find} = sheetDoc()
  const keys = ["current", "candidate", "choices", "apply", "cancel", "status", "save", "clear", "recall", "error", "set"]
  root.append(doc.el({"data-profile-desk": ""}, keys.map(key => doc.el({["data-profile-" + key]: ""}))))
  const requests = []
  let id = "first"
  const profileSet = {read: () => ({id, profile: "roots"}),
    save: (set, value) => new Promise(finish => requests.push({set, value, finish}))}
  const sheet = mountFxSheet({doc, read: defaultFxSettings, write: () => {}, profileSet})
  const save = find("[data-profile-save]"), clear = find("[data-profile-clear]")
  save.click()
  assert.ok(save.disabled && clear.disabled)
  id = "second"
  sheet.refreshSet()
  assert.equal(clear.disabled, false)
  clear.click()
  assert.deepEqual(requests.map(r => [r.set, r.value]), [["first", "classic"], ["second", ""]])
  requests[0].finish(false)
  await Promise.resolve()
  assert.ok(save.disabled && clear.disabled)
  assert.equal(find("[data-profile-error]").textContent, "")
  requests[1].finish(false)
  await Promise.resolve()
  assert.equal(save.disabled, false)
  assert.match(find("[data-profile-error]").textContent, /Tente de novo/)
  sheet.destroy()
})

test("the track limit slider can move down one step and return to the real preset including fills", () => {
  const {find, now} = mount()
  const input = find("[data-mix=budget]")
  for (const [level, limit] of [["media", 14], ["alta", 20]]) {
    find("[data-level=" + level + "]").click()
    assert.equal(Number(input.value), limit)
    const step = Number(input.getAttribute("step"))
    assert.equal((limit - Number(input.getAttribute("min"))) % step, 0)
    input.value = String(limit - step)
    input.dispatchEvent(new Event("input"))
    assert.equal(tunedRules(now()).trackLimit, limit - step)
    input.value = String(limit)
    input.dispatchEvent(new Event("input"))
    assert.equal(tuningCount(now()), 0)
    assert.equal(Number(input.value), limit)
  }
})

test("a catalog name locates the pedal without changing Auto, with one Tab stop for amount", () => {
  const {doc, sheet, find, writes} = mount({...defaultFxSettings(), level: "alta"})
  sheet.open()
  find("[data-sheet-tab=catalogo]").click()
  find("[data-catalog-pedal=eco]").click()
  const pedal = find("[data-pedal=eco]")
  assert.equal(doc.activeElement, pedal.querySelector("[data-pedal-name]"))
  assert.equal(find("[data-sheet-panel=efeitos]").hidden, false)
  assert.deepEqual(writes, [])
  const bars = pedal.querySelectorAll("[data-amount]")
  assert.deepEqual(bars.map(b => b.tabIndex), [-1, 0, -1])
  bars[2].click()
  assert.deepEqual(bars.map(b => b.tabIndex), [-1, -1, 0])
})

test("pedals follow both engine reports through lookahead, return, seek and teardown", t => {
  const {doc, find} = sheetDoc()
  const decks = Object.fromEntries(["a", "b"].map(d => [d, {positionMs: () => 0, audible: () => false}]))
  const fx = mountFxBooth({doc, engine: {decks}, track: () => null, storage: null, log: () => {}})
  t.after(() => fx.destroy())
  const pedal = find("[data-pedal=eco]")
  const name = pedal.querySelector("[data-pedal-name]")
  const a = pedal.querySelector("[data-pedal-live=a]")
  const b = pedal.querySelector("[data-pedal-live=b]")
  const report = {kind: "eco", startMs: 100, endMs: 300, plan: {repeats: [{atMs: 300}], tailEndMs: 500}}
  fx.event({...report, deck: "a", moveId: "voz@0", state: "armed"})
  fx.event({...report, deck: "b", state: "on"})
  doc.ids["dj-fxsheet-toggle"].click()
  assert.equal(a.textContent, "A Auto")
  assert.equal(b.textContent, "B Mão")
  fx.paint("b", 299)
  assert.equal(b.dataset.state, "armed")
  fx.paint("b", 300)
  assert.equal(b.dataset.state, "on")
  assert.match(name.getAttribute("aria-label"), /A Auto armado.*B Mão soando/)
  fx.event({...report, deck: "b", state: "off", reason: "moved"})
  assert.equal(b.hidden, true)
  assert.equal(a.hidden, false)
  fx.event({...report, deck: "a", state: "off", reason: "hand", moveId: "voz@0"})
  assert.equal(a.hidden, true)
  assert.doesNotMatch(name.getAttribute("aria-label"), /armado|soando/)
  const repeat = find("[data-pedal=repete]").querySelector("[data-pedal-live=a]")
  fx.event({deck: "a", kind: "repete", state: "on", startMs: 500, plan: {captureEndMs: 650, repeats: 3}})
  fx.paint("a", 600)
  assert.equal(repeat.dataset.state, "armed")
  fx.paint("a", 650)
  assert.equal(repeat.dataset.state, "on")
  fx.event({deck: "a", kind: "repete", state: "off", reason: "done"})
  assert.equal(repeat.hidden, true)
  fx.event({...report, deck: "b", state: "armed"})
  fx.destroy()
  assert.equal(b.hidden, true)
})

test("Plateia stays discoverable as a manual pad without offering nonfunctional Auto controls", () => {
  const {find, writes} = mount({...defaultFxSettings(), level: "alta"})
  const pad = find("[data-pedal=plateia]")
  assert.ok(!pad.querySelector("[role=switch]"))
  assert.ok(!pad.querySelector("[data-amount]"))
  assert.ok(!pad.querySelector("[data-pedal-cap]"))
  assert.equal(pad.querySelector("[data-pedal-manual]").textContent, "Manual")
  assert.equal(find("[data-catalog-row=plateia]").children.at(-2).textContent, "Manual")
  const name = pad.querySelector("[data-pedal-name]")
  name.click()
  assert.equal(name.getAttribute("aria-expanded"), "true")
  assert.equal(writes.length, 0)
})

test("instrumental entries at Baixa describe the passage and show the profile's effective ceiling", () => {
  for (const [profile, kinds] of [["roots", ["calor", "foco", "acento"]], ["space", ["horizonte", "oitava", "suspensao"]]]) {
    const {find} = mount({...defaultFxSettings(), profile, level: "baixa"})
    for (const kind of kinds) {
      const row = find(`[data-catalog-row=${kind}]`)
      assert.match(row.children.at(-2).textContent, /^até [12]$/)
      assert.doesNotMatch(row.children.at(-3).textContent, /na (Média|Alta)/)
    }
  }
})

test("edits take effect now and only verified saves restore the tuning after a reload", t => {
  const saved = new Map()
  let fail = "ignore"
  const storage = {getItem: k => saved.get(k) ?? null, setItem(k, v) {
    if (fail === "throw") throw new Error("quota")
    if (!fail) saved.set(k, v)
  }}
  function load() {
    const {doc, root, find} = sheetDoc()
    root.append(doc.el({"data-sheet-save": ""}), doc.el({"data-sheet-status": ""}))
    const decks = Object.fromEntries(["a", "b"].map(d => [d, {positionMs: () => 0, audible: () => false}]))
    const fx = mountFxBooth({doc, engine: {decks, programDeck: () => null, snapshot: () => ({})},
      track: () => null, storage, log: () => {}})
    t.after(() => fx.destroy())
    const toggle = () => doc.ids["dj-fxsheet-toggle"].click()
    toggle()
    return {fx, find, toggle, save: find("[data-sheet-save]"), status: find("[data-sheet-status]")}
  }
  const {fx, find, toggle, save, status} = load()
  const budget = find("[data-mix=budget]")
  const edit = n => { budget.value = String(n); budget.dispatchEvent(new Event("input")) }
  edit(8)
  assert.equal(tunedRules(fx.settings()).trackLimit, 8)
  assert.match(status.textContent, /não salvas/)
  toggle()
  toggle()
  assert.equal(String(budget.value), "8")
  for (fail of ["ignore", "throw"]) {
    save.click()
    assert.match(status.textContent, /Tente de novo/)
    assert.equal(save.disabled, false)
    assert.equal(tunedRules(fx.settings()).trackLimit, 8)
  }
  fail = null
  find("[data-sheet-on]").click()
  assert.equal(load().fx.settings().mix.budget, undefined)
  save.click()
  assert.match(status.textContent, /OK/)
  assert.equal(save.disabled, true)
  assert.equal(load().fx.settings().mix.budget, 8)
  edit(10)
  assert.doesNotMatch(status.textContent, /OK/)
  assert.equal(load().fx.settings().mix.budget, 8)
  edit(8)
  assert.equal(save.disabled, true)
})

test("a manually raised priority wins a tie in the profile summary until the DJ restores the preset", () => {
  const {doc, root, find} = sheetDoc()
  const keys = ["current", "candidate", "apply", "cancel", "status", "choices"]
  root.append(doc.el({"data-profile-desk": ""}, keys.map(key => doc.el({["data-profile-" + key]: ""}))))
  let current = {...defaultFxSettings(), profile: "psy", level: "alta", on: true}
  const sheet = mountFxSheet({doc, read: () => current, write: next => { current = next; sheet.paint() }})
  sheet.open()
  const top = () => find("[data-profile-current]").querySelectorAll("[data-priority]").map(el => el.dataset.priority)
  const original = top()
  assert.deepEqual(original, ["reverso", "dub", "radio"])
  const pedal = find("[data-pedal=horizonte]")
  pedal.querySelector("[data-amount=muito]").click()
  assert.deepEqual(top(), ["horizonte", "reverso", "dub"])
  pedal.querySelector("[data-amount=normal]").click()
  assert.deepEqual(top(), original)
  sheet.destroy()
})
