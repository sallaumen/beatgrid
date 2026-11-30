// Fit measured transient times in recording seconds. A BPM tag can only break a tie.
export const rms = frames => Math.sqrt(frames.reduce((sum, f) => sum + f.rms ** 2, 0) / frames.length)

export function quantile(values, p) {
  const sorted = [...values].sort((a, b) => a - b)
  return sorted[Math.floor((sorted.length - 1) * p)]
}

export function attacks(frames, offset, dt) {
  const envelope = frames.map((f, i) => f.onset ?? Math.max(0, f.rms - (frames[i - 1]?.rms ?? f.rms)))
  const background = quantile(envelope, 0.5)
  const threshold = Math.max(0.0003, rms(frames) * 0.14, background + 3 * quantile(envelope.map(v => Math.abs(v - background)), 0.5))
  const peaks = []
  for (let i = 0; i < frames.length; i++) {
    const strength = envelope[i]
    if (strength <= threshold || strength <= (envelope[i - 1] ?? 0) || strength < (envelope[i + 1] ?? 0)) continue
    const time = (offset + i) * dt
    const last = peaks.at(-1)
    if (last && time - last.time < 0.11) {
      if (strength > last.strength) peaks[peaks.length - 1] = {time, strength}
    } else peaks.push({time, strength})
  }
  return peaks
}

// Count occupied beats as well as matched attacks. Otherwise a nearly empty
// double-tempo grid, or a few coincident hits in a noisy fill, can win.
export function beatGrid(peaks, bpm) {
  if (peaks.length < 3) return null
  const cap = quantile(peaks.map(p => p.strength), 0.8) * 1.5
  const weights = peaks.map(p => Math.min(cap, p.strength))
  const total = weights.reduce((a, b) => a + b, 0)
  const periods = new Set()
  peaks.forEach(({time}, i) => {
    for (let j = Math.max(i - 5, 0); j < i; j++) {
      for (let beats = 1; beats <= 4; beats++) {
        const period = (time - peaks[j].time) / beats
        if (period >= 0.23 && period <= 1.15) periods.add(Math.round(period * 500) / 500)
      }
    }
  })

  let best = null
  for (const period of periods) {
    for (const anchor of peaks) {
      let hits = 0, matched = 0, residual = 0, first, last
      let sumN = 0, sumT = 0, sumNT = 0, sumNN = 0
      for (let i = 0; i < peaks.length; i++) {
        const t = peaks[i].time
        const n = Math.round((t - anchor.time) / period)
        const error = Math.abs(t - anchor.time - n * period) / period
        if (error > 0.12 || n === last) continue
        if (hits === 0) first = n
        hits++
        last = n
        const w = weights[i]
        matched += w
        residual += w * error
        sumN += w * n
        sumT += w * t
        sumNT += w * n * t
        sumNN += w * n * n
      }
      const coverage = hits / (last - first + 1)
      const share = matched / total
      if (hits < 3 || share < 0.56 || coverage < 0.72) continue
      const fit = Math.sqrt(share * coverage) - residual / matched
      if (fit < 0.72) continue
      // Prefer a musically plausible tactus when two measured grids are tied.
      const reference = Number.isFinite(bpm) && bpm > 0 ? bpm : 120
      const rank = fit - 0.015 * Math.abs(Math.log2(60 / period / reference))
      if (!best || rank > best.rank) {
        const step = (matched * sumNT - sumN * sumT) / (matched * sumNN - sumN ** 2)
        best = {period: step, origin: (sumT - step * sumN) / matched, rank}
      }
    }
  }
  return best
}
