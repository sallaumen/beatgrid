// The Placar: what happened in the set, as lances (+/- points with the reason).
// Every weight lives in CRITERIA, so tuning the evaluation is editing one table.
// Lances come only from what the booth already measures: the passage reading of a
// transition (passage_score.js) and the effects the engine reports (one_click_fx.js).

export const SOURCES = ["Troca", "Silêncio", "Volume", "Efeito"]

export const CRITERIA = Object.freeze({
  // A measured transition (scorePassage score, 0-100).
  troca: Object.freeze({clean: {min: 85, points: 2}, good: {min: 70, points: 1}, poor: {below: 50, points: -1},
    // Findings that break the dance whatever the score.
    broken: {findings: ["tempo", "phase", "missing_pulse"], points: -2}}),
  // A silent entry or exit stops the floor.
  silencio: Object.freeze({findings: ["silent_entry", "silent_exit"], points: -3}),
  // The level or the peaks jumped at the change.
  volume: Object.freeze({points: -1}),
  // An effect that sounded on a sung line's end.
  efeito: Object.freeze({points: 1}),
})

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

// An effect counts once, when it sounds on the end of a sung line.
export function effectLance(report, {title, positionMs}) {
  if (report?.state !== "on" || report.anchor !== "voz") return null
  const name = KIND_NAMES[report.kind] || report.kind
  const by = report.origin === "auto" ? " (Auto)" : ""
  const line = report.label ? ` “${report.label}”` : " cantada"
  // Where on the line the throw lands depends on the effect (one_click_fx.js findSpot).
  const what = report.kind === "plateia" ? `abriu a linha${line} para o salão cantar`
    : report.kind === "radio" ? `abriu na entrada da voz${line}`
    : `no fim da linha${line}`
  return {source: "Efeito", points: CRITERIA.efeito.points, reason: `${name}${by} ${what}`,
    where: `${title} ${clock(positionMs)}`}
}

export function clock(ms) {
  const s = Math.max(0, Math.floor((ms || 0) / 1000))
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`
}

const KEY = "beatgrid:placar"

// The session's lances, kept in sessionStorage so a reload mid-set keeps the Placar.
export function createPlacar({storage = null, now = () => Date.now()} = {}) {
  let state = {startedAt: null, lances: []}
  try {
    const saved = JSON.parse(storage?.getItem(KEY) || "null")
    if (saved && Array.isArray(saved.lances)) state = saved
  } catch { /* unreadable: start clean */ }
  const save = () => {
    try {
      storage?.setItem(KEY, JSON.stringify(state))
    } catch { /* full or refused: the Placar still holds for this page */ }
  }

  return {
    // The set started sounding: the per-minute rate counts from here.
    start() {
      if (state.startedAt == null) {
        state.startedAt = now()
        save()
      }
    },
    add(lance) {
      if (!lance) return null
      if (state.startedAt == null) state.startedAt = now()
      const entry = {...lance, at: now()}
      state.lances.push(entry)
      save()
      return entry
    },
    lances() {
      return state.lances
    },
    summary() {
      const good = state.lances.filter(l => l.points > 0).length
      const bad = state.lances.filter(l => l.points < 0).length
      const saldo = state.lances.reduce((sum, l) => sum + l.points, 0)
      const minutes = state.startedAt == null ? 0 : (now() - state.startedAt) / 60_000
      return {saldo, good, bad, minutes, perMinute: minutes >= 1 ? saldo / minutes : null, startedAt: state.startedAt}
    },
    clear() {
      state = {startedAt: null, lances: []}
      save()
    },
  }
}

// Points of the running saldo over the session, for the chart (x 0-1 by time, y the saldo).
export function saldoLine(lances, startedAt, nowMs) {
  const span = Math.max(1, nowMs - startedAt)
  let run = 0
  const points = [{x: 0, y: 0}]
  for (const l of lances) {
    const x = Math.min(1, Math.max(0, (l.at - startedAt) / span))
    points.push({x, y: run})
    run += l.points
    points.push({x, y: run, lance: l})
  }
  points.push({x: 1, y: run})
  return points
}
