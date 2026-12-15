// The pilot observes a boundary; it never starts audio here. Count the same
// phrases as the roteiro and only within the measured part of a drifting grid.
import {roteiroGrid} from "./fx_roteiro.js"

export function nextProfileBoundary(track, deck, phase, protectedWindows) {
  const {beats, lyrics, markers} = track ?? {}
  const {bpm} = deck, durationMs = deck.durationMs ?? Infinity, now = deck.positionMs()
  if (!(bpm > 0)) return Infinity
  const {grid, spans} = roteiroGrid({lines: lyrics, bpm, beats, durationMs, gridPhaseMs: phase})
  let next = Infinity
  function consider(at) {
    if (!(at > now && at < next && at < durationMs)) return
    const until = at + grid.beatMs(at)
    if (protectedWindows.some(([a, b]) => a < until && b > at)) return
    next = at
  }
  // The recognizer can protect a line beyond the measured stop. In that
  // case only count the part of the measured breath left after both ends.
  for (const {line, voiceEndMs, endMs, gapMs, nextMs} of spans) {
    if (voiceEndMs == null || gapMs == null) continue
    const at = Math.max(voiceEndMs, endMs ?? 0)
    if (at > voiceEndMs && !Number.isFinite(line.gap_ms)) continue
    const until = Math.min(voiceEndMs + gapMs, nextMs, durationMs)
    if (until - at >= grid.beatMs(at)) consider(at)
  }
  for (const marker of markers ?? []) {
    if (["intro", "cue", "outro"].includes(marker.type)) consider(marker.ms)
  }
  if (grid.tracked) {
    let at = grid.line(Math.max(now + 1, beats[0]), 8, "ceil")
    while (at < next && at <= beats.at(-1)) {
      consider(at)
      const following = grid.line(at + 1, 8, "ceil")
      if (!(following > at)) break
      at = following
    }
  }
  return next
}
