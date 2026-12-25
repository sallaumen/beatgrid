// This map forecasts the queue. It never drives a deck or decides a transition.
import {countdownTime, listeningMs} from "./passage_clock.js"

const MINUTE = 60_000
const MIN_SCALE = 44 / MINUTE
const duration = record => record.ms > 0 ? record.ms : 3 * MINUTE
const pause = record => !record.blocked && record.restMs > 0 ? record.restMs : 0

// A short cue still needs a legible target. A missing file keeps its place on the map.
export function widthOf(record, pxPerMs) {
  return Math.max(72, duration(record) * pxPerMs)
}

function fold(records, width, scale) {
  const lines = []
  let line = [], used = 0
  for (const record of records) {
    const size = widthOf(record, scale)
    if (line.length && used + size > width) {
      lines.push(line)
      line = []
      used = 0
    }
    line.push(record)
    used += size
  }
  if (line.length) lines.push(line)
  return lines
}

export function packLines(records, width, height) {
  const room = Math.max(1, Math.floor(height / 58))
  let pxPerMs = MIN_SCALE
  let lines = fold(records, width, pxPerMs)
  if (!records.length || lines.length > room) return {lines, pxPerMs}

  // Greedy folding needs the fewest lines at any given scale. Search up to
  // the scale that fills one whole line with the longest record.
  const longest = records.reduce((max, record) => Math.max(max, duration(record)), 0)
  let high = width / longest
  for (let i = 0; i < 32 && high > pxPerMs; i++) {
    const scale = (pxPerMs + high) / 2
    const candidate = fold(records, width, scale)
    if (candidate.length <= room) {
      lines = candidate
      pxPerMs = scale
    } else {
      high = scale
    }
  }
  return {lines, pxPerMs}
}

// ms is the time between entry and exit, and elapsedMs already starts at
// that entry. A pause belongs to the incoming record, before its start.
export function nightEnd(nowMs, records, at = 0, elapsedMs = 0) {
  const starts = []
  const current = Math.max(0, Math.min(at, records.length))
  let endMs = nowMs, approximate = false, nextRest = -1, nextRisk = -1

  for (let i = current; i < records.length; i++) {
    const record = records[i]
    const rest = i === current ? 0 : pause(record)
    starts[i] = i === current ? nowMs - Math.max(0, elapsedMs) : endMs + rest
    if (rest && nextRest < 0) nextRest = i
    if (nextRisk < 0 && (record.blocked || (i > current && !rest && record.jump))) nextRisk = i
    if (record.blocked) continue
    if (!(record.ms > 0)) approximate = true
    // The DJ may have let the planned exit pass while still on this track.
    endMs = Math.max(nowMs, starts[i] + duration(record))
  }

  // Extrapolate the past only for labels with no observed start. Uncertain
  // history cannot make a measured remaining programme less precise.
  for (let i = current - 1; i >= 0; i--) {
    const end = i + 1 < records.length ? starts[i + 1] - pause(records[i + 1]) : nowMs
    starts[i] = end - (records[i].blocked ? 0 : duration(records[i]))
  }
  return {endMs, starts, approximate, nextRest, nextRisk}
}

export function suggestedDeadline(startMs, hhmm) {
  if (!Number.isFinite(startMs) || typeof hhmm !== "string" || !/^([01]\d|2[0-3]):[0-5]\d$/.test(hhmm)) return null
  const [hour, minute] = hhmm.split(":").map(Number)
  const deadline = new Date(startMs)
  deadline.setHours(hour, minute, 0, 0)
  if (deadline < startMs) deadline.setDate(deadline.getDate() + 1)
  return Number.isNaN(deadline.getTime()) ? null : deadline.getTime()
}

// What is left until the passage, in the room's time like the Próxima card: the pitch
// changes it and a loop holds it.
export function passageIn(deck, sourceMs) {
  if (deck.loop.on) return ["espera", "Loop ligado"]
  return [countdownTime(Math.max(0, listeningMs(deck, sourceMs))), "Passagem em"]
}

// A move inserts into the remaining occurrences, not the original queue.
export function nextPosition(records, id, anchor) {
  if (id === anchor || !records.some(r => r.id === id)) return null
  return records.filter(r => r.id !== id).findIndex(r => r.id === anchor) + 2
}

export function minutesPast(endMs, limit) {
  return Math.floor(endMs / MINUTE) - Math.floor(limit / MINUTE)
}
