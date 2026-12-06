// Candidate for offline comparison against hand-marked downbeats. Never called on the audio thread.
// Attack of the lows around each tracked beat. Average consecutive samples before
// low-passing; the pre-beat window also catches a tracked pulse that is slightly late.
export function bassAttacks(beats, pcm, sampleRate) {
  if (!pcm?.length || !(sampleRate > 0) || !beats?.length) return null
  const stride = Math.max(1, Math.round(sampleRate / 2000))
  const alpha = 1 - Math.exp(-2 * Math.PI * 150 * stride / sampleRate)
  return beats.map(ms => {
    const begin = Math.round((ms - 115) * sampleRate / 1000)
    let low = 0, previous = 0, strongest = 0, energy = 0, frames = 0
    for (let i = Math.max(0, begin); i + stride <= Math.min(pcm.length, begin + .23 * sampleRate); i += stride) {
      let sum = 0
      for (let j = i; j < i + stride; j++) sum += pcm[j]
      low += alpha * (sum / stride - low)
      energy += low * low
      if (++frames < 20) continue
      if (i > begin + .055 * sampleRate) strongest = Math.max(strongest, energy - previous * .7)
      previous = energy
      energy = frames = 0
    }
    return Math.log1p(100 * strongest)
  })
}

function nearestBeat(beats, ms) {
  let lo = 0, hi = beats.length - 1
  while (hi - lo > 1) {
    const mid = (lo + hi) >> 1
    if (beats[mid] < ms) lo = mid
    else hi = mid
  }
  return ms - beats[lo] <= beats[hi] - ms ? lo : hi
}

// Each new phrase can begin on a different beat after a live turnaround. Agreement
// across sung entries and a recurring low-register pulse breaks the four-way tie.
export function sectionAnchors(beats, attacks, starts, lines, phaseMs) {
  if (!beats || beats.length < 4 || !starts.length) return []
  const anchors = []
  let phase = nearestBeat(beats, phaseMs) % 4
  for (let k = 0; k < starts.length; k++) {
    const start = starts[k], end = starts[k + 1] ?? Infinity
    const i = nearestBeat(beats, start)
    const stop = Math.min(beats.length, i + 48, Number.isFinite(end) ? nearestBeat(beats, end) : beats.length)
    const lyric = [0, 0, 0, 0], low = [0, 0, 0, 0], recurring = [0, 0, 0, 0], counts = [0, 0, 0, 0]
    for (const ms of lines) {
      if (ms < start || ms >= end || ms > beats[Math.max(i, stop - 1)]) continue
      const j = nearestBeat(beats, ms), period = beats[j + 1] - beats[j] || beats[j] - beats[j - 1]
      lyric[j % 4] += Math.max(0, 1 - Math.abs(ms - beats[j]) / (.55 * period))
    }
    for (let j = i; attacks && j < stop; j++) {
      const p = j % 4, strength = attacks[j]
      counts[p]++
      low[p] += strength
      if (j >= i + 4) recurring[p] += Math.min(strength, attacks[j - 4])
    }
    const normalized = values => {
      const min = Math.min(...values), spread = Math.max(...values) - min
      return values.map(v => (v - min) / Math.max(1, spread))
    }
    const voice = normalized(lyric)
    const bass = normalized(low.map((v, p) => v / Math.max(1, counts[p])))
    const repeat = normalized(recurring.map((v, p) => v / Math.max(1, counts[p] - 1)))
    const scores = voice.map((v, p) => v + .45 * bass[p] + .40 * repeat[p] + (p === phase ? .18 : 0))
    const order = [0, 1, 2, 3].sort((a, b) => scores[b] - scores[a])
    if (stop - i >= 8 && scores[order[0]] - scores[order[1]] > .18 &&
        (lyric[order[0]] >= 1 || (bass[order[0]] > .3 && repeat[order[0]] > .3))) phase = order[0]
    let index = i + ((phase - i % 4 + 6) % 4 - 2)
    if (index < 0) index += 4
    if (index >= beats.length) index -= 4
    anchors.push({ms: start, index, phase})
  }
  return anchors
}
