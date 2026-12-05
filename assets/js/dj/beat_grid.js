// The record's beat grid: where its beats, bars and phrases fall. Built from the beats the analyzer
// tracked on the record (tracks.beat_times_ms) when it has them, else a steady grid from the deck's
// BPM and a phase. Measured on the DJ's records (docs/superpowers/specs/2026-12-03-beat-grid-audit.md),
// a live forró drifts 1-3% around its mean tempo: a steady grid sits a beat off the band within a
// minute or two, so the effects and Auto's roteiro count on the tracked beats.
//
//   beatMs(at)            the beat's length around `at` (the median of the tracked beats near it)
//   line(ms, every, mode) the grid line `every` beats apart (1 beat, 4 a bar, 8 a phrase) that is
//                         nearest ("round"), at or before ("floor") or at or after ("ceil") ms
//   shift(ms, n)          the beat n beats after (n < 0: before) the beat nearest ms
// Bars count from the beat nearest `phaseMs`. A lyric section in `sectionsMs` starts a new
// phrase count on its nearest bar. Beyond the tracked beats the grid uses the last interval.

const NEAR_BEATS = 4 // the beats on each side that say how long a beat is around a moment

export function beatGrid({beats = null, bpm, phaseMs = 0, sectionsMs = []}) {
  const steady = 60_000 / bpm
  const times = Array.isArray(beats) && beats.length >= 2 ? beats : null
  if (!times) return steadyGrid(steady, phaseMs)

  const last = times.length - 1
  const edgeBeat = side => side < 0 ? times[1] - times[0] : times[last] - times[last - 1]
  // A beat number for every moment: whole numbers on the tracked beats, carried on steadily past them.
  const indexOf = ms => {
    if (ms <= times[0]) return (ms - times[0]) / edgeBeat(-1)
    if (ms >= times[last]) return last + (ms - times[last]) / edgeBeat(1)
    let lo = 0, hi = last
    while (hi - lo > 1) {
      const mid = (lo + hi) >> 1
      if (times[mid] <= ms) lo = mid
      else hi = mid
    }
    return lo + (ms - times[lo]) / (times[hi] - times[lo])
  }
  const timeOf = index => {
    if (index <= 0) return times[0] + index * edgeBeat(-1)
    if (index >= last) return times[last] + (index - last) * edgeBeat(1)
    const lo = Math.floor(index)
    return times[lo] + (index - lo) * (times[lo + 1] - times[lo])
  }
  const anchor = Math.round(indexOf(phaseMs))
  // Restart eight- and sixteen-beat counts at the bar nearest each sung section.
  // The bar phase still belongs to the intro until a better one is demonstrated.
  const sectionBars = [...new Set(sectionsMs.filter(Number.isFinite).map(ms =>
    anchor + 4 * Math.round((indexOf(ms) - anchor) / 4)))].sort((a, b) => a - b)
  return {
    tracked: true,
    beatMs(at) {
      const i = Math.round(indexOf(at))
      const from = Math.max(0, Math.min(i - NEAR_BEATS, last - 1)), to = Math.min(last, Math.max(i + NEAR_BEATS, from + 1))
      const intervals = []
      for (let k = from; k < to; k++) intervals.push(times[k + 1] - times[k])
      intervals.sort((a, b) => a - b)
      return intervals[intervals.length >> 1]
    },
    line(ms, every = 1, mode = "round") {
      // Within a hair of a line counts as on it: the tracked beats are whole milliseconds.
      const position = indexOf(ms)
      let base = anchor, ceiling = Infinity
      if (every >= 8) {
        for (const section of sectionBars) {
          if (section > position + 1e-6) { ceiling = section; break }
          base = section
        }
      }
      const at = (position - base) / every
      const near = Math.round(at)
      if (Math.abs(at - near) < 1e-6) return timeOf(base + near * every)
      const previous = base + Math.floor(at) * every
      const following = Math.min(previous + every, ceiling)
      if (mode === "floor") return timeOf(previous)
      if (mode === "ceil") return timeOf(following)
      return timeOf(position - previous < following - position ? previous : following)
    },
    shift(ms, n) {
      return timeOf(Math.round(indexOf(ms)) + n)
    },
  }
}

function steadyGrid(beat, phaseMs) {
  const round = {round: Math.round, floor: Math.floor, ceil: Math.ceil}
  return {
    tracked: false,
    beatMs: () => beat,
    line(ms, every = 1, mode = "round") {
      const span = every * beat, at = (ms - phaseMs) / span
      const near = Math.round(at)
      return phaseMs + (Math.abs(at - near) < 1e-9 ? near : round[mode](at)) * span
    },
    shift: (ms, n) => ms + n * beat,
  }
}
