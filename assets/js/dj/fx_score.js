// The simulation spans the entire record. Two overlapping lanes cover the
// same seconds only once, even when a return extends beyond the next entry.
export function scoreSummary(plan, durationMs, partial = false) {
  const moves = plan.map(({kind, layer, fromMs, tailMs, rest, softEntry}) => ({
    kind, layer, fromMs: Math.max(0, softEntry?.fromMs ?? rest?.fromMs ?? fromMs), tailMs: Math.min(durationMs, tailMs),
  })).filter(m => m.fromMs < m.tailMs).sort((a, b) => a.fromMs - b.fromMs)
  let coveredMs = 0, end = 0
  for (const move of moves) {
    coveredMs += Math.max(0, move.tailMs - Math.max(end, move.fromMs))
    end = Math.max(end, move.tailMs)
  }
  return {moves, coveredMs, partial}
}

// Inspect the spans where the identities of the planned effects differ.
// This says nothing about loudness, or what has already played on the deck.
export function differences(left, right) {
  const points = [...new Set([...left, ...right].flatMap(m => [m.fromMs, m.tailMs]))].sort((a, b) => a - b)
  const active = (moves, at) => moves.filter(m => m.fromMs <= at && m.tailMs > at).map(m => m.kind)
  const spans = []
  for (let i = 0; i < points.length - 1; i++) {
    const at = points[i], a = active(left, at), b = active(right, at)
    if (a.length === b.length && [...a].sort().join() === [...b].sort().join()) continue
    spans.push({at, until: points[i + 1], left: a, right: b})
  }
  return spans
}

// A candidate can need dozens of cold signal measurements. Discover those
// windows without scanning PCM on the click or the pilot's 400 ms clock.
// One measurement is indivisible. A later pass may find a shorter window
// once we know that the longer one doesn't fit.
export function scoreMeasurements() {
  const results = new Map(), jobs = new Map()
  return {
    pending: () => jobs.size > 0,
    probe: (kind, measure) => (from, to) => {
      const key = kind + ":" + from + ":" + to
      if (results.has(key)) return results.get(key)
      if (!jobs.has(key)) jobs.set(key, () => measure(from, to))
      // Provisional only. Stop the search at eight beats until measured.
      return kind !== "accent"
    },
    advance(budgetMs = 4) {
      const limit = performance.now() + budgetMs
      for (const [key, measure] of jobs) {
        results.set(key, measure())
        jobs.delete(key)
        if (performance.now() >= limit) break
      }
    },
  }
}
