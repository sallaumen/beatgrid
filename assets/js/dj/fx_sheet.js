// The bandeja: the bottom sheet where the DJ tunes Auto for both decks while playing.
// Everything it lists comes from the registry (fx_catalog.js) and every control writes
// a new settings object (fx_settings.js); fx_booth.js replans both decks immediately,
// so the pauta of both decks redraws as the DJ moves a control. Nothing here plays sound.
//   read()       the current settings
//   write(next)  pick a profile or switch Auto
//   edit(next)   update the live tuning until an explicit local save

import {mountProfilePanel} from "./fx_profile_panel.js"
import {AUTO_LEVELS} from "./fx_visuals.js"
import {catalogList} from "./fx_catalog.js"
import {FX_AMOUNTS, FX_CAPS, MIX_CONTROLS, clearTuning, effectAmount, levelUses, setEffect, setLevel, setMix, setOn, setPreviousMedium, trackCaps, tunedRules,
  tuningCount} from "./fx_settings.js"

const AMOUNT_NAMES = Object.freeze({pouco: "Pouco", normal: "Normal", muito: "Muito"})
const PRESENCE_LABELS = Object.freeze({horizonte: "abertura estéreo", reverso: "força da preparação"})
const LAYER_NAMES = Object.freeze({voz: "voz", banda: "banda"})

// A pedal can be in use on both decks, even when excluded from Auto.
function pedalActivity(name, make) {
  const label = name.getAttribute("aria-label")
  const line = make("span", {class: "booth-fxactivity"})
  const lamps = {}
  for (const deck of ["a", "b"]) {
    const lamp = make("span", {"data-pedal-live": deck})
    lamp.hidden = true
    lamps[deck] = lamp
    line.append(lamp)
  }
  name.append(line)
  return (deck, state, automatic) => {
    const lamp = lamps[deck]
    if (state === "off" && lamp.hidden) return
    lamp.hidden = state === "off"
    lamp.dataset.state = state
    lamp.textContent = lamp.hidden ? "" : deck.toUpperCase() + (automatic ? " Auto" : " Mão")
    const text = Object.values(lamps).filter(el => !el.hidden)
      .map(el => el.textContent + (el.dataset.state === "on" ? " soando" : " armado")).join(" · ")
    name.title = text
    name.setAttribute("aria-label", text ? label + ". " + text : label)
  }
}

