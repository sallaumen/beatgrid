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
  // A measured breath also works without beat tracking. Never infer a break
  // from a subtitle's display end or a short pause inside a sung motif.
  for (const {voiceEndMs, gapMs} of spans) {
    if (voiceEndMs != null && gapMs >= grid.beatMs(voiceEndMs)) consider(voiceEndMs)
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
