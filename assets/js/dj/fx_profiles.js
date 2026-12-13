// A profile chooses a palette. Density changes the space it can occupy, not
// the kinds of moves the DJ picked. The classic booth keeps its old levels.
import {AUTO_LEVELS, DEFAULT_AUTO_LEVEL} from "./fx_visuals.js"

const profile = (id, label, description, level, amounts, limits = {}) => Object.freeze({
  id, label, description, level, amounts: Object.freeze(amounts), limits: Object.freeze(limits),
})

export const FX_PROFILES = Object.freeze([
  profile("classic", "Minha mesa", "Seus ajustes originais de sensibilidade e efeitos.", DEFAULT_AUTO_LEVEL,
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
  profile("psy", "Forrodélico", "Combina Rádio, Dub e Eco reverso com movimento nos trechos instrumentais.", "alta",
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
  const {amounts, limits} = findProfile(id)
  const allows = kind => Object.hasOwn(amounts, kind)
  const beds = AUTO_LEVELS.alta.beds.filter(allows)
  const fillMax = beds.length ? base.fillMax : 0
  const density = {baixa: 1, media: 2, alta: 3}[level]
  const budget = 4 * density - fillMax
  const atOnce = id === "psy" ? Math.min(2, base.atOnce) : 1
  return {...AUTO_LEVELS.baixa, ...limits, budget, fillMax, beds, atOnce, layered: atOnce > 1,
    replyLimit: id === "voice" ? null : density,
    introBeats: base.introBeats, fillBeats: base.fillBeats, band: id === "voice" ? 0 : budget,
    minGapBeats: id === "roots" ? 2 : 1, alternate: AUTO_LEVELS.alta.alternate.filter(allows),
    radio: allows("radio"), lush: id === "voice" || id === "psy"}
}
