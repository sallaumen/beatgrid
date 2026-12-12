// The DJ's own tuning of Auto, one for the night and both decks: on top of a sensitivity
// (fx_visuals.js AUTO_LEVELS) each effect may be turned off, asked for a little or a lot,
// the rare ones given a ceiling per record, and a few of the level's numbers changed.
// Only what differs from the level is stored, so a level retuned in the code reaches
// every DJ who never touched that number.
//   {on, level, effects: {[kind]: {on?: false, amount?: "pouco"|"normal"|"muito", cap?: number}}, mix: {[key]: number}}
// tunedRules() turns it into the rules the roteiro plans with (fx_roteiro.js planRoteiro).
// The tuning takes from a level and reweighs it; it never adds an effect the level does
// not play (levelUses): a Repete ceiling at Média raises nothing.

import {AUTO_LEVELS, DEFAULT_AUTO_LEVEL} from "./fx_visuals.js"
import {ONE_CLICK_FX} from "./one_click_fx.js"

export const FX_SETTINGS_KEY = "beatgrid:fx-auto-settings"
// What the booth stored before the sheet: the night's level, and Auto per deck.
const OLD_LEVEL_KEY = "beatgrid:fx-auto-level"
const OLD_AUTO_KEYS = ["beatgrid:fx-auto:a", "beatgrid:fx-auto:b"]

export const FX_AMOUNTS = Object.freeze(["pouco", "normal", "muito"])
// What "quanto" weighs: an effect's turns among its equals and the worth of its moments.
const AMOUNT_WEIGHT = Object.freeze({pouco: 0.5, normal: 1, muito: 1.6})
const RECOMMENDED_AMOUNTS = Object.freeze({suspensao: "muito"})
const recommendedAmount = kind => RECOMMENDED_AMOUNTS[kind] ?? "normal"

export function effectAmount(settings, kind) {
  return settings?.effects?.[kind]?.amount ?? recommendedAmount(kind)
}
// The effects with a ceiling per record, the level's rule each one overrides, and what the sheet offers.
export const FX_CAPS = Object.freeze({
  oitava: Object.freeze({rule: "oitavaMax", options: Object.freeze([0, 1, 2])}),
  foco: Object.freeze({rule: "focoMax", options: Object.freeze([0, 1, 2])}),
  suspensao: Object.freeze({rule: "suspensaoMax", options: Object.freeze([0, 1, 2])}),
  calor: Object.freeze({rule: "calorMax", options: Object.freeze([0, 1, 2])}),
  acento: Object.freeze({rule: "acentoMax", options: Object.freeze([0, 1, 2, 3])}),
  horizonte: Object.freeze({rule: "horizonteMax", options: Object.freeze([0, 1, 2])}),
  repete: Object.freeze({rule: "repeteMax", options: Object.freeze([0, 1, 2])}),
  plateia: Object.freeze({rule: "plateia", options: Object.freeze([0, 1, 2, 3])}),
  queda: Object.freeze({rule: "quedaMax", options: Object.freeze([0, 1, 2, 3])}),
  reverso: Object.freeze({rule: "reversoMax", options: Object.freeze([0, 1, 2])}),
})
// The level's numbers the DJ may change; `key` is the rule's name in AUTO_LEVELS.
export const MIX_CONTROLS = Object.freeze([
  {key: "atOnce", label: "Efeitos juntos", min: 1, max: 3, step: 1, unit: null},
  {key: "budget", label: "Efeitos por faixa", min: 4, max: 60, step: 4, unit: null},
  {key: "minGapBeats", label: "Respiro mínimo", min: 1, max: 4, step: 0.5, unit: "tempos"},
  {key: "introBeats", label: "Começo livre", min: 0, max: 64, step: 8, unit: "tempos"},
].map(Object.freeze))

const nearest = (options, value) => options.reduce((best, o) => Math.abs(o - value) < Math.abs(best - value) ? o : best)
const presetTrackLimit = rules => rules.budget + rules.fillMax
const number = value => typeof value === "number" && Number.isFinite(value)

