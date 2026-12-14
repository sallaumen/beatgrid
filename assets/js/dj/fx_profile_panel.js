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

// Phase portraits, not meters. Build each static path once and animate only
// the incoming portrait on a change of identity.
const ratios = {classic: [1, 2], roots: [1, 1], voice: [2, 3], pulse: [3, 1], space: [3, 4], psy: [5, 4]}
const paths = new Map()
function portrait(id) {
  if (paths.has(id)) return paths.get(id)
  const [x, y] = ratios[id]
  const points = []
  for (let line = 0; line < 11; line++) {
    const phase = line * 0.075
    for (let i = 0; i <= 144; i++) {
      const t = i * Math.PI / 72
      const u = 80 + (76 - line * 1.7) * Math.sin(x * t + phase)
      const v = 40 + (23 + line * 1.3) * Math.cos(y * t - phase)
      points.push((i ? "L" : "M") + u.toFixed(1) + " " + v.toFixed(1))
    }
  }
  paths.set(id, points.join(""))
  return paths.get(id)
}

function comparison(el, make, entries) {
  const label = make("h3"), note = make("p"), stats = make("span"), palette = make("ul")
  const path = el.querySelector("path")
  const copy = make("div", {class: "fx-profile-copy"})
  copy.append(label, note, stats)
  el.append(copy, palette)
  return settings => {
    const {id, label: name, description, amounts} = profile(settings)
    const rules = tunedRules(settings)
    if (el.dataset.style !== id) {
      if (path) {
        path.setAttribute("d", portrait(id))
        path.parentNode.getAnimations().forEach(animation => animation.cancel())
        if (el.dataset.style && window.matchMedia("(prefers-reduced-motion: no-preference)").matches) {
          path.parentNode.animate([{opacity: 0, transform: "translateY(5px)"}, {opacity: 1, transform: "none"}],
            {duration: 200, easing: "cubic-bezier(.16,1,.3,1)"})
        }
      }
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
    active.sort((a, b) => weight(b) - weight(a))
    palette.textContent = ""
    for (const kind of active.slice(0, 3)) {
      const row = make("li", {}, entries.find(e => e.kind === kind).name)
      row.append(make("span", {"data-weight": weight(kind)}, amountNames[effectAmount(settings, kind)]))
      palette.append(row)
    }
    if (!active.length) palette.append(make("li", {}, "Efeitos desligados"))
  }
}

export function mountProfilePanel({read, write, pending, cancelPending, profileSet, entries, find, on, make, opener, compare, visible}) {
  if (!find("[data-profile-desk]")) return null
  const get = key => find("[data-profile-" + key + "]")
  const left = comparison(get("current"), make, entries)
  const right = comparison(get("candidate"), make, entries)
  const score = mountScore(find("[data-score]"), {make, on, compare, visible})
  const apply = get("apply"), cancel = get("cancel"), status = get("status")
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
    save.textContent = saved === current ? "Salvo no set" : "Salvar atual no set"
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
    left(settings)
    right(other)
    score?.show(other, [profile(settings), profile(other)])
    for (const button of buttons) {
      button.disabled = button.dataset.profileChoice === current
      button.setAttribute("aria-pressed", String(button.dataset.profileChoice === candidate))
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
      opener.title = queued ? "Próxima frase segura · " + profile(queued).label : "Perfis e ajustes dos efeitos automáticos"
    }
    apply.textContent = "Usar " + profile(other).label
    const focused = apply.ownerDocument.activeElement
    apply.disabled = !!queued && profileId(queued) === candidate
    cancel.hidden = !queued
    if (focused === apply && apply.disabled) cancel.focus()
    if (focused === cancel && cancel.hidden) apply.focus()
    status.textContent = queued ? profile(queued).label + " na próxima frase segura" :
      settings.on ? "FX Auto ligado nos dois decks" : "FX Auto desligado"
    refreshSet()
  }
  return {paint, refreshSet, refreshScore: score?.refresh, cancelScore: score?.cancel}
}
