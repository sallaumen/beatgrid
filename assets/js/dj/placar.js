// The Placar: what happened in the set, as lances (+/- points with the reason).
// Every weight lives in CRITERIA, so tuning the evaluation is editing one table.
// Lances come only from what the booth already measures: the passage reading of a
// transition (passage_score.js) and the DJ's own throws the engine reports (one_click_fx.js).

export const SOURCES = ["Troca", "Silêncio", "Volume", "Efeito"]

export const CRITERIA = Object.freeze({
  // A measured transition (scorePassage score, 0-100).
  troca: Object.freeze({clean: {min: 85, points: 2}, good: {min: 70, points: 1}, poor: {below: 50, points: -1},
    // Findings that break the dance whatever the score.
    broken: {findings: ["tempo", "phase", "missing_pulse"], points: -2}}),
  // Measured loss of signal at the entry, exit or during the change.
  silencio: Object.freeze({findings: ["silent_entry", "silent_exit", "silent_tail", "gap"], points: -3}),
  // The level or the peaks jumped at the change.
  volume: Object.freeze({points: -1}),
  // A throw the DJ made by hand that rang to its end on the lyric.
  efeito: Object.freeze({points: 1}),
})

export const signed = n => (n > 0 ? "+" : n < 0 ? "−" : "") + Math.abs(n)

// The criteria as the panel's footer tells them: written from the table, so they cannot drift.
export function criteriaText() {
  const {troca, silencio, volume, efeito} = CRITERIA
  return `Troca medida: ${signed(troca.clean.points)} limpa, ${signed(troca.good.points)} boa, ` +
    `${signed(troca.poor.points)} ruim, ${signed(troca.broken.points)} pulso quebrado · ` +
    `silêncio ${signed(silencio.points)} · volume ${signed(volume.points)} · ` +
    `efeito à mão que soou até o fim na letra ${signed(efeito.points)}. Auto e efeito cancelado não pontuam.`
}

const KIND_NAMES = {eco: "Eco voz", salao: "Salão", radio: "Rádio", plateia: "Plateia", subida: "Subida", pingpong: "Ping-pong"}

// A measured transition becomes at most one lance: silence and volume come first,
// since they are what the floor feels; otherwise the score decides.
export function passageLance(result, {name, from, to}) {
  if (!result || !Array.isArray(result.metrics)) return null
  const where = `${from} → ${to}`
  const level = result.metrics.find(m => m.id === "level")
  const headroom = result.metrics.find(m => m.id === "headroom")
  const pulse = result.metrics.find(m => m.id === "pulse")
  if (level?.state === "poor" && CRITERIA.silencio.findings.includes(level.finding)) {
    return {source: "Silêncio", points: CRITERIA.silencio.points, reason: level.value, where}
  }
  if (level?.state === "poor" || headroom?.state === "poor") {
    const metric = level?.state === "poor" ? level : headroom
    return {source: "Volume", points: CRITERIA.volume.points, reason: metric.value, where}
  }
  const {troca} = CRITERIA
  if (pulse?.state === "poor" && troca.broken.findings.includes(pulse.finding)) {
    return {source: "Troca", points: troca.broken.points, reason: `${name}: ${pulse.value.toLowerCase()}`, where}
  }
  // A gesture (fade, echo, scratch…) has no grade, only readings: all good is a good change.
  if (result.score == null) {
    const clean = result.descriptive && result.metrics.length > 0 && result.metrics.every(m => m.state === "good")
    return clean ? {source: "Troca", points: troca.good.points, reason: `${name}: ${result.summary}`, where} : null
  }
  const points = result.score >= troca.clean.min ? troca.clean.points
    : result.score >= troca.good.min ? troca.good.points
    : result.score < troca.poor.below ? troca.poor.points : 0
  if (points === 0) return null
  return {source: "Troca", points, reason: `${name}: ${result.summary}`, where}
}

// These open on a sung line's first word; the other throws ring in the rest after it.
const ON_THE_ENTRY = ["plateia", "radio"]

// A throw scores when the DJ made it and the engine placed it on the lyric: on a line's
// entry, or in a rest it measured (gapMs). Auto's moves are the roteiro's, not the DJ's
// playing, and a rest nobody measured may be sung over: neither is a lance.
export function effectLance(report, {title, positionMs}) {
  if (report?.state !== "on" || report.origin === "auto" || report.anchor !== "voz") return null
  if (!ON_THE_ENTRY.includes(report.kind) && !Number.isFinite(report.gapMs)) return null
  const name = KIND_NAMES[report.kind] || report.kind
  const line = report.label ? ` “${report.label}”` : " cantada"
  // Where on the line the throw lands depends on the effect (one_click_fx.js findSpot).
  const what = report.kind === "plateia" ? `abriu a linha${line} para o salão cantar`
    : report.kind === "radio" ? `abriu na entrada da voz${line}`
    : `no respiro depois da linha${line}`
  return {source: "Efeito", points: CRITERIA.efeito.points, reason: `${name} ${what}`,
    where: `${title} ${clock(positionMs)}`}
}

// The engine's natural "off" comes from a timer set for the tail; a cancel comes sooner.
const FINISH_SLACK_MS = 60

