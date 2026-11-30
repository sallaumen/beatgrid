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

// Bass attacks can disappear in the full-band RMS of a sustained accordion or
// land half a beat away from a bright triangle. Look for periodic attacks in
// individual bands, then require the same phase in both halves of the window.
export function bandPulse(pcm, sampleRate, position, bpm) {
  const hop = Math.max(1, Math.round(sampleRate / 100)), dt = hop / sampleRate
  const size = Math.min(640, Math.floor(pcm.length / hop))
  if (size < 240) return null
  const first = Math.max(0, Math.min(Math.floor(position / dt - size / 2), Math.floor(pcm.length / hop) - size))
  const stride = Math.max(1, Math.floor(sampleRate / 8000))
  const alpha = 1 - Math.exp(-2 * Math.PI * 140 * stride / sampleRate)
  const bands = [[], []]
  let low1 = 0, low2 = 0
  for (let i = 0; i < size; i++) {
    let bass = 0, mids = 0
    const begin = (first + i) * hop
    for (let j = 0; j < hop; j += stride) {
      const sample = pcm[begin + j]
      low1 += alpha * (sample - low1)
      low2 += alpha * (low1 - low2)
      bass += low2 * low2
      mids += (sample - low2) ** 2
    }
    const count = Math.ceil(hop / stride)
    bands[0].push(Math.sqrt(bass / count))
    bands[1].push(Math.sqrt(mids / count))
  }
  const here = Math.floor(position / dt) - first
  const local = bands[0].slice(Math.max(0, here - 12), here + 13)
  const localMid = bands[1].slice(Math.max(0, here - 12), here + 13)
  if (Math.max(...local, ...localMid) < .001) return null
  const low = periodicAttacks(bands[0], dt, bpm)
  const mid = periodicAttacks(bands[1], dt, bpm)
  const fit = low && (!mid || low.rank + .14 >= mid.rank) ? low : mid
  return fit && {period: fit.period, origin: (first + fit.phase) * dt, rank: fit.rank}
}

function periodicAttacks(levels, dt, bpm) {
  const mean = levels.reduce((a, b) => a + b) / levels.length
  if (mean < .001) return null
  const flux = levels.map((v, i) => i < 4 ? 0 : Math.max(0, v - (levels[i - 2] + levels[i - 3] + levels[i - 4]) / 3))
  const ceiling = quantile(flux, .98)
  if (ceiling < Math.max(.001, mean * .075)) return null
  const values = flux.map(v => Math.min(v, ceiling))
  const avg = values.reduce((a, b) => a + b) / values.length
  const centered = values.map(v => v - avg)
  const energy = centered.reduce((sum, x) => sum + x * x, 0)
  let best = null
  for (let lag = Math.round(.29 / dt); lag <= Math.round(1.02 / dt); lag++) {
    let sum = 0
    for (let i = lag; i < centered.length; i++) sum += centered[i] * centered[i - lag]
    const corr = sum / (energy * (1 - lag / centered.length))
    if (corr < .24) continue
    const reference = bpm > 0 ? bpm : 108
    // A diffuse pattern far from the record's annotated tempo is usually
    // syncopation or a fill. Strong repeated attacks may override a wrong tag.
    if (bpm > 0 && Math.abs(60 / (lag * dt * bpm) - 1) > .23 && corr < .78) continue
    const rank = corr - .21 * Math.abs(Math.log2(60 / (lag * dt * reference)))
    if (!best || rank > best.rank) best = {lag, rank}
  }
  if (!best) return null
  // Refine the period between integer lags by following the same attack in
  // the first and second halves. A competing offbeat gets no phase authority.
  const {lag, rank} = best, width = Math.max(2, Math.round(.04 / dt))
  const halves = [new Float64Array(lag), new Float64Array(lag)]
  for (let i = 4; i < values.length; i++) {
    const half = halves[Number(i >= values.length / 2)]
    for (let k = -width; k <= width; k++) half[(i + k + lag) % lag] += values[i] * (1 - Math.abs(k) / (width + 1))
  }
  const phases = halves.map(hist => hist.indexOf(Math.max(...hist)))
  const delta = phases[1] - phases[0] - lag * Math.round((phases[1] - phases[0]) / lag)
  if (Math.abs(delta) > lag * .15) return null
  if (halves.some(hist => Math.max(...hist) < 1.65 * hist.reduce((a, b) => a + b) / lag)) return null
  const correction = delta / (values.length / (2 * lag))
  return {period: (lag + correction) * dt, phase: phases[0] - delta / 2, rank}
}
