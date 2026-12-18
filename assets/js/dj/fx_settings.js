// Auto is global to both decks. The active profile keeps the old top-level
// {on, level, effects, mix} shape. Only deviations from its defaults are saved.
// Settings without a profile retain the classic palette and density gates.

import {AUTO_LEVELS} from "./fx_visuals.js"
import {FX_PROFILES, findProfile, paletteFor, profileId, profileRules} from "./fx_profiles.js"
import {ONE_CLICK_FX} from "./one_click_fx.js"

export {FX_PROFILES, profileId}

export const FX_SETTINGS_KEY = "beatgrid:fx-auto-settings"
// What the booth stored before the sheet: the night's level, and Auto per deck.
const OLD_LEVEL_KEY = "beatgrid:fx-auto-level"
const OLD_AUTO_KEYS = ["beatgrid:fx-auto:a", "beatgrid:fx-auto:b"]

export const FX_AMOUNTS = Object.freeze(["pouco", "normal", "muito"])
// What "quanto" weighs: an effect's turns among its equals and the worth of its moments.
const AMOUNT_WEIGHT = Object.freeze({pouco: 0.5, normal: 1, muito: 1.6})
const recommendedAmount = (id, kind) => findProfile(id).amounts[kind] ?? "normal"

export function effectAmount(settings, kind) {
  return settings?.effects?.[kind]?.amount ?? recommendedAmount(profileId(settings), kind)
}
// The effects with a ceiling per record, the level's rule each one overrides, and what the sheet offers.
export const FX_CAPS = Object.freeze({
  oitava: Object.freeze({rule: "oitavaMax", options: Object.freeze([0, 1, 2])}),
  foco: Object.freeze({rule: "focoMax", options: Object.freeze([0, 1, 2])}),
  suspensao: Object.freeze({rule: "suspensaoMax", options: Object.freeze([0, 1, 2])}),
  calor: Object.freeze({rule: "calorMax", options: Object.freeze([0, 1, 2])}),
  acento: Object.freeze({rule: "acentoMax", options: Object.freeze([0, 1, 2, 3])}),
  horizonte: Object.freeze({rule: "horizonteMax", options: Object.freeze([0, 1, 2, 3])}),
  repete: Object.freeze({rule: "repeteMax", options: Object.freeze([0, 1, 2])}),
  queda: Object.freeze({rule: "quedaMax", options: Object.freeze([0, 1, 2, 3])}),
  reverso: Object.freeze({rule: "reversoMax", options: Object.freeze([0, 1, 2])}),
})
// Both the initial score and a mid-record replan must spend the same caps.
// Some of them are musical rules without a user-facing ceiling control.
export function trackCaps(rules) {
  const caps = {radio: 1}
  for (const [kind, {rule}] of Object.entries(FX_CAPS)) caps[kind] = rules[rule]
  for (const kind of ["eco", "pingpong", "salao"]) {
    if (rules[kind + "Max"] != null) caps[kind] = rules[kind + "Max"]
  }
  return caps
}

// The level's numbers the DJ may change; `key` is the rule's name in AUTO_LEVELS.
export const MIX_CONTROLS = Object.freeze([
  {key: "atOnce", label: "Efeitos juntos", min: 1, max: 3, step: 1, unit: null},
  {key: "budget", label: "Efeitos por faixa", min: 4, max: 60, step: 2, unit: null},
  {key: "minGapBeats", label: "Respiro mínimo", min: 1, max: 4, step: 0.5, unit: "tempos"},
  {key: "introBeats", label: "Começo livre", min: 0, max: 64, step: 8, unit: "tempos"},
].map(Object.freeze))

const nearest = (options, value) => options.reduce((best, o) => Math.abs(o - value) < Math.abs(best - value) ? o : best)
const presetTrackLimit = rules => rules.budget + rules.fillMax
const knownLevel = level => typeof level === "string" && Object.hasOwn(AUTO_LEVELS, level)
const number = value => typeof value === "number" && Number.isFinite(value)
// The beds only fill() places (fx_roteiro.js): a density without fills never plays them.
const FILL_ONLY = Object.freeze(["varredura", "tremolo"])
// A pad no profile schedules at any density is the DJ's hand alone: Auto keeps no tuning for it.
const AUTO_FX = Object.freeze(ONE_CLICK_FX.filter(kind =>
  FX_PROFILES.some(({id}) => Object.keys(AUTO_LEVELS).some(level => levelUses({profile: id, level}, kind)))))

