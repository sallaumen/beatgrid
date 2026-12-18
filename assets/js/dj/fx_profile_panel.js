// Profile comparison is silent. Only the explicit apply/recall actions can
// request a handover. The booth owns the clock, pending selection and storage.
import {FX_PROFILES, effectAmount, levelUses, profileId, setProfile, trackCaps, tunedRules} from "./fx_settings.js"
import {AUTO_LEVELS} from "./fx_visuals.js"
import {mountScore} from "./fx_score_view.js"

const profile = settings => FX_PROFILES.find(p => p.id === profileId(settings))
const weights = {muito: 3, normal: 2, pouco: 1}
const amountNames = {muito: "Muito", normal: "Normal", pouco: "Pouco"}

// A stable load seed for comparing the same recording on subsequent passes.
// No profile, deck, playlist position or wall clock enters the hash.
function profileSeed(trackId) {
  let hash = 2166136261
  for (const char of String(trackId)) hash = Math.imul(hash ^ char.charCodeAt(0), 16777619)
  return hash >>> 0
}

export function mountProfileDraw(checkbox, storage, fixed) {
  const key = "beatgrid:fx-repeat-draw"
  try { checkbox.checked = storage?.getItem(key) === "on" } catch { /* storage refused */ }
  checkbox?.addEventListener("change", () => {
    try { storage?.setItem(key, checkbox.checked ? "on" : "off") } catch { /* session only */ }
  })
  return id => {
    if (Number.isInteger(fixed)) return fixed
    if (id && checkbox?.checked) return profileSeed(id)
    return Math.floor(Math.random() * 2 ** 32)
  }
}

// The three strongest eligible effects, in the same units as the pedal controls.
// Keep the rows mounted so only changes in priority move the segments.
function priorities({make, on, locate}) {
  const list = make("ul", {"aria-label": "Principais efeitos e pesos"})
  const rows = Array.from({length: 3}, () => {
    const row = make("li"), name = make("strong"), amount = make("span")
    const button = make("button", {type: "button", "aria-controls": "dj-fxsheet-efeitos"})
    on(button, "click", () => locate(button.dataset.priority))
    button.append(name, amount)
    row.append(button)
    list.append(row)
    return (entry, value, current) => {
      row.hidden = !entry
      if (!entry) return
      button.setAttribute("data-priority", entry.kind)
      button.title = `Localizar em Efeitos · perfil atual: ${current}`
      button.setAttribute("aria-label", `${entry.name} · ${amountNames[value]}. ${button.title}`)
      name.textContent = entry.name
      amount.textContent = amountNames[value]
      amount.setAttribute("data-weight", weights[value])
    }
  })
  const empty = make("li", {}, "Efeitos desligados")
  list.append(empty)
  return {list, rows, empty}
}

function comparison(el, {make, entries, on, locate}) {
  const label = make("h3"), note = make("p"), stats = make("span"), palette = priorities({make, on, locate})
  const state = make("small", {"data-profile-state": ""})
  const copy = make("div", {class: "fx-profile-copy"})
  copy.append(label, note, stats)
  el.append(state, copy, palette.list)
  return (settings, role, current) => {
    state.textContent = role
    const {id, label: name, description, amounts} = profile(settings)
    const rules = tunedRules(settings)
    if (el.dataset.style !== id) {
      el.dataset.style = id
      label.textContent = name
      note.textContent = description
    }
    const support = rules.acentoMax ? " + " + rules.acentoMax + " de apoio" : ""
    const limit = Number.isFinite(rules.trackLimit) ? "até " + rules.trackLimit + support : "contínuo"
    stats.title = "Limite por faixa. Acento tem uma cota de apoio separada."
    stats.textContent = AUTO_LEVELS[settings.level].label + " · " + limit
    const kinds = id === "classic" ? entries.map(e => e.kind) : Object.keys(amounts)
    const limits = trackCaps(rules)
    const active = kinds.filter(kind => levelUses(settings, kind) && !rules.off.has(kind) && limits[kind] !== 0)
    const weight = kind => weights[effectAmount(settings, kind)]
    // On a tie show the DJ's explicit amount before preset priorities.
    // This changes the summary only, never the order of scheduled moves.
    const adjusted = kind => settings.effects?.[kind]?.amount ? 1 : 0
    active.sort((a, b) => weight(b) - weight(a) || adjusted(b) - adjusted(a))
    palette.empty.hidden = active.length > 0
    palette.rows.forEach((update, i) => {
      const kind = active[i]
      if (!kind) return update(null)
      update(entries.find(e => e.kind === kind), effectAmount(settings, kind), current)
    })
  }
}