export function mountFxSheet({doc, read, write, edit = write, state = () => "clean", save, totals, pending = () => null, pendingOnLoad = () => false, cancelPending = () => {}, profileSet, compare}) {
  const byId = id => doc.getElementById(id)
  const root = byId("dj-fxsheet"), opener = byId("dj-fxsheet-toggle")
  if (!root) return null
  const find = selector => root.querySelector(selector)
  const aborts = new AbortController()
  const on = (el, type, fn) => el?.addEventListener(type, fn, {signal: aborts.signal})
  const make = (tag, attrs = {}, text = null) => {
    const el = doc.createElement(tag)
    for (const [name, value] of Object.entries(attrs)) el.setAttribute(name, value)
    if (text != null) el.textContent = text
    return el
  }
  const entries = catalogList()
  const profiles = mountProfilePanel({read, write, pending, pendingOnLoad, cancelPending, profileSet, entries, find, on, make, opener, compare, locate,
    visible: () => !root.hidden && !find("[data-profile-desk]").hidden})
  const pedals = new Map() // kind → {el, power, name, bars, cap}
  const mixes = new Map() // key → {input, output}
  const caps = new Map() // kind → catalog cell
  let picked = null // the kind whose detail is open

  // The thresholds for the whole night, each a range with its value said beside it.
  const mixRoot = find("[data-sheet-mix]")
  const descriptions = {
    atOnce: "Limita os efeitos simultâneos. Conflitos entre efeitos ainda bloqueiam a sobreposição.",
    budget: "Teto por faixa. Os apoios de Acento têm limite próprio.",
    minGapBeats: "Pausa mínima entre frases para uma resposta do Auto.",
    introBeats: "Tempos livres antes do primeiro efeito automático."
  }
  for (const control of MIX_CONTROLS) {
    const label = make("label", {class: "booth-fxmix-control"})
    const head = make("span", {class: "booth-fxmix-head"}, control.label)
    const output = make("output", {class: "booth-fxmix-value"})
    head.append(output)
    const input = make("input", {type: "range", min: control.min, max: control.max, step: control.step,
      "data-mix": control.key, "aria-label": control.label})
    input.title = descriptions[control.key]
    input.setAttribute("aria-description", input.title)
    on(input, "input", () => edit(setMix(read(), control.key, Number(input.value))))
    label.append(head, input)
    mixRoot?.append(label)
    mixes.set(control.key, {input, output, control})
  }

  // One pedal per effect: on/off, how much (three bars), the ceiling where the effect is rare.
  for (const entry of entries) {
    const el = make("div", {class: "booth-fxpedal", "data-pedal": entry.kind})
    const name = make("button", {type: "button", class: "booth-fxpedal-name", "data-pedal-name": "", "aria-expanded": "false",
      "aria-controls": "dj-fxsheet-detail", "aria-label": `${entry.name}: o que faz e onde entra`}, entry.name)
    on(name, "click", () => (picked === entry.kind ? closeDetail() : openDetail(entry.kind)))
    find(`[data-sheet-pedals=${entry.layer}]`)?.append(el)
    const activity = pedalActivity(name, make)
    if (entry.manual) {
      el.append(name, make("span", {class: "booth-fxcap", "data-pedal-manual": ""}, "Manual"))
      pedals.set(entry.kind, {el, name, activity})
      continue
    }
    const power = make("button", {type: "button", role: "switch", class: "booth-fxswitch", "aria-checked": "true",
      "aria-label": `O Auto usa ${entry.name}`})
    on(power, "click", () => {
      const current = tunedRules(read())
      edit(setEffect(read(), entry.kind, {on: current.off.has(entry.kind)}))
    })
    const cap = FX_CAPS[entry.kind] ? make("span", {class: "booth-fxcap", "data-pedal-cap": ""}) : null
    const bars = make("div", {class: "booth-fxbars", role: "radiogroup"})
    const barButtons = FX_AMOUNTS.map((amount, i) => {
      const bar = make("button", {type: "button", role: "radio", "aria-checked": "false", "aria-label": AMOUNT_NAMES[amount],
        title: AMOUNT_NAMES[amount], "data-amount": amount, "data-step": i + 1})
      on(bar, "click", () => edit(setEffect(read(), entry.kind, {amount})))
      on(bar, "keydown", e => {
        if (bar.disabled || e.altKey || e.ctrlKey || e.metaKey || e.shiftKey) return
        const last = FX_AMOUNTS.length - 1
        const next = {ArrowLeft: i - 1, ArrowDown: i - 1, ArrowRight: i + 1, ArrowUp: i + 1, Home: 0, End: last}[e.key]
        if (!Number.isInteger(next)) return
        e.preventDefault()
        if (next === i || next < 0 || next > last) return
        edit(setEffect(read(), entry.kind, {amount: FX_AMOUNTS[next]}))
        barButtons[next].focus()
      })
      bars.append(bar)
      return bar
    })
    el.append(power, name, ...(cap ? [cap] : []), bars)
    pedals.set(entry.kind, {el, power, name, label: entry.name, group: bars, bars: barButtons, cap, activity})
  }

  // The catalog: what each effect does, where Auto puts it, its ceiling and where it lives in the code.
  const table = find("[data-sheet-catalog]")
  for (const entry of entries) {
    const row = make("tr", {"data-catalog-row": entry.kind})
    const cap = make("td", {class: "booth-fxcatalog-cap"})
    const heading = make("th", {scope: "row"})
    const link = make("button", {type: "button", "data-catalog-pedal": entry.kind, "aria-controls": "dj-fxsheet-efeitos",
      "aria-label": `Localizar ${entry.name} em Efeitos`}, entry.name)
    on(link, "click", () => locate(entry.kind))
    heading.append(link)
    row.append(heading, make("td", {}, LAYER_NAMES[entry.layer]), make("td", {}, entry.what),
      make("td", {}, entry.where), cap, make("td", {class: "booth-fxcatalog-code"}, citation(entry)))
    table?.append(row)
    if (entry.manual) cap.textContent = "Manual"
    else caps.set(entry.kind, cap)
  }

  const detail = find("[data-sheet-detail]")
  let updateDetail

  function openDetail(kind) {
    // The sheet can resize while the detail is open. CSS keeps it inside both edges.
    const at = pedals.get(kind).el.getBoundingClientRect()
    detail.style.setProperty("--pedal-start", `${at.left - root.getBoundingClientRect().left}px`)
    picked = kind
    updateDetail = buildDetail(kind)
    const settings = read()
    updateDetail(settings, tunedRules(settings))
    detail.hidden = false
    detail.scrollTop = 0
    for (const [k, pedal] of pedals) pedal.name.setAttribute("aria-expanded", String(k === kind))
    // Into the dialog: Escape there closes it and gives the focus back to the pedal (Safari never
    // focuses a clicked button, so the key would otherwise go to the page).
    detail.focus()
  }
  function closeDetail(focus = false) {
    const was = picked
    picked = null
    updateDetail = null
    if (detail) detail.hidden = true
    for (const pedal of pedals.values()) pedal.name.setAttribute("aria-expanded", "false")
    if (focus && was) pedals.get(was)?.name.focus?.()
  }

  // Keep the ceiling buttons mounted through repaints. Replacing the focused
  // button sends the next keystroke to the decks instead of the detail.
  function buildDetail(kind) {
    const entry = entries.find(e => e.kind === kind)
    detail.textContent = ""
    detail.setAttribute("aria-label", "Detalhes de " + entry.name)
    const head = make("p", {class: "booth-fxdetail-head"})
    const back = make("button", {type: "button", class: "booth-fxsheet-link"}, "Voltar ao pedal")
    on(back, "click", () => closeDetail(true))
    head.append(make("strong", {}, entry.name), make("span", {}, `${LAYER_NAMES[entry.layer]} · grupo ${entry.group}`), back)
    const note = make("p", {class: "booth-fxdetail-where"})
    detail.append(head, make("p", {class: "booth-fxdetail-what"}, entry.what),
      make("p", {class: "booth-fxdetail-where"}, `Onde: ${entry.where}`), note)
    const cap = entry.manual ? null : FX_CAPS[kind]
    const row = make("div", {class: "booth-fxdetail-cap"}, "Por faixa, no máximo")
    const buttons = []
    if (cap) {
      const seg = make("div", {class: "booth-fxseg", role: "group", "aria-label": `Teto de ${entry.name} por faixa`})
      for (const n of cap.options) {
        const button = make("button", {type: "button"}, String(n))
        on(button, "click", () => edit(setEffect(read(), kind, {cap: n})))
        buttons.push(button)
        seg.append(button)
      }
      row.append(seg)
      detail.append(row)
    }
    detail.append(make("code", {class: "booth-fxdetail-code"}, citation(entry)))
    return (settings, rules) => {
      const uses = levelUses(settings, kind), off = rules.off.has(kind)
      note.hidden = entry.manual || (uses && !off)
      note.textContent = !uses ? `Este perfil na densidade ${AUTO_LEVELS[settings.level].label} não usa este efeito.` :
        "Efeito desligado no Auto. Os ajustes valem ao religar."
      if (!cap) return
      if (!uses && buttons.includes(doc.activeElement)) detail.focus()
      row.hidden = !uses
      if (!uses) return
      // Off means zero in the live plan, but the editor keeps the DJ's choice.
      const saved = off ? tunedRules(setEffect(settings, kind, {on: true})) : rules
      buttons.forEach((button, i) => {
        button.hidden = Boolean(rules.psyRemix && kind === "repete" && cap.options[i] > 1)
        button.setAttribute("aria-pressed", String(saved[cap.rule] === cap.options[i]))
      })
    }
  }

  on(find("[data-sheet-on]"), "click", () => write(setOn(read(), !read().on)))
  for (const button of root.querySelectorAll("[data-level]")) {
    on(button, "click", () => edit(setLevel(read(), button.dataset.level)))
  }
  const previous = find("[data-previous-medium]")
  if (previous) on(previous, "click", () => edit(setPreviousMedium(read(), !read().previousMedium)))
  on(find("[data-sheet-clear]"), "click", () => edit(clearTuning(read())))
  const tabs = [...root.querySelectorAll("[data-sheet-tab]")]
  tabs.forEach((tab, index) => {
    tab.tabIndex = tab.getAttribute("aria-selected") === "true" ? 0 : -1
    on(tab, "click", () => showTab(tab.dataset.sheetTab))
    on(tab, "keydown", event => {
      if (event.altKey || event.ctrlKey || event.metaKey || event.isComposing) return
      let next
      switch (event.key) {
        case "ArrowRight": next = (index + 1) % tabs.length; break
        case "ArrowLeft": next = (index + tabs.length - 1) % tabs.length; break
        case "Home": next = 0; break
        case "End": next = tabs.length - 1; break
        default: return
      }
      event.preventDefault()
      showTab(tabs[next].dataset.sheetTab)
      tabs[next].focus()
    })
  })
  on(find("[data-sheet-close]"), "click", () => close(true))
  on(opener, "click", () => (isOpen() ? close() : open()))
  // Disabled buttons still blur the sheet in WebKit, without a click to restore focus.
  on(root, "pointerdown", e => {
    if (e.button === 0 && root.contains(doc.activeElement) && e.target.closest("button:disabled")) e.preventDefault()
  })
  // WebKit can focus the workspace or defer blurring a newly disabled button.
  // Preserve any other focus destination chosen by the action.
  on(root, "click", e => {
    if (root.hidden || !e.isTrusted) return
    const button = e.target.closest("button")
    if (!button) return
    const unavailable = button.disabled || button.hidden
    const active = doc.activeElement
    if (!active?.contains(root) && !(unavailable && active === button)) return
    const target = unavailable ? tabs.find(tab => tab.tabIndex === 0) : button
    target?.focus({preventScroll: true})
  })
  on(root, "keydown", e => {
    if (e.key !== "Escape" || e.defaultPrevented || e.isComposing) return
    e.preventDefault()
    if (picked) closeDetail(true)
    else close(true)
  })

  // Even an excluded pedal has a readable name. Never focus the Auto switch.
  function locate(kind) {
    const pedal = pedals.get(kind)
    showTab("efeitos")
    pedal.name.focus({preventScroll: true})
    pedal.el.scrollIntoView?.({block: "nearest", inline: "nearest"})
  }

  function showTab(name) {
    for (const tab of tabs) {
      const selected = tab.dataset.sheetTab === name
      tab.setAttribute("aria-selected", String(selected))
      tab.tabIndex = selected ? 0 : -1
    }
    for (const panel of root.querySelectorAll("[data-sheet-panel]")) panel.hidden = panel.dataset.sheetPanel !== name
    profiles?.refreshScore?.()
    refreshTotals()
    closeDetail()
  }

  const isOpen = () => !root.hidden
  // Measure only on open or layout changes, never on the playback clock.
  // The sheet never takes the transport, and it stops under the pads it stands over while
  // that leaves it room for its own controls. Where the crates stand beside the decks it
  // moves to their side, off the decks.
  const LEAST = 176
  const transports = () => [byId("dj-play-a"), byId("dj-play-b")].filter(Boolean)
  const pads = () => [...(doc.querySelectorAll?.(":is(#dj-padbank-a, #dj-padbank-b) :is(.booth-pad-grid, .booth-pad-fx)") ?? [])]
  function fit() {
    if (root.hidden) return
    const crates = byId("dj-queue-panel")?.getBoundingClientRect(), deck = byId("dj-deck-b")?.getBoundingClientRect()
    root.dataset.docked = String(!!(crates?.width && deck && crates.left >= deck.right))
    const keys = transports()
    if (!keys.length) return
    const box = root.getBoundingClientRect()
    const under = els => els.map(el => el.getBoundingClientRect()).filter(r => r.width && r.left < box.right && r.right > box.left)
    const room = rects => Math.floor(box.bottom - Math.max(...rects.map(r => r.bottom)) - 8)
    const firm = under(keys), all = [...firm, ...under(pads())]
    if (!all.length) return root.style.removeProperty("--fx-room")
    // A short booth has no usable sheet under its pads: there it keeps to the transport alone.
    const kept = room(all) >= LEAST || !firm.length ? all : firm
    root.style.setProperty("--fx-room", room(kept) + "px")
  }
  const observer = doc.defaultView?.ResizeObserver ? new doc.defaultView.ResizeObserver(fit) : null
  function open() {
    root.hidden = false
    fit()
    for (const el of [byId("dj-console"), byId("dj-deck-a"), byId("dj-deck-b"), byId("dj-padbank-a"), byId("dj-padbank-b")]) {
      if (el) observer?.observe(el)
    }
    opener?.setAttribute("aria-expanded", "true")
    paint()
    tabs.find(tab => tab.tabIndex === 0)?.focus()
  }
  function close(focus = false) {
    observer?.disconnect()
    closeDetail()
    profiles?.cancelScore?.()
    root.hidden = true
    opener?.setAttribute("aria-expanded", "false")
    if (focus) opener?.focus?.()
  }

  const confirm = find("[data-sheet-save]"), status = find("[data-sheet-status]")
  const tally = find("[data-sheet-totals]")
  const hint = find("[data-sheet-hint]")
  const messages = {clean: "Neste navegador", dirty: "Alterações não salvas", saved: "OK · Salvo neste navegador",
    error: "Falha ao salvar. Tente de novo."}
  function paintSave() {
    if (!confirm) return
    const mode = state()
    const disabled = mode === "saved" || mode === "clean"
    if (disabled && doc.activeElement === confirm) tabs.find(tab => tab.tabIndex === 0)?.focus()
    confirm.disabled = disabled
    root.dataset.save = mode
    if (opener) opener.dataset.unsaved = String(!disabled)
    if (status.textContent !== messages[mode]) status.textContent = messages[mode]
  }
  on(confirm, "click", () => {
    if (confirm.disabled) return
    save()
    paintSave()
  })

  function refreshTotals() {
    if (!tally || !totals || root.hidden || find("[data-sheet-panel=efeitos]").hidden) return
    const a = totals("a"), b = totals("b")
    const msg = !read().on ? "Auto desligado" : a == null && b == null ? "Sem faixa carregada" :
      "Previstos · A " + (a ?? "—") + "  /  B " + (b ?? "—")
    if (tally.textContent !== msg) tally.textContent = msg
  }
  function paint() {
    const settings = read(), rules = tunedRules(settings), tuned = tuningCount(settings)
    const focused = doc.activeElement
    if (hint) {
      const bars = rules.psychedelicHigh
        ? "Barras de prioridade · Horizonte e Reverso também ajustam a intensidade"
        : "Barras de prioridade"
      const when = settings.on ? "Vale nos próximos FX de A e B." : "Ligue o Auto para ouvir."
      hint.textContent = `${bars} · ≤ limite por faixa · ${when}`
    }
    profiles?.paint()
    paintSave()
    refreshTotals()
    const power = find("[data-sheet-on]")
    power?.setAttribute("aria-checked", String(settings.on))
    for (const button of root.querySelectorAll("[data-level]")) button.setAttribute("aria-pressed", String(button.dataset.level === settings.level))
    if (previous) {
      previous.hidden = settings.profile !== "psy" || settings.level !== "media"
      previous.textContent = settings.previousMedium ? "Usar a nova Média" : "Voltar à Média anterior"
    }
    const tuning = find("[data-sheet-tuning]")
    if (tuning) {
      tuning.textContent = tuned === 1 ? "1 ajuste seu" : `${tuned} ajustes seus`
      tuning.hidden = tuned === 0
    }
    const clear = find("[data-sheet-clear]")
    if (clear && focused === clear && !tuned) tabs.find(tab => tab.tabIndex === 0)?.focus()
    if (clear) clear.hidden = tuned === 0
    for (const [key, {input, output, control}] of mixes) {
      const value = key === "budget" ? rules.trackLimit : rules[key]
      if (String(input.value) !== String(value)) input.value = String(value)
      output.textContent = mixText(control, value)
      input.setAttribute("aria-valuetext", output.textContent)
    }
    for (const [kind, pedal] of pedals) {
      if (!pedal.power) continue
      const off = rules.off.has(kind), uses = levelUses(settings, kind)
      const amount = effectAmount(settings, kind), step = FX_AMOUNTS.indexOf(amount)
      const capped = pedal.cap && rules[FX_CAPS[kind].rule] === 0
      const available = uses && !off && !capped
      pedal.el.dataset.on = String(!off)
      pedal.el.dataset.blocked = String(!available)
      const label = !uses ? "Fora do perfil" : off ? "Desligado" : capped ? "Teto zero" : AMOUNT_NAMES[amount]
      const extra = rules.psychedelicHigh && PRESENCE_LABELS[kind]
      const purpose = `${pedal.label} · prioridade${extra ? " e " + extra : ""}`
      pedal.group.dataset.amountLabel = label
      pedal.group.setAttribute("aria-label", purpose)
      pedal.el.dataset.uses = String(uses)
      if ((!uses && focused === pedal.power) || (!available && pedal.bars.includes(focused))) pedal.name.focus()
      pedal.power.disabled = !uses
      pedal.power.setAttribute("aria-checked", String(uses && !off))
      pedal.power.setAttribute("title", uses ? "" : `Este perfil na densidade ${AUTO_LEVELS[settings.level].label} não usa este efeito`)
      pedal.bars.forEach((bar, i) => {
        bar.disabled = !available
        bar.title = available ? purpose + " · " + AMOUNT_NAMES[FX_AMOUNTS[i]] : label
        bar.tabIndex = available && i === step ? 0 : -1
        bar.setAttribute("aria-checked", String(i === step))
        bar.dataset.lit = String(i <= step)
      })
      if (pedal.cap) pedal.cap.textContent = `≤${rules[FX_CAPS[kind].rule]}`
    }
    const limits = trackCaps(rules)
    for (const [kind, cell] of caps) {
      cell.textContent = !levelUses(settings, kind) || rules.off.has(kind) ? "Fora do Auto" :
        limits[kind] != null ? `até ${limits[kind]}` : "—"
    }
    updateDetail?.(settings, rules)
    // The header names the starting level, starred when the DJ tuned it.
    const level = opener?.querySelector?.("[data-fxauto-level]")
    if (level) level.textContent = `${AUTO_LEVELS[settings.level].label}${tuned ? "*" : ""}`
  }

  paint()
  return {paint, open, close, isOpen, refreshTotals, refreshSet: profiles?.refreshSet, refreshScore: profiles?.refreshScore,
    activity(deck, kind, state, automatic) {
      pedals.get(kind)?.activity(deck, state, automatic)
    },
    destroy() {
      observer?.disconnect()
      for (const pedal of pedals.values()) {
        pedal.activity("a", "off")
        pedal.activity("b", "off")
      }
      pedals.clear()
      profiles?.cancelScore?.()
      aborts.abort()
    }}
}

// "16 tempos", "1 tempo", "até 44": a threshold as the DJ reads it.
export function mixText(control, value) {
  if (control.key === "budget") return Number.isFinite(value) ? `até ${value}` : "contínuo"
  if (!control.unit) return String(value)
  return `${String(value).replace(".", ",")} ${value >= 2 || value === 0 ? "tempos" : "tempo"}`
}

// "one_click_fx.js · REPETE · fx_roteiro.js · fill()": where the effect lives in the code.
export function citation(entry) {
  return entry.code.map(({file, symbol}) => `${file} · ${/^[a-z]/.test(symbol) ? `${symbol}()` : symbol}`).join("  ·  ")
}