// The one shape every reader and setter returns: known kinds and keys only, numbers on what
// the controls offer, and no deviations equal to an editable default.
function tuning(raw, id) {
  const level = knownLevel(raw?.level) ? raw.level : findProfile(id).level
  const previousMedium = id === "psy" && raw?.previousMedium === true
  const base = profileRules(id, level, previousMedium)
  const effects = {}
  for (const kind of AUTO_FX) {
    const given = raw?.effects?.[kind], cap = FX_CAPS[kind], entry = {}
    if (given?.on === false) entry.on = false
    if (FX_AMOUNTS.includes(given?.amount) && given.amount !== recommendedAmount(id, kind)) entry.amount = given.amount
    if (cap && number(given?.cap)) {
      const snapped = nearest(cap.options, given.cap)
      const value = base.psyRemix && kind === "repete" ? Math.min(1, snapped) : snapped
      // A hidden ceiling of zero is a density gate. Keep an explicit veto
      // until the DJ returns to a density that offers the pedal again.
      const parked = given.cap === 0 && !levelUses({profile: id, level}, kind) && levelUses({profile: id, level: "alta"}, kind)
      if (value !== base[cap.rule] || parked) entry.cap = value
    }
    if (Object.keys(entry).length) effects[kind] = Object.freeze(entry)
  }
  const mix = {}
  for (const {key, min, max, step} of MIX_CONTROLS) {
    const value = raw?.mix?.[key]
    if (!number(value)) continue
    // Never round a tie upward on the per-track ceiling (legacy 13 means 12).
    const steps = (value - min) / step
    const count = key === "budget" ? -Math.round(-steps) : Math.round(steps)
    const snapped = Math.min(max, Math.max(min, min + count * step))
    const preset = key === "budget" ? presetTrackLimit(base) : base[key]
    if (snapped !== preset) mix[key] = snapped
  }
  return Object.freeze({level, ...(previousMedium ? {previousMedium} : {}), effects: Object.freeze(effects), mix: Object.freeze(mix)})
}

// Active tuning stays at the top level for old callers and old storage.
// Only parked profiles live in the bank. Never copy nested storage into it.
function normalize(raw) {
  const id = profileId(raw), profiles = {}
  for (const entry of FX_PROFILES) {
    const saved = raw?.profiles?.[entry.id]
    if (entry.id !== id && saved && typeof saved === "object") profiles[entry.id] = tuning(saved, entry.id)
  }
  return Object.freeze({on: raw?.on === true, ...tuning(raw, id),
    ...(id === "classic" ? {} : {profile: id}),
    ...(Object.keys(profiles).length ? {profiles: Object.freeze(profiles)} : {})})
}

export function setProfile(settings, id) {
  const current = profileId(settings)
  if (current === id || !findProfile(id)) return settings
  const profiles = {...settings?.profiles, [current]: tuning(settings, current)}
  return normalize({...profiles[id], on: settings?.on, profile: id, profiles})
}

export function defaultFxSettings() {
  return normalize(null)
}

// Refused or broken storage reads as the defaults. With nothing stored under the new key
// yet, the old ones carry over: the level, and Auto on if either deck had it on.
export function readFxSettings(storage) {
  try {
    const stored = storage?.getItem(FX_SETTINGS_KEY)
    if (stored != null) return normalize(JSON.parse(stored))
    return normalize({level: storage?.getItem(OLD_LEVEL_KEY), on: OLD_AUTO_KEYS.some(key => storage?.getItem(key) === "on")})
  } catch {
    return defaultFxSettings()
  }
}

// A refused or silently ignored write must never acknowledge the tuning.
export function saveFxSettings(storage, settings) {
  if (!storage) return false
  const payload = JSON.stringify(normalize(settings))
  try {
    storage.setItem(FX_SETTINGS_KEY, payload)
    return storage.getItem(FX_SETTINGS_KEY) === payload
  } catch { return false }
}

export function writeFxSettings(storage, settings) {
  const clean = normalize(settings)
  saveFxSettings(storage, clean)
  return clean
}

// The setters return a new frozen settings; a value back at the level's own removes the deviation.
// patch: {on?, amount?, cap?}
export function setEffect(settings, kind, patch) {
  return normalize({...settings, effects: {...settings?.effects, [kind]: {...settings?.effects?.[kind], ...patch}}})
}

export function setMix(settings, key, value) {
  return normalize({...settings, mix: {...settings?.mix, [key]: value}})
}

// The tuning goes along to the new level; what now equals that level's own value stops being a deviation.
export function setLevel(settings, level) {
  return normalize(knownLevel(level) ? {...settings, level} : settings)
}

export function setPreviousMedium(settings, previousMedium) {
  return normalize({...settings, previousMedium})
}

export function clearTuning(settings) {
  return normalize({on: settings?.on, level: profileId(settings) === "classic" ? settings?.level : undefined,
    profile: settings?.profile, profiles: settings?.profiles})
}