// Follows the engine's reports (one_click_fx.js: armed, on with durationMs, off) and hands
// back a throw's lance only when it rang to its end. The engine says why an effect went
// off (reason "done": its tail ended); a report without a reason is told from a cancel, a
// seek or a load by arriving before the tail was over.
export function effectScorer(now = () => Date.now()) {
  const sounding = new Map()
  return (report, context) => {
    const key = `${report.deck}:${report.kind}`
    const was = sounding.get(key)
    sounding.delete(key)
    if (report.state === "on") {
      const lance = effectLance(report, context)
      if (lance) sounding.set(key, {lance, endsAt: now() + (report.durationMs || 0)})
      return null
    }
    if (report.state !== "off" || !was) return null
    const finished = report.reason == null ? now() >= was.endsAt - FINISH_SLACK_MS : report.reason === "done"
    return finished ? was.lance : null
  }
}

export function clock(ms) {
  const s = Math.max(0, Math.floor((ms || 0) / 1000))
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`
}

// Time on air as the head shows it: m:ss, with the hours once a set has them.
export function airClock(ms) {
  const hours = Math.floor((ms || 0) / 3_600_000)
  return hours > 0 ? `${hours}:${clock(ms % 3_600_000).padStart(5, "0")}` : clock(ms)
}

const KEY = "beatgrid:placar"
export const MAX_LANCES = 500
// One step of on-air time: a laptop that slept between two ticks did not play for hours.
const AIR_STEP_MAX_MS = 60_000
const DATE_MAX_MS = 8.64e15

const fresh = () => ({startedAt: null, airMs: 0, lances: [], dropped: {saldo: 0, good: 0, bad: 0}})

// Only what the panel can paint comes back from storage: a known source, finite points
// and a time a Date accepts. Anything else is dropped, never thrown on.
function restore(saved) {
  const state = fresh()
  if (!saved || !Array.isArray(saved.lances)) return state
  state.lances = saved.lances
    .filter(l => l && SOURCES.includes(l.source) && Number.isFinite(l.points) && Number.isFinite(l.at) && Math.abs(l.at) <= DATE_MAX_MS)
    .slice(-MAX_LANCES)
    .map(l => ({source: l.source, points: l.points, reason: String(l.reason ?? ""), where: String(l.where ?? ""), at: l.at}))
  if (Number.isFinite(saved.airMs) && saved.airMs > 0) state.airMs = saved.airMs
  state.startedAt = Number.isFinite(saved.startedAt) ? saved.startedAt : state.lances[0]?.at ?? null
  for (const key of Object.keys(state.dropped)) {
    if (Number.isFinite(saved.dropped?.[key])) state.dropped[key] = saved.dropped[key]
  }
  return state
}

// The session's lances, kept in sessionStorage so a reload mid-set keeps the Placar.
export function createPlacar({storage = null, now = () => Date.now()} = {}) {
  let state = fresh()
  try {
    state = restore(JSON.parse(storage?.getItem(KEY) || "null"))
  } catch { /* unreadable: start clean */ }
  let airFrom = null
  const save = () => {
    try {
      storage?.setItem(KEY, JSON.stringify(state))
    } catch { /* full or refused: the Placar still holds for this page */ }
  }

  return {
    // The set started sounding: the saldo line's time axis starts here.
    start() {
      if (state.startedAt == null) {
        state.startedAt = now()
        save()
      }
    },
    // Sampled by the panel: time counts only between two samples that found a deck playing.
    air(playing) {
      const at = now()
      if (airFrom != null) {
        const before = Math.floor(state.airMs / 60_000)
        state.airMs += Math.min(Math.max(0, at - airFrom), AIR_STEP_MAX_MS)
        if (Math.floor(state.airMs / 60_000) !== before) save()
      }
      airFrom = playing ? at : null
    },
    add(lance) {
      if (!lance) return null
      if (state.startedAt == null) state.startedAt = now()
      const entry = {...lance, at: now()}
      state.lances.push(entry)
      // Past the cap the oldest leave the list but stay in the totals.
      while (state.lances.length > MAX_LANCES) {
        const {points} = state.lances.shift()
        state.dropped.saldo += points
        if (points > 0) state.dropped.good++
        if (points < 0) state.dropped.bad++
      }
      save()
      return entry
    },
    lances() {
      return state.lances
    },
    summary() {
      const good = state.dropped.good + state.lances.filter(l => l.points > 0).length
      const bad = state.dropped.bad + state.lances.filter(l => l.points < 0).length
      const saldo = state.lances.reduce((sum, l) => sum + l.points, state.dropped.saldo)
      const minutes = state.airMs / 60_000
      return {saldo, good, bad, minutes, airMs: state.airMs, perMinute: minutes >= 1 ? saldo / minutes : null,
        startedAt: state.startedAt, base: state.dropped.saldo}
    },
    clear() {
      state = fresh()
      save()
    },
  }
}

// Points of the running saldo over the session, for the chart (x 0-1 by time, y the saldo).
export function saldoLine(lances, startedAt, nowMs, base = 0) {
  const span = Math.max(1, nowMs - startedAt)
  let run = base
  const points = [{x: 0, y: base}]
  for (const l of lances) {
    const x = Math.min(1, Math.max(0, (l.at - startedAt) / span))
    points.push({x, y: run})
    run += l.points
    points.push({x, y: run, lance: l})
  }
  points.push({x: 1, y: run})
  return points
}
