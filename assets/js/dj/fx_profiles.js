// Baixa keeps the signature palette. Larger arrangements can borrow
// replies and solo colours even on a mono record without isolated stems.
import {AUTO_LEVELS, DEFAULT_AUTO_LEVEL} from "./fx_visuals.js"

const shared = {eco: "normal", pingpong: "normal", salao: "pouco", subida: "pouco"}
const profile = (id, label, description, level, signature, limits = {}) => {
  const bed = id === "pulse" ? {jato: "normal"} : {phaser: "normal"}
  const medium = id === "classic" ? signature : {...shared, ...bed, ...signature}
  const high = id === "classic" ? signature : {reverso: "pouco", dub: "pouco", jato: "normal", ...medium}
  // Forrodélico keeps its former Alta arrangement on Média. Only Alta owns the loop.
  const remix = id === "psy" ? {...high, repete: "normal"} : high
  return Object.freeze({id, label, description, level, amounts: remix, limits: Object.freeze(limits),
    ...(id === "psy" ? {previousMedium: Object.freeze(medium)} : {}),
    palettes: Object.freeze({baixa: Object.freeze(signature), media: Object.freeze(id === "psy" ? high : medium), alta: Object.freeze(remix)})})
}

export const FX_PROFILES = Object.freeze([
  profile("classic", "Minha mesa", "A densidade decide quais efeitos entram na voz e na banda.", DEFAULT_AUTO_LEVEL,
    {suspensao: "muito"}),
  profile("roots", "Raiz", "Preserva a gravação e dá corpo à banda nos intervalos do canto.", "baixa",
    {calor: "muito", foco: "normal", acento: "pouco", eco: "pouco"},
    {calorMax: 1, focoMax: 1, acentoMax: 1}),
  profile("voice", "Cantador", "Responde à voz com Eco e Ping-pong. O Salão entra só nas pausas.", "media",
    {eco: "muito", pingpong: "normal", salao: "pouco"}, {salaoMax: 2}),
  profile("pulse", "Zabumba", "Marca ataques da banda e reserva o Repete para uma virada.", "media",
    {acento: "muito", repete: "pouco", reverso: "normal", eco: "pouco"},
    {acentoMax: 3, repeteMax: 1, reversoMax: 2}),
  profile("space", "Sanfona", "Abre os solos em estéreo e destaca a melodia sem trocar o pulso.", "media",
    {horizonte: "muito", foco: "muito", suspensao: "normal", oitava: "pouco", pingpong: "pouco"},
    {horizonteMax: 2, focoMax: 2, suspensaoMax: 1, oitavaMax: 1}),
  profile("psy", "Forrodélico", "Média mantém a antiga Alta. Alta acrescenta respostas curtas e pode repetir dois tempos antes da virada.", "alta",
    {radio: "muito", dub: "muito", reverso: "muito", pingpong: "pouco", phaser: "normal",
      varredura: "pouco", suspensao: "normal", horizonte: "normal"},
    {reversoMax: 2, suspensaoMax: 1, horizonteMax: 1}),
])

export const findProfile = id => FX_PROFILES.find(p => p.id === id)
export const profileId = settings => findProfile(settings?.profile)?.id ?? "classic"

// Only the stock levels inherit the legacy effect gates. Profile budgets
// include fills and leave Acento on its own, independent support pass.
export function paletteFor(profile, level, previousMedium) {
  return previousMedium && level === "media" && profile.previousMedium || profile.palettes[level]
}

export function profileRules(id, level, previousMedium = false) {
  const psyRemix = id === "psy" && level === "alta"
  const arrangement = id === "psy" && level === "media" && !previousMedium ? "alta" : level
  const base = AUTO_LEVELS[arrangement]
  if (id === "classic") return base
  const profile = findProfile(id)
  const {limits} = profile
  const amounts = paletteFor(profile, level, previousMedium)
  const allows = kind => Object.hasOwn(amounts, kind)
  const beds = AUTO_LEVELS.alta.beds.filter(allows)
  const fillMax = beds.length ? base.fillMax : 0
  const density = psyRemix ? 4 : {baixa: 1, media: 2, alta: 3}[arrangement]
  const budget = (arrangement === "media" ? 8 : base.budget + base.fillMax) - fillMax + (psyRemix ? 4 : 0)
  const {atOnce, layered, useReserve, soloReply, introBeats, fillBeats} = base
  const verseRoom = base.verseRoom && id !== "voice"
  const psychedelicHigh = id === "psy" && arrangement === "alta"
  return {...AUTO_LEVELS.baixa, reversoMax: base.reversoMax, ...limits, budget, fillMax, beds,
    atOnce, layered, verseRoom, useReserve, soloReply, introBeats, fillBeats,
    ...(psyRemix ? {psyRemix, repeteMax: 1} : {}),
    psychedelicHigh, ...(psychedelicHigh ? {horizonteMax: 3} : {}),
    replyLimit: id === "voice" ? null : density,
    band: id === "voice" && level === "baixa" ? 0 : budget,
    minGapBeats: id === "roots" && level === "baixa" ? 2 : 1, alternate: AUTO_LEVELS.alta.alternate.filter(allows),
    radio: allows("radio"), lush: id === "voice" || id === "psy"}
}
