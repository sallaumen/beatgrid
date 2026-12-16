// Sample short windows across two bars, not the full PCM on the playback
// timer. Changes in level and high-frequency content are evidence for a
// gesture, never a vocal detector or an identification of an instrument.
const measurements = new WeakMap()

export function bandPhrase(audio, from, to) {
  if (!(audio?.sampleRate > 0 && audio.numberOfChannels > 0 && to > from)) return null
  let cache = measurements.get(audio)
  if (!cache) { cache = new Map(); measurements.set(audio, cache) }
  const key = from + ":" + to
  if (cache.has(key)) return cache.get(key)
  const result = measure(audio, from, to)
  if (cache.size >= 256) cache.clear()
  cache.set(key, result)
  return result
}

function measure(audio, from, to) {
  const rate = audio.sampleRate, left = audio.getChannelData(0)
  const right = audio.numberOfChannels > 1 ? audio.getChannelData(1) : left
  const start = Math.round(from * rate / 1000), end = Math.round(to * rate / 1000)
  if (start < 0 || end > Math.min(left.length, right.length)) return null
  const width = Math.round(rate * 0.012)
  if (width < 2 || width * 32 > end - start) return null
  const bars = []
  for (let bar = 0; bar < 2; bar++) {
    let power = 0, edge = 0, side = 0, active = 0
    for (let slice = 0; slice < 16; slice++) {
      const offset = start + Math.floor((bar * 16 + slice) * (end - start) / 32)
      let energy = 0
      for (let i = offset + 1; i < offset + width; i++) {
        const mid = (left[i] + right[i]) / 2
        energy += mid * mid
        side += ((left[i] - right[i]) / 2) ** 2
        edge += (mid - (left[i - 1] + right[i - 1]) / 2) ** 2
      }
      if (energy > width * 0.01 ** 2) active++
      power += energy
    }
    if (active < 10) return null
    bars.push({level: Math.sqrt(power), width: Math.sqrt(side / power), brightness: Math.sqrt(edge / power) * rate / 44100})
  }
  const [a, b] = bars
  const change = (x, y) => Math.abs(x - y) / Math.max(x, y, 1e-6)
  const contrast = Math.max(change(a.level, b.level), change(a.brightness, b.brightness))
  if (contrast < 0.09 || Math.max(a.brightness, b.brightness) < 0.035) return null
  return {contrast, bright: b.brightness > a.brightness, widthChange: b.width - a.width,
    rising: b.level >= 1.2 * a.level, easing: b.level < a.level}
}
