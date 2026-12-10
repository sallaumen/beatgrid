// A bounded spectral measurement of the instrumental passage. The result is
// a stationary family of oscillator frequencies, never replayed PCM.
const SIZE = 8192, FRAMES = 16, MIN_HZ = 260, MAX_HZ = 1900
const tau = 2 * Math.PI
const window = Float64Array.from({length: SIZE}, (_, i) => .5 - .5 * Math.cos(tau * i / SIZE))
const cos = Float64Array.from({length: SIZE / 2}, (_, i) => Math.cos(tau * i / SIZE))
const sin = Float64Array.from({length: SIZE / 2}, (_, i) => -Math.sin(tau * i / SIZE))
const reversed = Uint16Array.from({length: SIZE}, (_, i) => {
  let n = i, j = 0
  for (let bit = SIZE; bit > 1; bit >>= 1) { j = (j << 1) | (n & 1); n >>= 1 }
  return j
})

function transform(re, im) {
  for (let width = 2; width <= SIZE; width *= 2) {
    const step = SIZE / width, half = width / 2
    for (let start = 0; start < SIZE; start += width) {
      for (let k = 0; k < half; k++) {
        const a = start + k, b = a + half, angle = k * step
        const real = re[b] * cos[angle] - im[b] * sin[angle]
        const imag = re[b] * sin[angle] + im[b] * cos[angle]
        re[b] = re[a] - real; im[b] = im[a] - imag
        re[a] += real; im[a] += imag
      }
    }
  }
}

const cache = new WeakMap()
export function suspensionProfile(audio, fromMs, toMs) {
  if (!audio || audio.sampleRate < 22050 || ![1, 2].includes(audio.numberOfChannels) || !(toMs > fromMs)) return null
  const key = `${fromMs}:${toMs}`
  let profiles = cache.get(audio)
  if (!profiles) { profiles = new Map(); cache.set(audio, profiles) }
  if (profiles.has(key)) return profiles.get(key)
  const profile = measure(audio, fromMs, toMs)
  if (profiles.size >= 64) profiles.delete(profiles.keys().next().value)
  profiles.set(key, profile)
  return profile
}

function measure(audio, fromMs, toMs) {
  const rate = audio.sampleRate, from = Math.round(fromMs * rate / 1000), to = Math.round(toMs * rate / 1000)
  const channels = Array.from({length: audio.numberOfChannels}, (_, ch) => audio.getChannelData(ch))
  const length = to - from
  if (from < 0 || length < SIZE * 2 || length > rate * 16 || channels.some(ch => to > ch.length)) return null
  const first = Math.ceil(MIN_HZ * SIZE / rate), last = Math.floor(MAX_HZ * SIZE / rate)
  const mags = Array.from({length: last + 2}, () => [])
  const re = new Float64Array(SIZE), im = new Float64Array(SIZE)
  let power = 0, peak = 0
  for (let j = 0; j < FRAMES; j++) {
    const start = from + Math.round(j * (length - SIZE) / (FRAMES - 1))
    im.fill(0)
    for (let i = 0; i < SIZE; i++) {
      const x = channels.length === 1 ? channels[0][start + i] : (channels[0][start + i] + channels[1][start + i]) / 2
      power += x * x
      re[reversed[i]] = x * window[i]
    }
    transform(re, im)
    for (let k = first - 1; k <= last + 1; k++) mags[k].push(Math.hypot(re[k], im[k]))
  }
  // Peak headroom must cover the whole passage, including unsampled attacks.
  for (const channel of channels) for (let i = from; i < to; i++) peak = Math.max(peak, Math.abs(channel[i]))
  const rms = Math.sqrt(power / (FRAMES * SIZE))
  if (!(rms > .004) || peak >= .8) return null
  const median = new Float64Array(last + 2), scores = new Float64Array(last + 2)
  for (let k = first - 1; k <= last + 1; k++) {
    const values = mags[k].sort((a,b) => a-b)
    const med = (values[FRAMES/2-1] + values[FRAMES/2]) / 2
    const mean = values.reduce((sum,x) => sum+x, 0) / FRAMES
    median[k] = med
    scores[k] = med * med / Math.max(mean, 1e-10)
  }
  const candidates = []
  for (let k = first; k <= last; k++) {
    if (scores[k] <= scores[k-1] || scores[k] <= scores[k+1] || median[k] < rms * SIZE * .008) continue
    const floor = Math.max(1e-10, (scores[Math.max(first-1,k-4)] + scores[Math.min(last+1,k+4)]) / 2)
    if (scores[k] < floor * 3) continue
    const a = Math.log(Math.max(1e-10, median[k-1])), b = Math.log(Math.max(1e-10,median[k])), c = Math.log(Math.max(1e-10,median[k+1]))
    const correction = Math.max(-.5, Math.min(.5, (a-c) / (2*(a-2*b+c)) || 0))
    candidates.push({hz: (k+correction)*rate/SIZE, score: scores[k]})
  }
  candidates.sort((a,b) => b.score-a.score)
  const root = candidates[0]
  if (!root || root.score < rms * SIZE * .012) return null
  const compatible = candidates.filter(p => p.score >= root.score * .10 &&
    (p === root || [.5,1.5,2,2.5,3,4,5].some(r => Math.abs(p.hz/root.hz-r) < .035))).slice(0,5)
  const energy = Math.sqrt(compatible.reduce((sum,p) => sum + p.score**2, 0)/2)
  const desired = Math.min(.43 * rms, (0.95 - peak) * energy / compatible.reduce((sum,p) => sum + p.score,0))
  if (desired < .003) return null
  return {partials: compatible.map(p => ({hz: p.hz, gain: p.score * desired / energy})), rms, peak}
}
