// Preserve the DJ's fractional pickup relative to the closest measured beat.
// Never extrapolate a distant section from the average BPM of a live record.
function pickup(track, ms) {
  if (!track.markers?.some(m => m.type === "cue" && m.source === "manual" &&
      m.role === "chorus" && m.ms === ms)) return null
  const beats = track.beats
  if (!beats?.length || ms < beats[0]) return null
  let index = beats.findIndex(at => at >= ms)
  if (index <= 0) return null
  if (ms - beats[index - 1] < beats[index] - ms) index--
  const beat = beats[index] - beats[index - 1]
  const start = ms - beat
  return beat >= 250 && beat <= 1350 && start >= (track.opening?.start_ms ?? 0) ? start : null
}

// A manual cue only positions the idle record. The usual Corte control still
// owns the launch, including its readiness check and queue advancement.
export function cueChorus(engine, hint, recordingId, chorusMs) {
  const {track, deck: id, transition} = hint ?? {}
  const deck = engine.decks[id]
  if (!deck || track?.recording_id !== recordingId || deck.trackId !== track.id) {
    return {error: "A próxima faixa mudou. Confira a fila."}
  }
  const snap = engine.snapshot()
  if (snap.auto) return {error: "Desligue o Auto das transições para preparar o corte manual."}
  if (snap.activeDeck === id || !snap.hintReady || snap.transitioning || snap.breather ||
      snap.breatherTail || snap.waitingForNext || transition?.breather || engine.passage() ||
      deck.audible() || deck.playPending || deck.loop.on) {
    return {error: "Aguarde o deck livre, sem loop, respiro ou passagem armada."}
  }
  const ms = chorusMs === null
    ? transition?.to_ms ?? track.opening?.start_ms ?? 0
    : pickup(track, chorusMs)
  if (!Number.isFinite(ms) || ms < 0 || ms >= snap[id].durMs || chorusMs >= snap[id].durMs) {
    return {error: "Confira a marca do refrão e a batida anterior."}
  }
  engine.cueTo(id, ms)
  return {ms, deck: id}
}