// The one shape every reader and setter returns: known kinds and keys only, numbers on what
// the controls offer, and nothing that equals the level's own value.
function normalize(raw) {
  const level = AUTO_LEVELS[raw?.level] ? raw.level : DEFAULT_AUTO_LEVEL, base = AUTO_LEVELS[level]
  const effects = {}
  for (const kind of ONE_CLICK_FX) {
    const given = raw?.effects?.[kind], cap = FX_CAPS[kind], entry = {}
    if (given?.on === false) entry.on = false
    if (FX_AMOUNTS.includes(given?.amount) && given.amount !== recommendedAmount(kind)) entry.amount = given.amount
    if (cap && number(given?.cap) && nearest(cap.options, given.cap) !== base[cap.rule]) entry.cap = nearest(cap.options, given.cap)
    if (Object.keys(entry).length) effects[kind] = Object.freeze(entry)
  }
  const mix = {}
  for (const {key, min, max, step} of MIX_CONTROLS) {
    const value = raw?.mix?.[key]
    if (!number(value)) continue
    const snapped = Math.min(max, Math.max(min, min + Math.round((value - min) / step) * step))
    const preset = key === "budget" ? presetTrackLimit(base) : base[key]
    if (snapped !== preset) mix[key] = snapped
  }
  return Object.freeze({on: raw?.on === true, level, effects: Object.freeze(effects), mix: Object.freeze(mix)})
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

// Returns what it stored (or would have: a private window may refuse storage).
export function writeFxSettings(storage, settings) {
  const clean = normalize(settings)
  try {
    storage?.setItem(FX_SETTINGS_KEY, JSON.stringify(clean))
  } catch { /* refused storage: the tuning lasts the session */ }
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
  return normalize(AUTO_LEVELS[level] ? {...settings, level} : settings)
}

export function clearTuning(settings) {
  return normalize({on: settings?.on, level: settings?.level})
}

export function setOn(settings, on) {
  return normalize({...settings, on})
}

// Does the level ever schedule this effect? What it does not, no tuning brings in: the sheet greys it.
export function levelUses(level, kind) {
  const rules = AUTO_LEVELS[level]
  if (!rules) return false
  switch (kind) {
    case "eco": case "pingpong": case "dub": return rules.alternate.includes(kind)
    case "salao": return true
    case "plateia": return rules.plateia > 0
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
  const {level, effects, mix} = normalize(settings), base = AUTO_LEVELS[level]
  const off = new Set(), amount = Object.fromEntries(Object.entries(RECOMMENDED_AMOUNTS).map(([kind, value]) => [kind, AMOUNT_WEIGHT[value]])), caps = {}
  for (const [kind, entry] of Object.entries(effects)) {
    if (entry.on === false) off.add(kind)
    if (entry.amount) amount[kind] = AMOUNT_WEIGHT[entry.amount]
    if (entry.cap != null && levelUses(level, kind)) caps[FX_CAPS[kind].rule] = entry.cap
  }
  const rules = {...base, ...mix, ...caps, trackLimit: mix.budget ?? presetTrackLimit(base), off, amount, alternate: base.alternate.filter(kind => !off.has(kind)),
    beds: base.beds.filter(kind => !off.has(kind)), radio: base.radio && !off.has("radio")}
  if (mix.atOnce != null) rules.layered = mix.atOnce > 1
  for (const [kind, {rule}] of Object.entries(FX_CAPS)) if (off.has(kind)) rules[rule] = 0
  return Object.freeze(rules)
}

// How many things the DJ changed ("2 ajustes seus"): each switch, amount, ceiling and mix number.
export function tuningCount(settings) {
  const {effects, mix} = normalize(settings)
  return Object.values(effects).reduce((n, entry) => n + Object.keys(entry).length, 0) + Object.keys(mix).length
}

// One string per plan the tuning yields: the level and the deviations, not Auto's switch.
export function tuningKey(settings) {
  const {level, effects, mix} = normalize(settings)
  return JSON.stringify([level, effects, mix])
}