export function setOn(settings, on) {
  return normalize({...settings, on})
}

// Does the level ever schedule this effect? What it does not, no tuning brings in: the sheet greys it.
export function levelUses(settings, kind) {
  const id = profileId(settings)
  if (id !== "classic") {
    const profile = findProfile(id)
    const level = knownLevel(settings.level) ? settings.level : profile.level
    if (FILL_ONLY.includes(kind) && !profileRules(id, level, settings?.previousMedium).fillMax) return false
    return Object.hasOwn(paletteFor(profile, level, settings?.previousMedium), kind)
  }
  const level = typeof settings === "string" ? settings : settings?.level
  if (!knownLevel(level)) return false
  const rules = AUTO_LEVELS[level]
  switch (kind) {
    case "eco": case "pingpong": case "dub": return rules.alternate.includes(kind)
    case "salao": return true
    case "subida": return rules.band > 0
    case "radio": return rules.band > 0 && rules.radio
    case "jato": case "varredura": case "phaser": case "tremolo": return rules.beds.includes(kind)
    case "queda": return rules.quedaMax > 0
    case "reverso": return rules.reversoMax > 0
    case "oitava": return rules.oitavaMax > 0
    case "foco": return rules.focoMax > 0
    case "suspensao": return rules.suspensaoMax > 0
    case "calor": return rules.calorMax > 0
    case "acento": return rules.acentoMax > 0
    case "horizonte": return rules.horizonteMax > 0
    case "repete": return rules.repeteMax > 0
    default: return false
  }
}

// The rules the roteiro plans with: the level's, with the DJ's mix and ceilings, plus
//   off     Set of the kinds turned off. They are also taken out of alternate and beds, and
//           their ceilings and the radio set to nothing, so every reader of the rules agrees
//   amount  {kind: weight} for recommended amounts and explicit DJ overrides; absent = 1
// "Efeitos juntos" decides the stacking too: 1 is one at a time, more lets the lanes sound together.
export function tunedRules(settings) {
  const id = profileId(settings), {level, effects, mix} = tuning(settings, id), base = profileRules(id, level, settings?.previousMedium)
  const off = new Set(), caps = {}
  const profile = findProfile(id), {amounts} = profile
  const palette = paletteFor(profile, level, settings?.previousMedium)
  const amount = Object.fromEntries(Object.entries(amounts).map(([kind, value]) => [kind, AMOUNT_WEIGHT[value]]))
  if (id !== "classic") for (const kind of ONE_CLICK_FX) if (!Object.hasOwn(palette, kind)) off.add(kind)
  for (const [kind, entry] of Object.entries(effects)) {
    if (entry.on === false) off.add(kind)
    if (entry.amount) amount[kind] = AMOUNT_WEIGHT[entry.amount]
    if (entry.cap != null && levelUses(settings, kind)) caps[FX_CAPS[kind].rule] = entry.cap
  }
  const rules = {...base, ...mix, ...caps, trackLimit: mix.budget ?? presetTrackLimit(base), off, amount, alternate: base.alternate.filter(kind => !off.has(kind)),
    beds: base.beds.filter(kind => !off.has(kind)), radio: base.radio && !off.has("radio")}
  // With just one vocal reply in the rotation, even "pouco" would fill every
  // unused instrumental slot. Respect each arrangement’s reply ceiling instead.
  if (base.replyLimit) for (const kind of ["eco", "pingpong"]) {
    if (rules.alternate.includes(kind)) rules[kind + "Max"] = base.replyLimit * Math.round(2 * amount[kind])
  }
  if (level === "baixa") rules.selective = true
  if (id === "classic" && level === "baixa") {
    rules.pingpongMax = 1
    rules.classicLow = true
  }

  if (mix.atOnce != null) rules.layered = mix.atOnce > 1
  for (const [kind, {rule}] of Object.entries(FX_CAPS)) if (off.has(kind)) rules[rule] = 0
  return Object.freeze(rules)
}

// How many things the DJ changed ("2 ajustes seus"): each switch, amount, ceiling and mix number.
export function tuningCount(settings) {
  const id = profileId(settings), {level, effects, mix} = tuning(settings, id)
  const changedLevel = id !== "classic" && level !== findProfile(id).level
  return Object.values(effects).reduce((n, entry) => n + Object.keys(entry).length, 0) + Object.keys(mix).length + Number(changedLevel) + Number(settings?.previousMedium === true)
}

// One string per plan the tuning yields: the level and the deviations, not Auto's switch.
export function tuningKey(settings) {
  const id = profileId(settings), {level, effects, mix} = tuning(settings, id)
  return JSON.stringify([id, level, effects, mix, settings?.previousMedium === true])
}
