// Baixa keeps the signature palette. Larger arrangements can borrow
// replies and solo colours even on a mono record without isolated stems.
import {AUTO_LEVELS, DEFAULT_AUTO_LEVEL} from "./fx_visuals.js"

const shared = {eco: "normal", pingpong: "normal", salao: "pouco", subida: "pouco"}
const profile = (id, label, description, level, signature, limits = {}) => {
  const bed = id === "pulse" ? {jato: "normal"} : {phaser: "normal"}
  const medium = id === "classic" ? signature : {...shared, ...bed, ...signature}
  const high = id === "classic" ? signature : {reverso: "pouco", dub: "pouco", jato: "normal", ...medium}
  return Object.freeze({id, label, description, level, amounts: high, limits: Object.freeze(limits),
    palettes: Object.freeze({baixa: Object.freeze(signature), media: Object.freeze(medium), alta: Object.freeze(high)})})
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
  profile("psy", "Forrodélico", "Alterna Dub e Reverso na voz. Na banda, usa Phaser e pode abrir o estéreo com Horizonte.", "alta",
    {radio: "muito", dub: "muito", reverso: "muito", pingpong: "pouco", phaser: "normal",
      varredura: "pouco", suspensao: "normal", horizonte: "normal"},
    {reversoMax: 2, suspensaoMax: 1, horizonteMax: 1}),
])

export const findProfile = id => FX_PROFILES.find(p => p.id === id)
export const profileId = settings => findProfile(settings?.profile)?.id ?? "classic"

// Only the stock levels inherit the legacy effect gates. Profile budgets
// include fills and leave Acento on its own, independent support pass.
export function profileRules(id, level) {
  const base = AUTO_LEVELS[level]
  if (id === "classic") return base
  const {palettes, limits} = findProfile(id)
  const amounts = palettes[level]
  const allows = kind => Object.hasOwn(amounts, kind)
  const beds = AUTO_LEVELS.alta.beds.filter(allows)
  const fillMax = beds.length ? base.fillMax : 0
  const density = {baixa: 1, media: 2, alta: 3}[level]
  const budget = (level === "media" ? 8 : base.budget + base.fillMax) - fillMax
  const {atOnce, layered, useReserve, soloReply, introBeats, fillBeats} = base
  const verseRoom = base.verseRoom && id !== "voice"
  const psychedelicHigh = id === "psy" && level === "alta"
  return {...AUTO_LEVELS.baixa, reversoMax: base.reversoMax, ...limits, budget, fillMax, beds,
    atOnce, layered, verseRoom, useReserve, soloReply, introBeats, fillBeats,
    psychedelicHigh, ...(psychedelicHigh ? {horizonteMax: 3} : {}),
    replyLimit: id === "voice" ? null : density,
    band: id === "voice" && level === "baixa" ? 0 : budget,
    minGapBeats: id === "roots" && level === "baixa" ? 2 : 1, alternate: AUTO_LEVELS.alta.alternate.filter(allows),
    radio: allows("radio"), lush: id === "voice" || id === "psy"}
}