export function mountProfilePanel({read, write, pending, pendingOnLoad, cancelPending, profileSet, entries, find, on, make, opener, compare, visible, locate}) {
  if (!find("[data-profile-desk]")) return null
  const get = key => find("[data-profile-" + key + "]")
  const controls = {make, entries, on, locate}
  const left = comparison(get("current"), controls)
  const right = comparison(get("candidate"), controls)
  const score = mountScore(find("[data-score]"), {make, on, compare, visible,
    focusProfile: () => find("[data-sheet-tab=perfis]").focus()})
  const apply = get("apply"), cancel = get("cancel"), status = get("status")
  const handover = get("handover")
  let current = profileId(read())
  let candidate = current === "roots" ? "voice" : "roots"
  const buttons = FX_PROFILES.map(({id, label}, i) => {
    const button = make("button", {type: "button", "data-profile-choice": id, "data-style": id}, label)
    on(button, "click", () => {
      candidate = id
      paint()
    })
    on(button, "keydown", event => {
      const step = {ArrowUp: -1, ArrowDown: 1, ArrowLeft: -1, ArrowRight: 1}[event.key]
      if (!step || event.altKey || event.ctrlKey || event.metaKey) return
      event.preventDefault()
      let next = (i + step + buttons.length) % buttons.length
      if (buttons[next].disabled) next = (next + step + buttons.length) % buttons.length
      buttons[next].focus()
      buttons[next].click()
    })
    get("choices").append(button)
    return button
  })
  const choiceFor = id => buttons.find(button => button.dataset.profileChoice === id)
  on(handover, "click", () => {
    const queued = pending()
    if (!queued) return
    const choice = choiceFor(profileId(queued))
    choice.focus()
    choice.click()
  })
  on(apply, "click", () => write(setProfile(read(), candidate)))
  on(cancel, "click", () => { cancelPending(); apply.focus() })

  const save = get("save"), clear = get("clear"), recall = get("recall")
  const savingSets = new Set()
  let failure = null
  function refreshSet() {
    if (!profileSet) return
    const {id, profile: saved} = profileSet.read()
    const saving = savingSets.has(id)
    const pinned = FX_PROFILES.find(p => p.id === saved)
    get("set").hidden = !id
    save.disabled = saving || saved === current
    save.textContent = saving ? "Aguardando…" : saved === current ? "Perfil fixado no set" : "Fixar perfil no set"
    save.title = "O set guarda apenas o perfil. Salve os ajustes no navegador pelo botão Salvar."
    recall.hidden = !pinned || saved === current
    recall.textContent = pinned ? "Usar " + pinned.label + " do set" : ""
    clear.hidden = !pinned
    clear.disabled = saving
    get("error").textContent = failure === id ? "Não foi possível salvar. Tente de novo." : ""
  }
  async function persist(value) {
    const {id} = profileSet.read()
    if (!id || savingSets.has(id)) return
    savingSets.add(id)
    failure = null
    refreshSet()
    let ok
    try {
      ok = await profileSet.save(id, value)
    } catch { ok = false }
    savingSets.delete(id)
    if (profileSet.read().id !== id) return
    if (!ok) failure = id
    refreshSet()
  }
  on(save, "click", () => persist(current))
  on(clear, "click", () => persist(""))
  on(recall, "click", () => {
    const saved = profileSet.read().profile
    if (!saved || saved === current) return
    candidate = saved
    write(setProfile(read(), saved))
  })

  function paint() {
    const settings = read(), queued = pending(), next = profileId(settings)
    if (next === candidate) candidate = current
    current = next
    const other = setProfile(settings, candidate)
    const focused = apply.ownerDocument.activeElement
    const waiting = queued && profileId(queued)
    // The record on air may have no safe phrase left: the change then lands with the next one.
    const when = pendingOnLoad() ? "Próxima faixa" : "Próxima frase segura", inWhen = when.toLowerCase()
    for (const button of buttons) {
      const id = button.dataset.profileChoice
      button.disabled = id === current
      button.dataset.pending = String(id === waiting)
      const suffix = id === waiting ? " · " + inWhen : button.disabled ? " · atual" : ""
      button.setAttribute("aria-label", button.textContent + suffix)
      button.setAttribute("aria-pressed", String(id === candidate))
    }
    const name = profile(settings).label
    const active = get("active")
    if (active) active.textContent = name
    const badge = opener?.querySelector("[data-profile-label]")
    if (badge) badge.textContent = name
    const arrow = opener?.querySelector("[data-profile-next]")
    if (arrow) {
      arrow.hidden = !queued
      arrow.textContent = queued ? "→ " + profile(queued).label : ""
      opener.title = queued ? when + " · " + profile(queued).label : "Perfis e ajustes dos efeitos automáticos"
    }
    left(settings, "Atual", name)
    right(other, waiting === candidate ? when : "Comparação", name)
    score?.show(other, [profile(settings), profile(other)])
    apply.textContent = "Usar " + profile(other).label
    apply.disabled = waiting === candidate
    cancel.hidden = !queued
    if (focused === apply && apply.disabled) cancel.focus()
    if (focused === cancel && cancel.hidden) apply.focus()
    if (buttons.includes(focused) && focused.disabled) choiceFor(candidate).focus()
    if (handover) {
      handover.hidden = !queued
      status.className = queued ? "sr-only" : ""
      if (queued) {
        const from = get("from"), to = get("to")
        from.dataset.style = current
        from.textContent = name
        to.dataset.style = waiting
        to.textContent = profile(queued).label
        const label = get("when")
        if (label) label.textContent = when
        handover.setAttribute("aria-label", `Comparar troca de ${name} para ${to.textContent} na ${inWhen}`)
      } else if (focused === handover) apply.focus()
    }
    const announcement = queued ? profile(queued).label + " na " + inWhen :
      name + (settings.on ? " · FX Auto nos dois decks" : " · FX Auto desligado")
    if (status.textContent !== announcement) status.textContent = announcement
    refreshSet()
  }
  return {paint, refreshSet, refreshScore: score?.refresh, cancelScore: score?.cancel}
}
