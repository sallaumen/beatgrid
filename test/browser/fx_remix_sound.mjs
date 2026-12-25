// What the remix effects (Dub, Jato, Varredura, Repete, Queda do grave, Eco reverso,
// Phaser, Tremolo, Horizonte) really sound like: each one is
// rendered OFFLINE (OfflineAudioContext: nothing reaches the speakers) through the real
// one_click_fx.js on the deck's real EQ chain, then measured. Exits non-zero on a failed
// measurement. No server: the modules are served to a blank page straight from assets/js/dj.
//
//   PLAYWRIGHT_MODULE=/path/to/playwright-core BEATGRID_SHOT_DIR=/path/for/pngs \
//     nice -n 19 node test/browser/fx_remix_sound.mjs
import assert from "node:assert/strict"
import {readFile} from "node:fs/promises"
import {createRequire} from "node:module"
import {fileURLToPath} from "node:url"

const require = createRequire(import.meta.url)
const engines = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const sources = fileURLToPath(new URL("../../assets/js/dj/", import.meta.url))
const shots = process.env.BEATGRID_SHOT_DIR

// Runs in the page. 120 BPM, one beat = 0.5 s; every effect starts 1 s into the render.
async function lab() {
  const {createOneClickFx, findSpot, sizeSpot} = await import("/dj/one_click_fx.js")
  const {prepareHarmonic} = await import("/dj/fx_harmonic.js")
  const {applyFilter, createEq} = await import("/dj/deck_mix.js")
  const SR = 44_100, BASE_MS = 10_000, START_S = 1

  function seeded(seed) {
    let state = seed >>> 0
    return () => {
      state = (state + 0x6d2b79f5) >>> 0
      let t = Math.imul(state ^ (state >>> 15), 1 | state)
      t ^= t + Math.imul(t ^ (t >>> 7), 61 | t)
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296 * 2 - 1
    }
  }
  const signals = {
    // Steady white noise: any change in level or colour is the effect's.
    noise: n => { const r = seeded(7); return Float32Array.from({length: n}, () => 0.25 * r()) },
    // Never the same twice (noise under a slow swell plus a rising tone): only a loop makes it periodic.
    restless: (n, sampleRate) => {
      const r = seeded(11)
      return Float32Array.from({length: n}, (_, i) => {
        const t = i / sampleRate
        return 0.15 * r() * (0.6 + 0.4 * Math.sin(2 * Math.PI * 1.7 * t)) + 0.15 * Math.sin(2 * Math.PI * (200 + 90 * t) * t)
      })
    },
    // A hot, mastered band at 120 BPM. Leave 3 dB of sample headroom on the record itself.
    band: (n, sampleRate) => {
      const noise = seeded(9), tau = 2 * Math.PI
      let peak = 0
      const pcm = Float32Array.from({length: n}, (_, i) => {
        const t = i / sampleRate, beat = t % 0.5
        const kick = 0.4 * Math.exp(-beat / 0.09) * Math.sin(tau * (51 * beat + 3 * (1 - Math.exp(-beat / 0.026))))
        const bass = 0.25 * Math.sin(tau * 55 * t) * Math.exp(-(t % 0.25) / 0.19)
        const chord = 0.1 * (Math.sin(tau * 196 * t) + Math.sin(tau * 247 * t) + Math.sin(tau * 294 * t))
        const sample = Math.tanh(3 * (kick + bass + chord + 0.08 * noise() * Math.exp(-(t % 0.125) / 0.025)))
        peak = Math.max(peak, Math.abs(sample))
        return sample
      })
      const gain = 10 ** (-3 / 20) / peak
      return pcm.map(sample => sample * gain)
    },
    afterDub: n => {
      const pcm = signals.stroke(n)
      for (let i = Math.round(4.25 * SR); i < Math.round(4.40 * SR); i++) pcm[i] = 0.95 * Math.sin(2 * Math.PI * 1_000 * i / SR)
      return pcm
    },
    pulseTone: (n, sampleRate) => Float32Array.from({length: n}, (_, i) => 0.3 * Math.sin(2 * Math.PI * 90 * i / sampleRate)),
    radioTone: (n, sampleRate) => Float32Array.from({length: n}, (_, i) => 0.2 * Math.sin(2 * Math.PI * 1200 * i / sampleRate)),
    hotMid: (n, sampleRate) => Float32Array.from({length: n}, (_, i) => 0.9 * Math.sin(2 * Math.PI * 1200 * i / sampleRate)),
    impulse: n => { const x = new Float32Array(n); x[Math.round(3 * SR)] = 0.2; return x },
    impulseEarly: n => { const x = new Float32Array(n); x[Math.round(1.2 * SR)] = 0.2; return x },
    // The band plays on quietly and a voice comes in 2 s into the render: a sung vowel (220 Hz
    // and its harmonics, with vibrato) that opens over 30 ms and holds.
    verse: (n, sampleRate) => {
      const r = seeded(13), tau = 2 * Math.PI
      return Float32Array.from({length: n}, (_, i) => {
        const t = i / sampleRate, sung = t - 2, vibrato = 0.004 * Math.sin(tau * 5.5 * t)
        let voice = 0
        if (sung >= 0) for (let h = 1; h <= 8; h++) voice += Math.sin(tau * 220 * h * (t + vibrato)) / h
        return 0.02 * r() + 0.05 * Math.sin(tau * 55 * t) + (sung >= 0 ? 0.12 * Math.min(1, sung / 0.03) * voice : 0)
      })
    },
    // A sung phrase: four 40 ms syllables (800 Hz to 1.5 kHz, inside the echo's band) a quarter second apart from 1.1 s, the
    // voice stopping at 2 s, then the band alone strikes once (2 kHz) at 2.15 s, inside the rest.
    phrase: (n, sampleRate) => Float32Array.from({length: n}, (_, i) => {
      const t = i / sampleRate
      let x = 0
      for (const [atS, hz] of [[1.1, 800], [1.35, 1000], [1.6, 1250], [1.85, 1500], [2.15, 2000]]) {
        const u = t - atS
        if (u >= 0 && u < 0.04) x += 0.2 * Math.sin(Math.PI * u / 0.04) ** 2 * Math.sin(2 * Math.PI * hz * u)
      }
      return x
    }),
    // One 30 ms stroke at 1 kHz, 100 ms into the block, then silence: every later sound is a repeat.
    stroke: n => Float32Array.from({length: n}, (_, i) => {
      const t = i / SR - (START_S + 0.1)
      return t >= 0 && t < 0.03 ? 0.2 * Math.sin(Math.PI * t / 0.03) ** 2 * Math.sin(2 * Math.PI * 1000 * t) : 0
    }),
  }

  // kind = null renders the record alone (the reference). cancelAtS: fx.reset() there, mid-sound.
  async function render({kind = null, signal, seconds, fire = {}, cancelAtS = null, cancelByHand = false, rearm = null, sampleRate = SR, bpm = 120, moves = [], baseMs = BASE_MS, filter = 0, loop = null}) {
    const ctx = new OfflineAudioContext(1, Math.round(seconds * sampleRate), sampleRate)
    const eq = createEq(ctx)
    if (filter) applyFilter(eq, filter, 0, false)
    const input = ctx.createGain(), dry = ctx.createGain(), analyser = ctx.createGain()
    input.connect(eq.hpf)
    eq.toneTreble.connect(dry)
    const remixOutput = ctx.createGain()
    dry.connect(remixOutput)
    remixOutput.connect(analyser)
    analyser.connect(ctx.destination)
    const deck = {id: "a", loadToken: 1, bpm, loop, durationMs: 600_000, playbackRate: 1, controls: {filter}, trackId: null,
      ...eq, input, dry, remixOutput, analyser, audible: () => true, positionMs: () => baseMs + ctx.currentTime * 1000}
    const buffer = ctx.createBuffer(1, Math.round(seconds * sampleRate), sampleRate)
    buffer.getChannelData(0).set(signals[signal](buffer.length, sampleRate))
    const source = ctx.createBufferSource()
    source.buffer = buffer
    source.connect(input)
    source.start()
    const events = []
    let fx = null, failure = null
    // The decoded record as the engine reads it: its sample k is the record's k-th, and the render starts baseMs in.
    const lead = Math.round(baseMs / 1000 * sampleRate), pcm = new Float32Array(lead + buffer.length)
    pcm.set(buffer.getChannelData(0), lead)
    const audio = {sampleRate, numberOfChannels: 1, getChannelData: () => pcm}
    const record = () => ({pcm, sampleRate, ...(["acento", "calor", "suspensao", "foco", "oitava"].includes(kind) ? {audio} : {})})
    if (["foco","oitava"].includes(kind)) {
      const prep = prepareHarmonic(audio,fire.move.fromMs,fire.move.landMs,kind)
      for (let i=0;i<200 && prep?.status==="pending";i++) await new Promise(r=>setTimeout(r,20))
      if (prep?.status!=="ready") throw new Error(kind+" worker did not prepare the tonal layer")
    }
    if (kind || moves.length) {
      fx = createOneClickFx(ctx, deck, (name, payload) => events.push(payload), () => ({db: 0, peaks: []}), undefined, undefined, record)
      // 200 ms before the block the DJ (or Auto) fires; the render waits for the real arm timer to land.
      const armAt = (kind, time, context) => ctx.suspend(time - 0.2).then(async () => {
        try {
          const reports = events.length
          const answer = fx.fire(kind, context)
          if (!answer.ok) throw new Error(`${kind} refused: ${answer.reason}`)
          for (let i = 0; i < 300 && !events.slice(reports).some(e => e.kind === kind && e.state === "on"); i++) await new Promise(r => setTimeout(r, 10))
          const landed = events.slice(reports).find(e => e.kind === kind && e.state === "on")
          if (!landed) throw new Error(`${kind} never landed: ${JSON.stringify(events.at(-1))}`)
          if (moves.length && Math.abs(landed.startMs - context.move.fromMs) > 1) throw new Error(`${kind} missed its planned start`)
        } catch (error) {
          failure = error
        }
        ctx.resume()
      })
      if (kind) armAt(kind, START_S, fire)
      if (rearm) armAt(kind, rearm.atS, rearm.fire)
      for (const move of moves) armAt(move.kind, (move.fromMs - baseMs) / 1000,
        {move, lush: move.lush, lyrics: move.line ? [move.line] : []})
      if (cancelAtS != null) ctx.suspend(cancelAtS).then(() => {
        if (cancelByHand) fx.fire(kind)
        else fx.reset()
        ctx.resume()
      })
    }
    const out = (await ctx.startRendering()).getChannelData(0)
    if (failure) throw failure
    const bus = fx?.rack()?.[kind === "eco" ? "echo" : kind]
    const end = {dry: dry.gain.value, lpfHz: eq.lpf.frequency.value, q: eq.lpf.Q.value,
      send: bus?.send?.gain.value ?? null, feedback: bus?.feedback?.gain.value ?? null, ret: bus?.ret?.gain.value ?? null}
    fx?.destroy()
    if (kind === "subida") {
      fx.reset() // the engine pauses its decks after it removes the effects
      fx.destroy()
    }
    const on = events.find(e => e.state === "on")
    return {out, end, on: on && {startMs: on.startMs - BASE_MS, endMs: on.endMs - BASE_MS, plan: on.plan}}
  }

  const at = s => Math.round(s * SR)
  const rms = (x, fromS, toS) => {
    let sum = 0
    for (let i = at(fromS); i < at(toS); i++) sum += x[i] * x[i]
    return Math.sqrt(sum / (at(toS) - at(fromS)))
  }
  const db = ratio => 20 * Math.log10(Math.max(ratio, 1e-9))
  const round = (value, digits = 2) => Math.round(value * 10 ** digits) / 10 ** digits
  // How far `a` from aS is from `b` from bS over lengthS, in dB under b's own level.
  const sampleDifference = (a, aFrame, b, bFrame, frames) => {
    let diff = 0, ref = 0
    for (let i = 0; i < frames; i++) {
      const d = a[aFrame + i] - b[bFrame + i]
      diff += d * d
      ref += b[bFrame + i] ** 2
    }
    return db(Math.sqrt(diff / ref))
  }

  const apart = (a, aS, b, bS, lengthS) => sampleDifference(a, at(aS), b, at(bS), at(lengthS))

  // Magnitude spectrum of `size` samples centred on centreS (radix-2 FFT, rectangular for the complete impulse response).
  function spectrum(x, centreS, size, hann = true) {
    const re = new Float64Array(size), im = new Float64Array(size), from = at(centreS) - size / 2
    for (let i = 0; i < size; i++) re[i] = (x[from + i] ?? 0) * (hann ? 0.5 - 0.5 * Math.cos(2 * Math.PI * i / size) : 1)
    for (let i = 1, j = 0; i < size; i++) {
      let bit = size >> 1
      for (; j & bit; bit >>= 1) j ^= bit
      j ^= bit
      if (i < j) { [re[i], re[j]] = [re[j], re[i]] }
    }
    for (let len = 2; len <= size; len <<= 1) {
      const angle = -2 * Math.PI / len
      for (let i = 0; i < size; i += len) {
        for (let k = 0; k < len / 2; k++) {
          const cos = Math.cos(angle * k), sin = Math.sin(angle * k), a = i + k, b = a + len / 2
          const tr = re[b] * cos - im[b] * sin, ti = re[b] * sin + im[b] * cos
          re[b] = re[a] - tr; im[b] = im[a] - ti
          re[a] += tr; im[a] += ti
        }
      }
    }
    return Float64Array.from({length: size / 2}, (_, k) => Math.hypot(re[k], im[k]))
  }
  const hz = (bin, size) => bin * SR / size
  function centroid(x, centreS) {
    const mag = spectrum(x, centreS, 4096)
    let weighted = 0, total = 0
    mag.forEach((m, k) => { weighted += hz(k, 4096) * m * m; total += m * m })
    return weighted / total
  }
  const bandDb = (mag, size, lowHz, highHz) => {
    let sum = 0, bins = 0
    for (let k = Math.ceil(lowHz * size / SR); hz(k, size) <= highHz; k++, bins++) sum += mag[k] ** 2
    return 10 * Math.log10(sum / bins)
  }
  // The delay moves by several samples across 40 ms. Find the return in short
  // windows by comparing its wet signal with the known dry recording, then measure
  // the comb correlation at that same lag on both the output and the dry control.
  function combLag(out, dry, centreS) {
    const start = at(centreS - 0.02), end = start + at(0.04), size = at(0.005)
    let lagSum = 0, outSum = 0, drySum = 0, outPower = 0, dryPower = 0
    for (let from = start; from < end; from += size) {
      const until = Math.min(end, from + size)
      let best = -Infinity, lag = 0
      for (let candidate = at(0.0005); candidate <= at(0.008); candidate++) {
        let correlation = 0
        for (let i = from; i < until; i++) correlation += (out[i] - dry[i]) * dry[i - candidate]
        if (correlation > best) { best = correlation; lag = candidate }
      }
      lagSum += lag * (until - from)
      for (let i = from; i < until; i++) {
        outSum += out[i] * out[i - lag]
        drySum += dry[i] * dry[i - lag]
        outPower += out[i] ** 2
        dryPower += dry[i] ** 2
      }
    }
    return {ms: lagSum / (end - start) / SR * 1000, r: outSum / outPower, dryR: drySum / dryPower}
  }

  // The feedback shifts the notches away from exact half multiples of the inverse delay.
  // Measure the impulse response around each predicted tooth, with disjoint search bands.
  // Each level is still averaged over 24 Hz and compared with the identical dry input.
  function combContrast(wet, dry, delayMs) {
    const size = 8192, centre = 3 + size / 2 / SR, spacing = 1000 / delayMs
    const response = spectrum(wet, centre, size, false), reference = spectrum(dry, centre, size, false)
    function level(multiple, choose) {
      const low = spacing * (multiple - 0.25), high = spacing * (multiple + 0.25), levels = []
      for (let k = Math.ceil(low * size / SR); hz(k, size) <= high; k++) {
        const f = hz(k, size)
        levels.push(bandDb(response, size, f - 12, f + 12) - bandDb(reference, size, f - 12, f + 12))
      }
      return choose(...levels)
    }
    const pairs = [3, 4, 5, 6].map(n => level(n, Math.max) - level(n - 0.5, Math.min))
    return pairs.reduce((a, b) => a + b) / pairs.length
  }

  // One panel per effect: the level (reference grey, effect ink) over its spectrogram to 8 kHz.
  function draw(name, ref, out, marks, seconds) {
    const canvas = document.createElement("canvas")
    canvas.id = `shot-${name}`
    canvas.width = 1280
    canvas.height = 800
    document.body.append(canvas)
    const g = canvas.getContext("2d"), pad = 50, width = canvas.width - 2 * pad
    const x = s => pad + s / seconds * width
    g.fillStyle = "#101010"; g.fillRect(0, 0, canvas.width, canvas.height)
    g.font = "14px ui-monospace, Menlo, monospace"
    g.fillStyle = "#e8e8e8"; g.fillText(name, pad, 24)
    const env = (signal, colour) => {
      g.strokeStyle = colour; g.beginPath()
      for (let px = 0; px < width; px++) {
        const s = px / width * seconds, level = rms(signal, s, Math.min(seconds, s + 0.004))
        const y = 330 - Math.max(0, 60 + db(level)) / 60 * 280 // -60 dBFS .. 0 dBFS
        px ? g.lineTo(pad + px, y) : g.moveTo(pad + px, y)
      }
      g.stroke()
    }
    env(ref, "#6a6a6a")
    env(out, "#f2b84b")
    g.fillStyle = "#9a9a9a"; g.fillText("nível, dBFS (-60..0): cinza = disco, âmbar = com o efeito", pad, 348)
    const size = 2048, bins = Math.floor(8000 * size / SR), top = 370, height = 380
    for (let px = 0; px < width; px += 2) {
      const mag = spectrum(out, px / width * seconds, size)
      for (let row = 0; row < height; row += 2) {
        const level = db(mag[Math.floor((1 - row / height) * bins)] / (size / 4))
        const light = Math.max(0, Math.min(255, (level + 80) / 60 * 255))
        g.fillStyle = `rgb(${light},${light * 0.8},${light * 0.35})`
        g.fillRect(pad + px, top + row, 2, 2)
      }
    }
    g.fillStyle = "#9a9a9a"; g.fillText("espectrograma 0-8 kHz (com o efeito)", pad, top + height + 20)
    for (const [s, label] of marks) {
      g.strokeStyle = "#5fb3d9"; g.beginPath(); g.moveTo(x(s), 40); g.lineTo(x(s), top + height); g.stroke()
      g.fillStyle = "#5fb3d9"; g.fillText(label, x(s) + 4, 54)
    }
    for (let s = 0; s <= seconds; s += 0.5) { g.fillStyle = "#9a9a9a"; g.fillText(s.toFixed(1), x(s) - 10, top + height + 40) }
  }

  const block = (beats, bpm = 120, startS = START_S) => ({move: {id: "evidence", fromMs: BASE_MS + startS * 1000, landMs: BASE_MS + startS * 1000 + beats * 60_000 / bpm, label: null}})
  const report = {}

  // Oitava adds a coherent octave, leaving the original pitch and timing alone.
  signals.octaveBand=(n,rate)=>Float32Array.from({length:n},(_,i)=>{
    const t=i/rate
    return .18*Math.sin(2*Math.PI*440*t)+.06*Math.sin(2*Math.PI*73*t)
  })
  {
    const base={signal:"octaveBand",seconds:6.2}
    const ref=(await render(base)).out
    const {out}=await render({...base,kind:"oitava",fire:block(8)})
    const cancelled=(await render({...base,kind:"oitava",fire:block(8),cancelAtS:2.5})).out
    const delta=out.map((x,i)=>x-ref[i])
    const spec=spectrum(delta,3.1,4096)
    report.oitava={residual:rms(delta,2.3,3.7),octaveDb:bandDb(spec,4096,860,900),fundamentalDb:bandDb(spec,4096,420,460),
      bassDb:bandDb(spec,4096,50,160),before:apart(out,.1,ref,.1,.5),after:apart(out,5.1,ref,5.1,.5),
      cancel:apart(cancelled,2.7,ref,2.7,.5),peak:out.reduce((p,v)=>Math.max(p,Math.abs(v)),0)}
  }

  // Foco follows the original melody, so its return has no lag or bass replacement.
  signals.focusBand = (n,rate)=>Float32Array.from({length:n},(_,i)=>{
    const t=i/rate
    return .19*Math.sin(2*Math.PI*440*t)+.06*Math.sin(2*Math.PI*880*t)+
      .08*Math.sin(2*Math.PI*70*t)*Math.exp(-(t%.5)/.05)
  })
  {
    const base={signal:"focusBand",seconds:6.2}
    const ref=(await render(base)).out
    const {out}=await render({...base,kind:"foco",fire:block(8)})
    const cancelled=(await render({...base,kind:"foco",fire:block(8),cancelAtS:2.5})).out
    const delta=out.map((x,i)=>x-ref[i])
    const spec=spectrum(delta,3.1,4096)
    report.foco={residual:rms(delta,2.3,3.7),pitchDb:bandDb(spec,4096,425,455),bassDb:bandDb(spec,4096,50,100),
      before:apart(out,.1,ref,.1,.5),after:apart(out,5.1,ref,5.1,.5),
      cancel:apart(cancelled,2.7,ref,2.7,.5),peak:out.reduce((p,v)=>Math.max(p,Math.abs(v)),0)}
  }

  // Suspensão holds a measured tonal family, not a delayed phrase; the
  // source's drums remain sample-identical and cancellation leaves no halo.
  signals.haloBand = (n, rate) => Float32Array.from({length: n}, (_, i) => {
    const t = i / rate, tau = 2 * Math.PI
    return .21 * Math.sin(tau * 440 * t) + .08 * Math.sin(tau * 880 * t) +
      .08 * Math.sin(tau * 73 * t) * Math.exp(-(t % .5) / .05)
  })
  {
    const base = {signal: "haloBand", seconds: 6.2}
    const ref = (await render(base)).out
    const {out, on} = await render({...base, kind: "suspensao", fire: block(8)})
    const cancelled = (await render({...base, kind: "suspensao", fire: block(8), cancelAtS: 2.5})).out
    const delta = out.map((x, i) => x - ref[i])
    const spec = spectrum(delta, 3.1, 4096)
    report.suspensao = {partials: on.plan.partials, residual: rms(delta,2.3,3.7),
      pitchDb: bandDb(spec,4096,425,455), bassDb: bandDb(spec,4096,50,100),
      before: apart(out,.1,ref,.1,.5), after: apart(out,5.1,ref,5.1,.5),
      cancel: apart(cancelled,2.7,ref,2.7,.5), peak: out.reduce((p,v)=>Math.max(p,Math.abs(v)),0)}
  }

  // Calor adds controlled harmonics, not a second copy of the record.
  signals.warmBand = (n, rate) => Float32Array.from({length: n}, (_, i) => {
    const t = i / rate, tau = 2 * Math.PI
    return .08 * Math.sin(tau * 60 * t) + .34 * Math.exp(-(t % .5) / .035) * Math.sin(tau * 880 * t)
  })
  {
    const base = {signal: "warmBand", seconds: 5.8}
    const ref = (await render(base)).out
    const {out, on} = await render({...base, kind: "calor", fire: block(8)})
    const cancelled = (await render({...base, kind: "calor", fire: block(8), cancelAtS: 2})).out
    const residual = out.map((x, i) => x - ref[i])
    const spec = spectrum(residual, 3.04, 4096)
    report.calor = {drive: on.plan.drive, returnGain: on.plan.returnGain,
      harmonic: bandDb(spec, 4096, 2580, 2700),
      residual: rms(residual, 2.5, 3.5),
      before: apart(out,.1,ref,.1,.5), after: apart(out,5.1,ref,5.1,.5),
      cancel: apart(cancelled,2.1,ref,2.1,.5), peak: out.reduce((p,v)=>Math.max(p,Math.abs(v)),0)}
  }

  // Acento lifts the existing notes: no source copy, no signal between the attacks.
  signals.accentBand = (n, rate) => Float32Array.from({length: n}, (_, i) => {
    const t = i / rate, bass = .08 * Math.sin(2 * Math.PI * 70 * t)
    let x = bass
    for (const attack of [1.5, 2.5]) {
      const d = t - attack
      if (d >= 0 && d < .12) x += .25 * Math.sin(2 * Math.PI * 600 * d) * Math.exp(-d / .04)
    }
    return x
  })
  {
    const base = {signal: "accentBand", seconds: 3.7}
    const ref = (await render(base)).out
    const {out, on} = await render({...base, kind: "acento", fire: {move: {id: "accent", fromMs: BASE_MS + 1000, landMs: BASE_MS + 3000}}})
    const cancelled = (await render({...base, kind: "acento", fire: {move: {id: "accent", fromMs: BASE_MS + 1000, landMs: BASE_MS + 3000}}, cancelAtS: 1.7})).out
    report.acento = {attacks: on.plan.accents.map(a => a.attackMs - BASE_MS),
      lift: [1.5, 2.5].map(t => db(rms(out,t,t+.06)/rms(ref,t,t+.06))),
      between: apart(out,1.7,ref,1.7,.5), after: apart(out,3.01,ref,3.01,.5),
      cancel: apart(cancelled,2.45,ref,2.45,.3), peak: out.reduce((p,v)=>Math.max(p,Math.abs(v)),0)}
  }


  // A real stereo rack. The mid, including the zabumba, must be identical;
  // the side above the bass expands and returns to the original samples.
  async function renderHorizon(widen = false, cancel = false, intersample = false) {
    const ctx = new OfflineAudioContext(2, 6 * SR, SR)
    const dry = ctx.createGain(), remixOutput = ctx.createGain(), analyser = ctx.createGain()
    const buffer = ctx.createBuffer(2, 6 * SR, SR)
    for (let i = 0; i < buffer.length; i++) {
      if (intersample) {
        // Eight samples per cycle, crests halfway between adjacent samples.
        const wave = Math.sin(Math.PI * i / 4 + Math.PI / 8)
        buffer.getChannelData(0)[i] = .85 * wave
        buffer.getChannelData(1)[i] = .45 * wave
        continue
      }
      const t = i / SR, mid = .24 * Math.sin(2 * Math.PI * 80 * t) + .10 * Math.sin(2 * Math.PI * 440 * t)
      const side = .08 * Math.sin(2 * Math.PI * 880 * t) + .025 * Math.sin(2 * Math.PI * 50 * t)
      buffer.getChannelData(0)[i] = mid + side
      buffer.getChannelData(1)[i] = mid - side
    }
    const source = ctx.createBufferSource()
    source.buffer = buffer
    source.connect(dry)
    dry.connect(remixOutput)
    remixOutput.connect(analyser)
    analyser.connect(ctx.destination)
    source.start()
    const deck = {id: "a", loadToken: 1, bpm: 120, durationMs: 6000, playbackRate: 1, controls: {filter: 0},
      dry, remixOutput, analyser, audible: () => true, positionMs: () => ctx.currentTime * 1000}
    let fx, failure
    if (widen) {
      fx = createOneClickFx(ctx, deck, () => {}, undefined, undefined, undefined, () => ({audio: buffer, sampleRate: SR}))
      ctx.suspend(.8).then(async () => {
        try {
          const answer = fx.fire("horizonte", {move: {id: "wide", fromMs: 1000, landMs: 5000}})
          if (!answer.ok) throw new Error("Horizonte refused: " + answer.reason)
          for (let i = 0; i < 300 && fx.state("horizonte") !== "on"; i++) await new Promise(r => setTimeout(r, 10))
          if (fx.state("horizonte") !== "on") throw new Error("Horizonte did not land")
        } catch (error) { failure = error }
        ctx.resume()
      })
      if (cancel) ctx.suspend(2.8).then(() => { fx.reset(); ctx.resume() })
    }
    const out = await ctx.startRendering()
    fx?.destroy()
    if (failure) throw failure
    return [out.getChannelData(0), out.getChannelData(1)]
  }
  {
    const dry = await renderHorizon(), wide = await renderHorizon(true), cancelled = await renderHorizon(true, true)
    const pair = (channels, sign) => channels[0].map((l, i) => (l + sign * channels[1][i]) / 2)
    const mid = pair(dry, 1), wideMid = pair(wide, 1), side = pair(dry, -1), wideSide = pair(wide, -1)
    const err = (a, b, from, to) => rms(a.map((v,i) => v-b[i]), from, to)
    const magnitude = (x, hz) => {
      let a = 0, b = 0
      for (let i = at(2.75); i < at(3.25); i++) { a += x[i] * Math.sin(2 * Math.PI * hz * i / SR); b += x[i] * Math.cos(2 * Math.PI * hz * i / SR) }
      return Math.hypot(a,b)
    }
    // A quarter-cycle pair reconstructs the amplitude at maximum width.
    const [hot] = await renderHorizon(true, false, true)
    report.horizonte = {
      reconstructedPeak: Math.hypot(hot[at(3)], hot[at(3) + 2]),
      midError: err(mid, wideMid, 1, 5), highDb: db(magnitude(wideSide,880)/magnitude(side,880)),
      lowDb: db(magnitude(wideSide,50)/magnitude(side,50)), endError: err(dry[0],wide[0],5.01,5.9),
      cancelError: err(dry[0],cancelled[0],3.0,4.9), peak: Math.max(...wide.map(x => x.reduce((p,v) => Math.max(p,Math.abs(v)),0)))
    }
  }


  // REPETE from a hand's two-beat block: the first 250 ms is caught and plays three more times with the dry shut.
  {
    const base = {signal: "restless", seconds: 2.6}
    const ref = (await render(base)).out
    const {out, end, on} = await render({...base, kind: "repete", fire: block(2)})
    const laps = [1, 2, 3].map(lap => ({
      vsCaughtSliceDb: round(apart(out, START_S + lap * 0.25 + 0.006, ref, START_S + 0.006, 0.238)),
      vsRecordThereDb: round(apart(out, START_S + lap * 0.25 + 0.006, ref, START_S + lap * 0.25 + 0.006, 0.238)),
    }))
    const cancelled = await render({...base, kind: "repete", fire: block(2), cancelAtS: START_S + 0.6})
    report.repete = {sliceMs: on.plan.sliceMs, laps, whileCatchingDb: round(apart(out, 1.006, ref, 1.006, 0.238)),
      periodDb: round(apart(out, 1.756, out, 1.506, 0.238)), afterDb: round(apart(out, 2.01, ref, 2.01, 0.5)), end,
      cancelAfter50msDb: round(apart(cancelled.out, 1.65, ref, 1.65, 0.5)), cancelEnd: cancelled.end}
    // At 123 BPM/48 kHz a half-beat is 11707.317... samples. Cancel one capture,
    // rearm on fresh audio and compare each new lap against the original sample grid.
    const sampleRate = 48_000, bpm = 123, freshAt = 2.5, margin = Math.round(0.006 * sampleRate)
    const alternate = {signal: "restless", seconds: 4.1, bpm, sampleRate}
    const original = (await render(alternate)).out
    const fresh = (await render({...alternate, kind: "repete", fire: block(2, bpm), cancelAtS: 1.55,
      rearm: {atS: freshAt, fire: block(2, bpm, freshAt)}})).out
    const sliceFrames = 30 * sampleRate / bpm, firstFrame = Math.round(freshAt * sampleRate)
    report.repete.fractionalLapsDb = [1, 2, 3].map(lap => round(sampleDifference(fresh,
      firstFrame + Math.round(lap * sliceFrames) + margin, original, firstFrame + margin, Math.floor(sliceFrames) - 2 * margin)))
    const after = firstFrame + Math.ceil(4 * sliceFrames) + margin
    report.repete.fractionalAfterDb = round(sampleDifference(fresh, after, original, after, sampleRate / 4))
    // What Auto plays: one bar (four beats), a beat four times or two beats twice. Count the
    // plays (how many slices in a row are the caught one; the record never repeats itself) and
    // find where each one really starts (the lag, within 5 ms, that matches the catch best).
    report.repete.bar = []
    for (const sliceBeats of [1, 2]) {
      const auto = {signal: "restless", seconds: 4.6}, sliceS = sliceBeats * 0.5, slice = at(sliceS), margin = at(0.006)
      const record = (await render(auto)).out
      const fire = block(4)
      fire.move.sliceBeats = sliceBeats
      const played = await render({...auto, kind: "repete", fire})
      const same = k => sampleDifference(played.out, at(START_S) + k * slice + margin, record, at(START_S) + margin, slice - 2 * margin)
      let plays = 0
      while (plays < 8 && same(plays) < -40) plays++
      const startsMs = []
      for (let lap = 1; lap < plays; lap++) {
        let best = Infinity, lag = 0
        for (let d = -at(0.005); d <= at(0.005); d++) {
          const error = sampleDifference(played.out, at(START_S) + lap * slice + margin + d, record, at(START_S) + margin, at(0.05))
          if (error < best) { best = error; lag = d }
        }
        startsMs.push(round((lap * slice + lag) / SR * 1000, 3))
      }
      report.repete.bar.push({sliceBeats, sliceMs: played.on.plan.sliceMs, plannedPlays: played.on.plan.plays, plays, lapStartsMs: startsMs,
        lapsDb: Array.from({length: Math.max(0, plays - 1)}, (_, k) => round(same(k + 1))), nextSliceDb: round(same(plays)),
        afterDb: round(apart(played.out, 3.01, record, 3.01, 0.5)), end: played.end})
    }
    draw("repete", ref, out, [[1, "pega"], [1.25, "repete"], [2, "fim"]], base.seconds)
  }

  // VARREDURA: eight beats, two cycles of 2 s; the low-pass is closed at 2 s and 4 s, at 7 kHz at 3 s.
  {
    const base = {signal: "noise", seconds: 5.8}
    const ref = (await render(base)).out
    const {out, end} = await render({...base, kind: "varredura", fire: block(8)})
    const centroids = Object.fromEntries([0.5, 1.5, 2, 2.5, 3, 3.5, 4, 4.5, 5.4].map(s => [s, Math.round(centroid(out, s))]))
    const closed = spectrum(out, 2, 4096), plain = spectrum(ref, 2, 4096)
    const cancelled = await render({...base, kind: "varredura", fire: block(8), cancelAtS: 2})
    report.varredura = {centroidHz: centroids, refCentroidHz: Math.round(centroid(ref, 2)), refAfterHz: Math.round(centroid(ref, 5.4)),
      // The resonance: the band around the 380 Hz cutoff against the same band of the record.
      resonanceDb: round(bandDb(closed, 4096, 330, 430) - bandDb(plain, 4096, 330, 430)),
      passbandDb: round(bandDb(closed, 4096, 60, 160) - bandDb(plain, 4096, 60, 160)),
      levelClosedDb: round(db(rms(out, 1.9, 2.1) / rms(ref, 1.9, 2.1))), afterDb: round(apart(out, 5.1, ref, 5.1, 0.5)), end,
      cancelClosedCentroidHz: {2.3: Math.round(centroid(cancelled.out, 2.3))}, cancelAfter300msDb: round(apart(cancelled.out, 2.3, ref, 2.3, 0.5)),
      cancelEnd: cancelled.end}
    draw("varredura", ref, out, [[1, "início"], [2, "fechado"], [3, "7 kHz"], [4, "fechado"], [5, "fim"]], base.seconds)
  }

  // JATO: eight beats; the comb's delay climbs from its base to base + depth at the middle of the block and comes back.
  {
    const base = {signal: "noise", seconds: 5.8}
    const ref = (await render(base)).out
    const {out, end, on} = await render({...base, kind: "jato", fire: block(8)})
    const sweep = [0.1, 0.25, 0.4, 0.5, 0.6, 0.75, 0.9].map(part => {
      const wantMs = on.plan.baseMs + on.plan.depthMs * (1 - Math.abs(2 * part - 1)), got = combLag(out, ref, START_S + 4 * part)
      return {part, wantMs, gotMs: got.ms, r: got.r, dryR: got.dryR}
    })
    const impulse = {signal: "impulse", seconds: base.seconds}
    const dryImpulse = (await render(impulse)).out
    const wetImpulse = (await render({...impulse, kind: "jato", fire: block(8)})).out
    const apex = sweep.find(point => point.part === 0.5)
    const cancelled = await render({...base, kind: "jato", fire: block(8), cancelAtS: 2.5})
    // A short delay added back in full can cancel the zabumba at the top of the sweep.
    const pulse = {signal: "pulseTone", seconds: base.seconds}
    const dryPulse = (await render(pulse)).out
    const wetPulse = (await render({...pulse, kind: "jato", fire: block(8)})).out
    const pulseDb = sweep.map(({part}) => {
      const t = START_S + 4 * part
      return round(db(rms(wetPulse, t - 0.1, t + 0.1) / rms(dryPulse, t - 0.1, t + 0.1)))
    })
    report.jato = {sweep, pulseDb, combDepthDb: round(combContrast(wetImpulse, dryImpulse, apex.gotMs)),
      loudnessDb: round(db(rms(out, 2, 4) / rms(ref, 2, 4))), peakOut: round(out.slice(at(1), at(5)).reduce((m, v) => Math.max(m, Math.abs(v)), 0), 3),
      peakRef: round(ref.slice(at(1), at(5)).reduce((m, v) => Math.max(m, Math.abs(v)), 0), 3),
      afterDb: round(apart(out, 5.1, ref, 5.1, 0.5)), end, cancelAfter200msDb: round(apart(cancelled.out, 2.7, ref, 2.7, 0.5))}
    draw("jato", ref, out, [[1, on.plan.baseMs + " ms"], [3, on.plan.baseMs + on.plan.depthMs + " ms"], [5, on.plan.baseMs + " ms"]], base.seconds)
  }

  // Rádio adds its AM band while the low skin of the zabumba keeps its weight.
  {
    const base = {signal: "band", seconds: 4}
    const dry = (await render(base)).out
    const {out} = await render({...base, kind: "radio", fire: {move: {id: "radio", fromMs: BASE_MS + 1000, landMs: BASE_MS + 3000}}})
    const size = 8192, ref = spectrum(dry, 2, size), mix = spectrum(out, 2, size)
    report.radioBassDb = bandDb(mix, size, 40, 120) - bandDb(ref, size, 40, 120)
    report.radioMidDb = bandDb(mix, size, 750, 2000) - bandDb(ref, size, 750, 2000)
    // On a constant tone the early and late coloration should grow from and
    // dissolve to dry, rather than reaching most of its level on the first stroke.
    const tone = {...base, signal: "radioTone"}
    const dryTone = (await render(tone)).out
    const wetTone = (await render({...tone, kind: "radio", fire: {move: {id: "edges", fromMs: BASE_MS + 1000, landMs: BASE_MS + 3000}}})).out
    const delta = wetTone.map((sample, i) => sample - dryTone[i])
    const middle = rms(delta, 1.8, 2.2)
    report.radioEdges = [db(rms(delta, 1.025, 1.1) / middle), db(rms(delta, 2.9, 2.975) / middle)]
    // A mastered mid-band passage can sum over full scale when the AM send opens.
    const hot = await render({...base, signal: "hotMid", kind: "radio", fire: {move: {id: "radio", fromMs: BASE_MS + 1000, landMs: BASE_MS + 3000}}})
    report.radioHotPeak = hot.out.reduce((peak, sample) => Math.max(peak, Math.abs(sample)), 0)
  }

  // The first two beats last 500 ms each, the next two last 600. The same stroke
  // must arrive at 2.115 s and 3.315 s, even though the deck still advertises 120 BPM.
  report.trackedReturns = {}
  for (const kind of ["eco", "pingpong"]) {
    const beatTimes = [0, 500, 1000, 1500, 2000, 2600, 3200, 3800, 4400, 5000].map(ms => BASE_MS + ms)
    const lyrics = [{ms: BASE_MS + 1000, voice_end_ms: BASE_MS + 2000, gap_ms: 2500, label: "x"}]
    const {out} = await render({kind, signal: "stroke", seconds: 4, fire: {lyrics, beatTimes}})
    report.trackedReturns[kind] = [2.1, 3.3].map(at => db(rms(out, at, at + 0.03)))
  }

  // The return opens only after the recorded word and closes before the pickup.
  // A dry subtraction catches a forgotten wet bus as well as a late timer.
  // A verse room carries the dry performance across several lines; the chorus starts dry again.
  const verseRoom = {kind: "salao", verse: true, id: "verso@0", fromMs: BASE_MS + 1000, landMs: BASE_MS + 1000, tailMs: BASE_MS + 9500}
  const verseSignal = {signal: "restless", seconds: 10.2}
  const verseDry = (await render(verseSignal)).out
  const verseMix = (await render({...verseSignal, moves: [verseRoom]})).out
  const verseWet = verseMix.map((v, i) => v - verseDry[i])
  report.verseRoom = [1.7, 3.7, 5.7, 7.7, 9.55].map(s => db(rms(verseWet, s, s + 0.45) / rms(verseDry, s, s + 0.45)))

  const versePeak = pcm => pcm.reduce((peak, sample) => Math.max(peak, Math.abs(sample)), 0)
  // A loud lead traverses the room's resonances. Calibrate against the actual
  // dry deck output, including its filters, before comparing whole-record peaks.
  signals.verseLead = (n, sr) => Float32Array.from({length: n}, (_, i) => {
    const t = i / sr
    return Math.min(1, t / 0.05) * Math.sin(2 * Math.PI * (420 * t + 75 * t * t))
  })
  const reference = await render({...verseSignal, signal: "verseLead"})
  const masterGain = 0.995 / versePeak(reference.out)
  signals.verseMaster = (n, sampleRate) => signals.verseLead(n, sampleRate).map(sample => sample * masterGain)
  const hotVerse = {...verseSignal, signal: "verseMaster"}
  const hotDry = (await render(hotVerse)).out
  const hotRoom = (await render({...hotVerse, moves: [verseRoom]})).out
  report.versePeak = {dry: versePeak(hotDry), mix: versePeak(hotRoom)}
  // The plain room opens more than twice as far, over the same master.
  const roomLine = {ms: BASE_MS + 500, voice_end_ms: BASE_MS + 1250, gap_ms: 3000, label: "Uma frase"}
  const plainRoom = {kind: "salao", id: "room", line: roomLine, fromMs: BASE_MS + 1000, landMs: BASE_MS + 1250,
    rest: {fromMs: BASE_MS + 1250, toMs: BASE_MS + 4250}}
  const hotAnswer = (await render({...hotVerse, seconds: 6, moves: [plainRoom]})).out
  report.roomPeak = {mix: versePeak(hotAnswer), afterDb: apart(hotAnswer, 4.255, hotDry, 4.255, 1.5)}

  report.autoRest = {}
  for (const kind of ["eco", "pingpong", "salao", "dub"]) {
    const line = {ms: BASE_MS + 900, voice_end_ms: BASE_MS + 1800, gap_ms: 2000, label: "verse"}
    const rest = {fromMs: BASE_MS + 1800, toMs: BASE_MS + 2360}
    const base = {signal: "restless", seconds: 3.3}
    const dry = (await render(base)).out
    const spot = findSpot(kind, {positionMs: BASE_MS, bpm: 120, lyrics: [line]})
    const {startMs} = sizeSpot(spot, {bpm: 120})
    const {out} = await render({...base, moves: [{kind, id: "voz@0", line, fromMs: startMs, landMs: line.voice_end_ms, rest}]})
    const residual = out.map((sample, i) => sample - dry[i])
    report.autoRest[kind] = [db(rms(residual, 1.15, 1.79)), db(rms(residual, 1.85, 2.22)), db(rms(residual, 2.37, 2.7))]
  }

  // The room rises gently out of the rest, even if the preceding words
  // already energized the convolver. It must return to the exact dry path.
  {
    const line = {ms: BASE_MS + 500, voice_end_ms: BASE_MS + 1250, gap_ms: 2000, label: "Uma frase"}
    const rest = {fromMs: BASE_MS + 1250, toMs: BASE_MS + 3250, nextVoiceMs: BASE_MS + 3250}
    const base = {signal: "restless", seconds: 4}
    const dry = (await render(base)).out
    const auto = await render({...base, moves: [{kind: "salao", id: "room", line, fromMs: BASE_MS + 1000, landMs: line.voice_end_ms, rest}]})
    const next = {ms: BASE_MS + 3250, voice_end_ms: BASE_MS + 3900, gap_ms: 0, label: "Outra frase"}
    const manual = await render({...base, kind: "salao", fire: {lyrics: [line, next]}})
    const delta = auto.out.map((x,i) => x - dry[i])
    const rel = (a,b) => db(rms(delta,a,b) / rms(dry,a,b))
    report.roomEdges = {first: rel(1.25,1.35), middle: rel(1.5,1.7), after: rel(3.28,3.6), tailMs: auto.on.plan.tailEndMs, sameDb: apart(manual.out, 1, auto.out, 1, 2.6)}
  }

  // A quiet handoff survives the first consonant without a fresh send.
  report.reentryBridge = {}
  for (const kind of ["eco", "pingpong"]) {
    const line = {ms: BASE_MS + 900, voice_end_ms: BASE_MS + 1800, gap_ms: 2000, label: "verse"}
    const rest = {fromMs: BASE_MS + 1800, toMs: BASE_MS + 2360, nextVoiceMs: BASE_MS + 2650}
    const base = {signal: "restless", seconds: 3.4}
    const dry = (await render(base)).out
    const spot = findSpot(kind, {positionMs: BASE_MS, bpm: 120, lyrics: [line]})
    const {startMs} = sizeSpot(spot, {bpm: 120})
    const {out, on} = await render({...base, moves: [{kind, id: "bridge", line, fromMs: startMs, landMs: line.voice_end_ms, rest}]})
    const residual = out.map((sample, i) => sample - dry[i])
    report.reentryBridge[kind] = {endMs: on.plan.tailEndMs, during: db(rms(residual, 1.15, 1.79)),
      before: db(rms(residual, 2.38, 2.55)), afterVoice: db(rms(residual, 2.67, 2.79) / rms(dry, 2.67, 2.79)),
      afterClose: db(rms(residual, 2.92, 3.2))}
  }

  report.softEntry = {}
  for (const kind of ["eco", "pingpong"]) {
    const line = {ms: BASE_MS + 900, voice_end_ms: BASE_MS + 1800, gap_ms: 2000, label: "verse"}
    const rest = {fromMs: BASE_MS + 1800, toMs: BASE_MS + 2360, nextVoiceMs: BASE_MS + 2650, softEntry: true}
    const base = {signal: "restless", seconds: 3.4}
    const dry = (await render(base)).out
    const spot = findSpot(kind, {positionMs: BASE_MS, bpm: 120, lyrics: [line]})
    const {startMs} = sizeSpot(spot, {bpm: 120})
    const {out, on} = await render({...base, moves: [{kind, id: "soft", line, fromMs: startMs, landMs: line.voice_end_ms, rest}]})
    const delta = out.map((sample, i) => sample - dry[i])
    const ratio = (a,b) => db(rms(delta,a,b)/rms(dry,a,b))
    report.softEntry[kind] = {delayMs: on.plan.delayMs, startMs: on.plan.softEntry?.fromMs,
      earlyDb: ratio(1.52,1.75), restDb: ratio(1.9,2.23), afterVoiceDb: ratio(2.67,2.79),
      afterClose: db(rms(delta,2.92,3.2))}
  }

  // A manual press on a complete measured phrase should render the same
  // audio as the identical planned move, not fall back to the old hard duck.
  {
    const line = {ms: BASE_MS + 1000, voice_end_ms: BASE_MS + 3000, gap_ms: 2300, label: "Gira, gira, gira"}
    const next = {ms: BASE_MS + 5600, voice_end_ms: BASE_MS + 6900, gap_ms: 0, label: "Outra entrada"}
    const rest = {fromMs: BASE_MS + 3000, toMs: BASE_MS + 5300, nextVoiceMs: BASE_MS + 5600, softEntry: true, extendedTail: true}
    const base = {signal: "restless", seconds: 7}
    const manual = await render({...base, kind: "eco", fire: {lyrics: [line, next]}})
    const auto = await render({...base, moves: [{kind: "eco", id: "handoff", line, fromMs: line.ms, landMs: line.voice_end_ms, rest}]})
    report.manualHandoff = {sameDb: apart(manual.out, 1, auto.out, 1, 5.7), tailMs: manual.on.plan.tailEndMs}
  }

  // PHRASE CATCH: Eco voz and Ping-pong on a line sung for two beats (1 s to 2 s) with 1.5 s of
  // rest: each catches the whole half bar and gives it back a half bar later, every syllable alike,
  // and nothing of the band that plays in the rest after the voice stops.
  for (const kind of ["eco", "pingpong"]) {
    const base = {signal: "phrase", seconds: 5.5}
    const lyrics = [{ms: BASE_MS + 1_000, end_ms: BASE_MS + 2_000, voice_end_ms: BASE_MS + 2_000, gap_ms: 1_500, label: "evidência"}]
    const {out, on} = await render({...base, kind, fire: {lyrics}})
    const level = (atS, lengthS = 0.04) => rms(out, atS, atS + lengthS)
    const syllables = [1.1, 1.35, 1.6, 1.85]
    report[`${kind}Phrase`] = {startMs: on.startMs, endMs: on.endMs, catchBeats: on.plan.catchBeats, delayMs: on.plan.delayMs,
      // Each syllable a half bar later against the syllable itself.
      repeatDb: syllables.map(s => round(db(level(s + 1) / level(s)))),
      // ...and nothing a half bar before it would have been (the repeat is where the words were, not smeared).
      betweenDb: syllables.map(s => round(db(level(s + 1 - 0.125) / level(s)))),
      // The band's hit in the rest, a half bar on: what the send let in after the voice stopped.
      bandRepeatDb: round(db(level(3.15) / level(2.15)))}
  }

  // THE LOOP'S OWN GAIN: one click caught by Eco voz and by Dub. Their band filters sit inside the
  // feedback loop, so from one repeat to the next every frequency must come back at most at the
  // feedback, never above it (a corner bump there made a tail on real records fall 6 dB too slowly).
  report.loops = {}
  for (const [kind, periodS] of [["eco", 0.5], ["dub", 0.375]]) {
    const lyrics = [{ms: BASE_MS + 700, end_ms: BASE_MS + 1_300, voice_end_ms: BASE_MS + 1_300, gap_ms: 3_000, label: "evidência"}]
    const {out, on} = await render({signal: "impulseEarly", seconds: 3.4, kind, fire: {lyrics}})
    const bins = spectrum(out, 1.2, 2048).length, hz = k => k * SR / 2048
    const laps = [1, 2, 3].map(k => spectrum(out, 1.2 + k * periodS + 0.02, 2048, false))
    let worst = -Infinity
    for (let lap = 1; lap < laps.length; lap++) {
      for (let k = 0; k < bins; k++) {
        if (hz(k) < 300 || hz(k) > 4_000 || laps[lap - 1][k] < 1e-6) continue
        worst = Math.max(worst, db(laps[lap][k] / laps[lap - 1][k]))
      }
    }
    report.loops[kind] = {feedbackDb: round(db(on.plan.feedback)), worstLapDb: round(worst)}
  }

  // THROWS: Dub, Eco voz and Ping-pong on a line's last syllable (voice stops 1.25 s in, back
  // 1.8 s later, at 3.05 s). Each repeat of one 30 ms stroke: where its energy sits and how loud.
  for (const [kind, stepS, marks] of [["dub", 0.375, [[1, "manda"], [3.05, "voz volta"]]], ["eco", 0.5, [[1, "manda"], [3.05, "voz volta"]]],
    ["pingpong", 0.5, [[1, "manda"], [3.05, "voz volta"]]]]) {
    const base = {signal: "stroke", seconds: 5.2}
    const ref = (await render(base)).out
    const lyrics = [{ms: BASE_MS + 500, end_ms: BASE_MS + 1250, voice_end_ms: BASE_MS + 1250, gap_ms: 1800, label: "evidência"}]
    const {out, on} = await render({...base, kind, fire: {lyrics}})
    // A falling return shifts an energy centroid towards the start of the stroke.
    // Meter the actual ducked levels, and measure latency on an otherwise identical
    // throw whose next phrase is beyond the render. A delay error shifts both.
    const timing = kind === "dub" ? out : (await render({...base, kind,
      fire: {lyrics: [{...lyrics[0], gap_ms: 8000}]}})).out
    const stroke = centreS => {
      let energy = 0, moment = 0
      for (let i = at(centreS - 0.08); i < at(centreS + 0.08); i++) {
        energy += timing[i] ** 2
        moment += timing[i] ** 2 * i / SR
      }
      return {atS: moment / energy, rms: rms(out, centreS - 0.08, centreS + 0.08)}
    }
    const source = stroke(START_S + 0.115)
    const count = Math.min(7, Math.floor((base.seconds - source.atS - 0.1) / stepS))
    const repeats = Array.from({length: count}, (_, k) => stroke(source.atS + (k + 1) * stepS))
    report[kind] = {startMs: on.startMs, endMs: on.endMs, delayMs: on.plan.delayMs ?? on.plan.beatMs, duckAtMs: on.plan.duckAtMs - BASE_MS,
      firstRepeatAfterMs: round((repeats[0].atS - source.atS) * 1000),
      spacingMs: repeats.slice(1).map((r, k) => round((r.atS - repeats[k].atS) * 1000)),
      // Where the last repeat sits against the beat grid of the first: the drift a whole tail adds up.
      driftMs: round((repeats.at(-1).atS - repeats[0].atS - (repeats.length - 1) * stepS) * 1000),
      firstRepeatDb: round(db(repeats[0].rms / source.rms)),
      stepDb: repeats.slice(1).map((r, k) => round(db(r.rms / repeats[k].rms))),
      repeatAtS: repeats.map(r => round(r.atS, 3)), plannedRepeats: on.plan.repeats.length}
    if (kind === "dub") {
      // Cancel a 16-beat send after its first stroke. Its eight dotted-eighth repeats
      // ring out for three seconds; a loud dry note after them must reach the deck unaltered.
      const long = {signal: "afterDub", seconds: 4.45}
      const dry = (await render(long)).out
      const cancelled = await render({...long, kind: "dub", fire: {lyrics, beats: 16}, cancelAtS: 1.15, cancelByHand: true})
      report.dub.cancelledBlockMs = cancelled.on.endMs - cancelled.on.startMs
      report.dub.cancelledFirstRepeatDb = round(apart(cancelled.out, 1.47, out, 1.47, 0.05))
      report.dub.afterCancelledTailDb = round(apart(cancelled.out, 4.3, dry, 4.3, 0.05))
    }
    draw(kind, ref, out, marks, base.seconds)
  }
  // The manual four-beat climb releases on the one. A mastered kick there stays in
  // range and keeps its attack; the deck returns to the same dry PCM afterwards.
  {
    const base = {signal: "band", seconds: 3.8}, downbeat = 3
    const dry = (await render(base)).out
    const climb = {kind: "subida", fire: {gridPhaseMs: BASE_MS + downbeat * 1000}}
    const {out, on} = await render({...base, ...climb})
    const closed = (await render({...base, filter: 1})).out
    const held = (await render({...base, ...climb, filter: 1})).out
    const cancelled = (await render({...base, ...climb, cancelAtS: 2.5})).out
    const delta = (from, to) => db(rms(out, from, to) / rms(dry, from, to))
    report.subida = {endMs: on.endMs, thinDb: delta(2.75, 2.95), last10msDb: delta(2.99, 3), first10msDb: delta(3, 3.01), attackDb: delta(3, 3.06),
      overs: out.subarray(at(2.9), at(3.15)).reduce((sum, sample) => sum + (Math.abs(sample) >= 1), 0),
      afterDb: apart(out, 3.01, dry, 3.01, 0.4), cancelledDb: apart(cancelled, 2.53, dry, 2.53, 0.9),
      heldDb: apart(held, 1, closed, 1, 2.45)}
  }
  // A loud, repeating half-second motif can overload the climbing filter
  // even with no other effect on the deck to protect its peaks.
  signals.loopBand = (n, rate) => Float32Array.from({length: n}, (_, i) =>
    0.72 * Math.tanh(15 * Math.sin(2 * Math.PI * 160 * i / rate)))
  {
    const loop = {on: true, startMs: BASE_MS + 500, endMs: BASE_MS + 1000, beats: 1}
    const base = {signal: "loopBand", seconds: 3.8, loop}
    const dry = (await render(base)).out
    const {out, on} = await render({...base, kind: "subida", fire: {gridPhaseMs: loop.startMs}})
    const peak = samples => samples.subarray(at(1), at(3)).reduce((high, x) => Math.max(high, Math.abs(x)), 0)
    report.loopClimb = {startMs: on.startMs, peak: peak(out), dry: peak(dry), after: apart(out, 3.1, dry, 3.1, 0.5)}
  }
  // What the DJ's ear would call a click: the largest step between two samples near an edge,
  // against the largest the record alone makes there.
  const stepNear = (x, s, spanS = 0.01) => {
    let most = 0
    for (let i = at(s - spanS) + 1; i < at(s + spanS); i++) most = Math.max(most, Math.abs(x[i] - x[i - 1]))
    return most
  }
  const peakOf = (x, fromS, toS) => x.subarray(at(fromS), at(toS)).reduce((max, sample) => Math.max(max, Math.abs(sample)), 0)
  const oversOf = x => x.reduce((sum, sample) => sum + (Math.abs(sample) >= 1), 0)
  // The gain a block of the dry got, by least squares over a short window (out = gain * ref).
  const gainAt = (out, ref, centreS, halfS = 0.001) => {
    let cross = 0, power = 0
    for (let i = at(centreS - halfS); i < at(centreS + halfS); i++) { cross += out[i] * ref[i]; power += ref[i] ** 2 }
    return cross / power
  }

  // A climbing high-pass cuts level, but it turns the edges of a hot, flat-topped wave into
  // spikes over the record's own peak, from the first sample the filter is switched in. The
  // remix headroom holds them; a quiet record's climb is not touched (it stays exactly linear:
  // half the record gives half the output), and the landing gets the dry record back.
  {
    const square = level => (n, rate) => Float32Array.from({length: n}, (_, i) => level * Math.tanh(15 * Math.sin(2 * Math.PI * 160 * i / rate)))
    Object.assign(signals, {hotSquare: square(0.9), quietSquare: square(0.2), quieterSquare: square(0.1)})
    const climb = signal => render({signal, seconds: 3.8, kind: "subida", fire: {gridPhaseMs: BASE_MS + 3000}})
    const dry = (await render({signal: "hotSquare", seconds: 3.8})).out
    const hot = await climb("hotSquare"), quiet = (await climb("quietSquare")).out, quieter = (await climb("quieterSquare")).out
    let apartMost = 0
    for (let i = at(0.9); i < at(3.1); i++) apartMost = Math.max(apartMost, Math.abs(quiet[i] - 2 * quieter[i]))
    report.hotClimb = {startMs: hot.on.startMs, endMs: hot.on.endMs, dryPeak: peakOf(dry, 0.9, 3.1), peak: peakOf(hot.out, 1, 3), first15msPeak: peakOf(hot.out, 1, 1.015),
      afterDb: apart(hot.out, 3.005, dry, 3.005, 0.25), quietPeak: peakOf(quiet, 1, 3), quietLinearDb: db(apartMost / peakOf(quiet, 1, 3))}
    // The Queda's steeper pair of high-passes peaks on every edge of the wave, to the last one before the one.
    const drop = (await render({signal: "hotSquare", seconds: 3.8, kind: "queda", fire: block(4)})).out
    report.hotDrop = {peak: peakOf(drop, 1, 3), last15msPeak: peakOf(drop, 2.985, 3), afterDb: apart(drop, 3.001, dry, 3.001, 0.25)}
  }

  // QUEDA DO GRAVE: one bar (four beats, 1 s to 3 s). Steady noise shows what leaves and what
  // stays, band by band; the mastered band shows the "one" (a kick at 3 s) and the headroom.
  {
    const base = {signal: "noise", seconds: 4.2}, size = 8192
    const ref = (await render(base)).out
    const {out, on} = await render({...base, kind: "queda", fire: block(4)})
    const bands = centreS => {
      const wet = spectrum(out, centreS, size), dry = spectrum(ref, centreS, size)
      const delta = (lowHz, highHz) => round(bandDb(wet, size, lowHz, highHz) - bandDb(dry, size, lowHz, highHz))
      return {lowDb: delta(30, 150), at150Db: delta(140, 160), at300Db: delta(285, 315), midDb: delta(600, 2000), highDb: delta(2000, 8000)}
    }
    // Where the record stops being the record's own samples, and where it is them again.
    const differs = i => Math.abs(out[i] - ref[i]) > 1e-4
    let first = at(0.5), last = at(4)
    while (first < at(4) && !differs(first)) first++
    while (last > first && !differs(last)) last--
    const music = {signal: "band", seconds: 4.2}
    const dry = (await render(music)).out, wet = (await render({...music, kind: "queda", fire: block(4)})).out
    const cancelled = (await render({...base, kind: "queda", fire: block(4), cancelAtS: 2})).out
    report.queda = {beats: (on.endMs - on.startMs) / 500, hz: on.plan.hz, inside: [1.5, 2, 2.5].map(bands),
      firstChangedMs: round((first / SR - START_S) * 1000, 3), lastChangedMs: round((last / SR - 3) * 1000, 3),
      beforeDb: round(apart(out, 0.5, ref, 0.5, 0.45)), afterDb: round(apart(out, 3.001, ref, 3.001, 0.5)),
      // The bar before the one against the one itself, on the band: the lows of the kick at 3 s.
      lowsInBarDb: round(db(rms(wet, 1.5, 2.5) / rms(dry, 1.5, 2.5))), first10msDb: round(db(rms(wet, 3, 3.01) / rms(dry, 3, 3.01))),
      attackDb: round(db(rms(wet, 3, 3.06) / rms(dry, 3, 3.06))), oneDb: round(apart(wet, 3, dry, 3, 0.5)),
      stepAtStart: round(stepNear(wet, 1) / stepNear(dry, 1), 3), stepAtOne: round(stepNear(wet, 3) / stepNear(dry, 3), 3),
      dryPeak: round(peakOf(dry, 1, 3), 3), wetPeak: round(peakOf(wet, 1, 3.2), 3), overs: oversOf(wet),
      cancelAfter50msDb: round(apart(cancelled, 2.05, ref, 2.05, 0.5))}
    draw("queda", dry, wet, [[1, "sai o grave"], [3, "um"]], music.seconds)
  }

  // ECO REVERSO: the voice comes in 2 s into the render; the swell rises from 1 s. The dry path
  // is untouched, so out - ref IS the swell, sample by sample.
  {
    const base = {signal: "verse", seconds: 3.2}
    const fire = {move: {id: "evidence", fromMs: BASE_MS + 1_000, landMs: BASE_MS + 2_000, label: "evidência"}}
    const ref = (await render(base)).out
    const {out, on} = await render({...base, kind: "reverso", fire})
    const swell = out.map((sample, i) => sample - ref[i])
    // The loudest 10 ms of it, looked for every millisecond: where its energy peaks.
    let loudest = 0, loudestS = 0
    for (let s = 1; s <= 2.2; s += 0.001) {
      const level = rms(swell, s - 0.005, s + 0.005)
      if (level > loudest) { loudest = level; loudestS = s }
    }
    let lastSample = at(2.5)
    while (lastSample > 0 && Math.abs(swell[lastSample]) < 1e-6) lastSample--
    let firstSample = 0
    while (firstSample < swell.length && Math.abs(swell[firstSample]) < 1e-6) firstSample++
    // The voice band of the word itself (550 Hz to 2.2 kHz), from its spectrum.
    const size = 16_384, word = spectrum(ref, 2.25, size), tail = spectrum(swell, 1.8, size)
    const cancelled = (await render({...base, kind: "reverso", fire, cancelAtS: 1.6})).out
    report.reverso = {startMs: on.startMs, endMs: on.endMs, swellMs: on.plan.swellMs,
      peakBeforeLineMs: round((2 - loudestS) * 1000, 1), endsBeforeLineMs: round((2 - lastSample / SR) * 1000, 3),
      startsAfterBlockStartMs: round((firstSample / SR - 1) * 1000, 3),
      afterLineRms: rms(swell, 2.0005, 3), beforeBlockRms: rms(swell, 0.1, 0.999),
      riseDb: round(db(rms(swell, 1.9, 2) / rms(swell, 1, 1.1))),
      tenthsDb: Array.from({length: 10}, (_, k) => round(db(rms(swell, 1 + k / 10, 1.1 + k / 10) / rms(ref, 2, 2.5)))),
      loudest10msVsWordDb: round(db(loudest / rms(ref, 2, 2.5))), last100msVsWordDb: round(db(rms(swell, 1.9, 2) / rms(ref, 2, 2.5))),
      peakVsWordPeakDb: round(db(peakOf(swell, 1, 2) / peakOf(ref, 2, 2.5))),
      // How much of the swell is voice band, against how much of the word is.
      swellVoiceBandShareDb: round(bandDb(tail, size, 550, 2200) - bandDb(tail, size, 60, 300)),
      wordVoiceBandShareDb: round(bandDb(word, size, 550, 2200) - bandDb(word, size, 60, 300)),
      lastStep: round(stepNear(swell, 2, 0.002), 5), overs: oversOf(out),
      cancelAfter60msRms: rms(cancelled.map((sample, i) => sample - ref[i]), 1.66, 2.1)}
    draw("reverso", ref, out, [[1, "cresce"], [2, "primeira palavra"]], base.seconds)
  }

  // PHASER: eight beats (1 s to 5 s), one sweep 400 Hz -> 2.4 kHz -> 400 Hz. On steady noise
  // out / ref per frequency is what the phaser does: where it takes away (the notches) and how much.
  {
    const base = {signal: "noise", seconds: 5.8}, size = 4096
    const ref = (await render(base)).out
    const {out, on, end} = await render({...base, kind: "phaser", fire: block(8)})
    const response = centreS => {
      const wet = spectrum(out, centreS, size), dry = spectrum(ref, centreS, size), points = []
      // A third of an octave at a time, 100 Hz to 10 kHz.
      for (let f = 100; f < 10_000; f *= 2 ** (1 / 6)) points.push([f * 2 ** (1 / 12), bandDb(wet, size, f, f * 2 ** (1 / 6)) - bandDb(dry, size, f, f * 2 ** (1 / 6))])
      let weight = 0, moment = 0
      for (const [f, level] of points) { const loss = Math.max(0, 1 - 10 ** (level / 10)); weight += loss; moment += loss * Math.log(f) }
      return {centreHz: Math.round(Math.exp(moment / weight)), deepestDb: round(Math.min(...points.map(p => p[1]))), highestDb: round(Math.max(...points.map(p => p[1]))),
        bassDb: round(bandDb(wet, size, 40, 120) - bandDb(dry, size, 40, 120))}
    }
    const sweep = [0.1, 0.25, 0.4, 0.5, 0.6, 0.75, 0.9].map(part => {
      const centreHz = on.plan.lowHz * (on.plan.highHz / on.plan.lowHz) ** (1 - Math.abs(2 * part - 1))
      return {part, plannedHz: Math.round(centreHz), ...response(START_S + 4 * part)}
    })
    const music = {signal: "band", seconds: 5.8}
    const dry = (await render(music)).out, wet = (await render({...music, kind: "phaser", fire: block(8)})).out
    const cancelled = (await render({...base, kind: "phaser", fire: block(8), cancelAtS: 2.5})).out
    report.phaser = {sweep, cycles: on.plan.cycles, noiseLevelDb: round(db(rms(out, 1.2, 4) / rms(ref, 1.2, 4))),
      bandLevelDb: round(db(rms(wet, 1.2, 4) / rms(dry, 1.2, 4))), dryPeak: round(peakOf(dry, 1, 5), 3), wetPeak: round(peakOf(wet, 1, 5), 3),
      overs: oversOf(wet), afterDb: round(apart(out, 5.001, ref, 5.001, 0.5)), bandAfterDb: round(apart(wet, 5.001, dry, 5.001, 0.5)),
      beforeDb: round(apart(out, 0.5, ref, 0.5, 0.45)), end, cancelAfter100msDb: round(apart(cancelled, 2.6, ref, 2.6, 0.5))}
    draw("phaser", ref, out, [[1, on.plan.lowHz + " Hz"], [3, on.plan.highHz + " Hz"], [5, on.plan.lowHz + " Hz"]], base.seconds)
  }

  // TREMOLO: eight beats (1 s to 5 s) on steady noise. The dry is a gain on the record, so
  // out / ref IS the tremolo: its depth, its period and where it is whole.
  {
    const base = {signal: "noise", seconds: 5.8}
    const ref = (await render(base)).out
    const {out, on, end} = await render({...base, kind: "tremolo", fire: block(8)})
    const eighthS = 0.25, dips = [], dipAtMs = [], onEighth = []
    for (let k = 0; k < 16; k++) {
      // The least gain inside each eighth, looked for every half millisecond.
      let least = Infinity, leastS = 0
      for (let s = START_S + k * eighthS + 0.002; s < START_S + (k + 1) * eighthS - 0.002; s += 0.0005) {
        const gain = gainAt(out, ref, s)
        if (gain < least) { least = gain; leastS = s }
      }
      dips.push(round(least, 3))
      dipAtMs.push(round((leastS - START_S - k * eighthS) * 1000, 1))
      onEighth.push(round(gainAt(out, ref, START_S + (k + 1) * eighthS, 0.0005), 4))
    }
    const cancelled = await render({...base, kind: "tremolo", fire: block(8), cancelAtS: START_S + 0.125})
    report.tremolo = {beats: (on.endMs - on.startMs) / 500, stepMs: on.plan.stepMs, dips, dipAtMs, onEighth,
      periodMs: dipAtMs.slice(1).map((ms, k) => round(250 + ms - dipAtMs[k], 1)),
      quarterDb: round(db(gainAt(out, ref, START_S + eighthS / 4))), levelDb: round(db(rms(out, 1, 5) / rms(ref, 1, 5))),
      beforeDb: round(apart(out, 0.5, ref, 0.5, 0.499)), afterDb: round(apart(out, 5, ref, 5, 0.5)), endDry: end.dry,
      cancelGains: [0.118, 0.124, 0.127, 0.13, 0.135, 0.145, 0.16].map(s => round(gainAt(cancelled.out, ref, START_S + s, 0.0005), 4)),
      cancelAtDipAfter50msDb: round(apart(cancelled.out, START_S + 0.175, ref, START_S + 0.175, 0.5)), cancelEndDry: cancelled.end.dry}
    draw("tremolo", ref, out, [[1, "colcheias"], [5, "um"]], base.seconds)
  }

  // Three of the new moves at once on the mastered band (Alta stacks three): the phaser over
  // eight beats, the Queda on its last bar and the reverse echo rising into the same "one".
  {
    const base = {signal: "band", seconds: 5.8}
    const move = (kind, fromS, landS) => ({id: `${kind}@stack`, kind, fromMs: BASE_MS + fromS * 1000, landMs: BASE_MS + landS * 1000, label: null})
    const dry = (await render(base)).out
    const wet = (await render({...base, moves: [move("phaser", 1, 5), move("queda", 3, 5), move("reverso", 4, 5)]})).out
    report.stack = {dryPeak: round(peakOf(dry, 1, 5.2), 3), wetPeak: round(peakOf(wet, 1, 5.2), 3), overs: oversOf(wet),
      beforeQuedaDb: round(db(rms(wet, 1.2, 3) / rms(dry, 1.2, 3))), oneDb: round(apart(wet, 5.001, dry, 5.001, 0.5)),
      attackDb: round(db(rms(wet, 5, 5.06) / rms(dry, 5, 5.06)))}
  }

  // The Phaser colours the record that Tremolo modulates. Its parallel return must follow
  // the same fader as the band, including the quiet part of every pulse.
  {
    const base = {signal: "noise", seconds: 7}
    const move = (kind, fromMs, landMs) => ({kind, id: kind, fromMs: BASE_MS + fromMs, landMs: BASE_MS + landMs})
    const phaser = move("phaser", 1000, 5000), chop = move("tremolo", 2000, 4000)
    const next = move("tremolo", 5000, 6500)
    const dry = (await render(base)).out
    const colour = (await render({...base, moves: [phaser]})).out
    const stacked = (await render({...base, moves: [phaser, chop]})).out
    const cancelled = (await render({...base, moves: [phaser, chop, next], cancelAtS: 2.7})).out
    const fresh = (await render({...base, moves: [next]})).out
    report.choppedPhaser = {
      dryPeak: peakOf(dry, 2, 2.7), activePeak: peakOf(stacked, 2, 2.7),
      openDb: db(rms(stacked, 2.001, 2.015) / rms(colour, 2.001, 2.015)),
      holeDb: db(rms(stacked, 2.11, 2.14) / rms(colour, 2.11, 2.14)),
      cancelDb: apart(cancelled, 3, dry, 3, 1),
      nextDb: apart(cancelled, 5.05, fresh, 5.05, 1.4),
      nextVsDryDb: apart(fresh, 5.05, dry, 5.05, 1.4)
    }
  }

  // Alta's loudest stretch: Dub's repeats ring over the jet in a solo, and a Repete
  // takes the last bars under that jet into the voice's return. Verses, a 16-beat solo from 28 s,
  // the voice back on the bar at 36 s. Measure the whole stretch against the same mastered record.
  const lines = [12_000, 16_000, 20_000, 24_000, 36_000, 40_000, 44_000].map((ms, i) => {
    const end = ms === 24_000 ? 28_000 : ms + 3_000
    return {ms, end_ms: end, voice_end_ms: end, gap_ms: 1_000, label: `verse ${i}`}
  })
  report.headroom = {}
  for (const chop of ["repete"]) {
    // Deliberate worst case for the physical rack, including a hand over Auto.
    const bandMove = (kind, fromMs, landMs) => ({kind, id: kind, fromMs, landMs, tailMs: landMs})
    const dub = {kind: "dub", id: "dub", line: lines[3], fromMs: 27750, landMs: 28000, tailMs: 33500}
    const moves = [bandMove("jato", 29000, 35500), dub, bandMove(chop, 34000, 36000)]
    const baseMs = Math.min(...moves.map(m => m.fromMs)) - 1_000
    const seconds = (Math.max(...moves.map(m => m.tailMs)) - baseMs) / 1000 + 0.2
    const base = {signal: "band", baseMs, seconds}
    const dry = (await render(base)).out, wet = (await render({...base, moves})).out
    const peak = pcm => pcm.reduce((max, sample) => Math.max(max, Math.abs(sample)), 0)
    // The cut takes the record away for a while (that is the effect); the level that matters is
    // the stretch before it, where the jet and the dub ring on the whole record.
    const cutS = (moves[2].fromMs - baseMs) / 1000
    report.headroom[chop] = {moves: moves.map(m => `${m.kind} ${m.fromMs}-${Math.round(m.tailMs)}`), dryPeak: peak(dry), wetPeak: peak(wet),
      overs: wet.reduce((sum, sample) => sum + (Math.abs(sample) >= 1), 0),
      beforeCutDb: db(rms(wet, 1, cutS) / rms(dry, 1, cutS)), wholeDb: db(rms(wet, 1, seconds) / rms(dry, 1, seconds))}
  }
  // A manual sweep can still cross a Dub. Keep the original headroom stress case.
  const dub = {kind: "dub", id: "dub", line: lines[3], fromMs: 27750, landMs: 28000, tailMs: 33000}
  const sweep = {kind: "varredura", id: "sweep", fromMs: 30000, landMs: 38000, tailMs: 38000}
  const base = {signal: "band", baseMs: dub.fromMs - 1_000, seconds: (sweep.tailMs - dub.fromMs) / 1000 + 1.2}
  const dry = (await render(base)).out, wet = (await render({...base, moves: [dub, sweep]})).out
  const delta = (a, b) => db(rms(wet, a, b) / rms(dry, a, b))
  report.sweptVerse = {peak: wet.reduce((max, sample) => Math.max(max, Math.abs(sample)), 0),
    wholeDb: delta(1, (sweep.tailMs - base.baseMs) / 1000),
    overlapDb: delta((sweep.fromMs - base.baseMs) / 1000, (dub.tailMs - base.baseMs) / 1000)}
  return report
}

// BEATGRID_BROWSER=chromium compares the engine the booth runs in; BEATGRID_BROWSER_PATH points
// at an installed build when Playwright's own one is missing.
const browser = await engines[process.env.BEATGRID_BROWSER || "webkit"].launch(
  process.env.BEATGRID_BROWSER_PATH ? {executablePath: process.env.BEATGRID_BROWSER_PATH} : {})
try {
  const page = await browser.newPage({viewport: {width: 1280, height: 800}})
  await page.route("http://fx.test/**", async route => {
    const path = new URL(route.request().url()).pathname
    if (!path.startsWith("/dj/")) return route.fulfill({contentType: "text/html", body: "<!doctype html><body style='margin:0;background:#101010'>"})
    await route.fulfill({contentType: "text/javascript", body: await readFile(sources + path.slice(4))})
  })
  await page.goto("http://fx.test/")
  const report = await page.evaluate(lab)
  console.log(JSON.stringify(report, null, 1))
  if (shots) for (const name of ["repete", "varredura", "jato", "dub", "eco", "pingpong", "queda", "reverso", "phaser", "tremolo"]) await page.locator(`#shot-${name}`).screenshot({path: `${shots}/${name}.png`})

  const {repete, varredura, jato, dub, eco, pingpong} = report
  const near = (value, want, tolerance, what) => assert.ok(Math.abs(value - want) <= tolerance, `${what}: ${value}, wanted ${want} ± ${tolerance}`)
  const rested = (end, what) => { near(end.dry, 1, 0.01, `${what}: dry`); near(end.lpfHz, 20_000, 200, `${what}: low-pass`); near(end.q, 1, 0.05, `${what}: Q`) }

  // The loop never returns a frequency louder than its feedback (a quarter dB for the measurement).
  for (const [kind, loop] of Object.entries(report.loops)) {
    assert.ok(loop.worstLapDb <= loop.feedbackDb + 0.25, `${kind}: a lap returns ${loop.worstLapDb} dB, its feedback is ${loop.feedbackDb} dB`)
  }

  assert.ok(Math.abs(report.radioBassDb) < 1, `Rádio keeps the zabumba: ${report.radioBassDb} dB`)
  assert.ok(report.radioHotPeak < 1, `Rádio clips a mastered mid-band passage: ${report.radioHotPeak}`)
  assert.ok(report.radioEdges.every(db => db < -18), `Rádio enters and leaves progressively: ${report.radioEdges} dB relative to the plateau`)
  assert.ok(report.radioMidDb > 1, `Rádio colours the voice band: ${report.radioMidDb} dB`)
  for (const [kind, levels] of Object.entries(report.trackedReturns)) {
    assert.ok(levels.every(level => level > -55), `${kind}: audible strokes on both tracked returns: ${levels}`)
  }

  // Phrase catch: the whole half bar comes back (every syllable within 1 dB of the others), on the
  // count, and the band that played after the voice stopped does not.
  for (const kind of ["eco", "pingpong"]) {
    const phrase = report[`${kind}Phrase`]
    assert.deepEqual([phrase.catchBeats, phrase.delayMs, phrase.startMs], [2, 1_000, 1_000], `${kind}: catches the half bar from the line's first word`)
    near(phrase.endMs, 2_062.5, 0, `${kind}: lets go an eighth of a beat after the voice stops, ms`)
    assert.ok(Math.max(...phrase.repeatDb) < -4, `${kind}: the captured phrase stays under its original words: ${phrase.repeatDb}`)
    const spread = Math.max(...phrase.repeatDb) - Math.min(...phrase.repeatDb)
    assert.ok(spread <= 1, `${kind}: every syllable comes back alike: ${phrase.repeatDb} dB`)
    assert.ok(Math.min(...phrase.repeatDb) > -12, `${kind}: the repeat is heard: ${phrase.repeatDb} dB`)
    for (const [i, between] of phrase.betweenDb.entries()) assert.ok(between < phrase.repeatDb[i] - 20, `${kind}: syllable ${i} repeats on its beat, not smeared: ${between} dB`)
    assert.ok(phrase.bandRepeatDb < Math.min(...phrase.repeatDb) - 30, `${kind}: the band in the rest is not caught: ${phrase.bandRepeatDb} dB`)
  }

  // Repete: every lap is the caught slice and not the record that plays under it; the loop is periodic.
  near(repete.sliceMs, 250, 0, "repete slice")
  for (const [i, lap] of repete.laps.entries()) {
    assert.ok(lap.vsCaughtSliceDb < -40, `repete lap ${i + 1} is the caught slice: ${lap.vsCaughtSliceDb} dB`)
    assert.ok(lap.vsRecordThereDb > -3, `repete lap ${i + 1} is not the record there (the dry is shut): ${lap.vsRecordThereDb} dB`)
  }
  assert.ok(repete.periodDb < -40 && repete.whileCatchingDb < -60 && repete.afterDb < -60, JSON.stringify(repete))
  for (const [lap, error] of repete.fractionalLapsDb.entries()) assert.ok(error < -40, `rearmed lap ${lap + 1} at 48 kHz: ${error} dB`)
  assert.ok(repete.fractionalAfterDb < -60, `rearmed Repete returned to dry: ${repete.fractionalAfterDb} dB`)
  rested(repete.end, "repete")
  for (const key of ["send", "ret"]) near(repete.end[key], 0, 0.001, `repete: ${key} at the end`)
  assert.ok(repete.cancelAfter50msDb < -40, `repete cancelled mid-loop: ${repete.cancelAfter50msDb} dB`)
  // Auto's bar: the slice sounds 2 or 4 times in all, each play starting on its beat, then the record.
  for (const bar of repete.bar) {
    const want = 4 / bar.sliceBeats, what = `repete, ${bar.sliceBeats} beat(s) over a bar`
    assert.ok([2, 4].includes(bar.plays), `${what}: ${bar.plays} plays`)
    assert.deepEqual([bar.plays, bar.plannedPlays, bar.sliceMs], [want, want, bar.sliceBeats * 500], what)
    for (const [i, ms] of bar.lapStartsMs.entries()) near(ms, (i + 1) * bar.sliceMs, 0.05, `${what}: play ${i + 2} starts, ms after the first`)
    assert.ok(bar.nextSliceDb > -3, `${what}: after the last play the record is back, not the catch: ${bar.nextSliceDb} dB`)
    assert.ok(bar.afterDb < -60, `${what}: the record after the one: ${bar.afterDb} dB`)
    rested(bar.end, what)
  }
  rested(repete.cancelEnd, "repete cancelled")
  for (const key of ["send", "ret"]) near(repete.cancelEnd[key], 0, 0.01, `repete cancelled: ${key}`)

  // Varredura: dark at each cycle's middle, bright between, resonant, and the filter given back.
  const c = varredura.centroidHz
  assert.ok(c[2] < 800 && c[4] < 800, `closed at 2 s and 4 s: ${c[2]}, ${c[4]} Hz`)
  assert.ok(c[3] > 2_500 && c[3] < 0.6 * varredura.refCentroidHz, `at 7 kHz between cycles: ${c[3]} Hz`)
  assert.ok(c[1.5] > c[2] && c[2.5] > c[2] && c[3.5] > c[4] && c[4.5] > c[4] && c[3] > c[2.5] && c[3] > c[3.5], `falls and rises: ${JSON.stringify(c)}`)
  near(c[0.5], varredura.refCentroidHz, 300, "open before")
  near(c[5.4], varredura.refAfterHz, 300, "open after")
  assert.ok(varredura.resonanceDb - varredura.passbandDb > 3, `resonant at the cutoff: ${varredura.resonanceDb} dB over ${varredura.passbandDb} dB`)
  assert.ok(varredura.afterDb < -40 && varredura.cancelAfter300msDb < -30, JSON.stringify(varredura))
  rested(varredura.end, "varredura")
  rested(varredura.cancelEnd, "varredura cancelled while closed")

  // Jato: the measured delay follows its planned triangle.
  for (const {part, wantMs, gotMs, r, dryR} of jato.sweep) {
    near(gotMs, wantMs, 0.15, `jato delay at ${part * 100}% of the block`)
    assert.ok(r > 0.15 && r > 3 * Math.abs(dryR), `jato combs at ${part * 100}%: r=${r} (record alone ${dryR})`)
  }
  for (const level of jato.pulseDb) near(level, 0, 0.25, "Jato preserves the 90 Hz pulse throughout the sweep")
  assert.ok(jato.combDepthDb > 8, `jato notches at maximum delay: ${jato.combDepthDb} dB under the peaks`)
  assert.ok(jato.afterDb < -40 && jato.cancelAfter200msDb < -40, JSON.stringify(jato))
  near(jato.end.send, 0, 0.001, "jato: send at the end")

  // Dub: repeats 375 ms apart, each 4.15 dB under the last (feedback 0.62), 8 dB more when the voice is back.
  near(dub.delayMs, 375, 0, "dub delay")
  // The repeats keep the beat (they drifted 2.9 ms a lap before the loop gave back its render
  // quantum). What is left is the group delay of the voice-band filters inside the echo's loop:
  // about 0.2 ms a lap at 1 kHz, under 2 ms over a whole tail.
  // Ping-pong's two delays share one quantum, added on a different hop by WebKit and Chromium: a hop may
  // swing 1.5 ms either way, a pair of hops is the two beats.
  for (const [name, throwFx, step, swing] of [["dub", dub, 375, 0.5], ["eco", eco, 500, 0.5], ["pingpong", pingpong, 500, 1.6]]) {
    for (const [i, gap] of throwFx.spacingMs.entries()) near(gap, step, swing, `${name} repeat ${i + 2} after repeat ${i + 1}`)
    near(throwFx.driftMs, 0, 2, `${name}: the last repeat against the first one's grid`)
    near(throwFx.firstRepeatAfterMs, step, 6, `${name} first repeat after the stroke`)
  }
  for (const [i, step] of dub.stepDb.slice(0, 4).entries()) near(step, db(0.62), 1, `dub decay into repeat ${i + 2}`)
  near(dub.stepDb[4], db(0.62 * 0.4), 1.5, "dub ducks under the returning voice (repeat 6)")
  near(dub.stepDb[5], db(0.62), 1, "dub keeps decaying while ducked")
  near(dub.cancelledBlockMs, 8_000, 0, "dub: the hand opened a sixteen-beat block")
  assert.ok(dub.cancelledFirstRepeatDb < -60, `cancelling the send changed the captured repeat by ${dub.cancelledFirstRepeatDb} dB`)
  assert.ok(dub.afterCancelledTailDb < -70, `after the cancelled Dub rang out the dry note differed by ${dub.afterCancelledTailDb} dB`)
  assert.equal(report.loopClimb.startMs, 1000, "the hand climb starts on the loop boundary")
  assert.ok(report.loopClimb.dry < 1 && report.loopClimb.peak < 1, `loop climb peaks: ${JSON.stringify(report.loopClimb)}`)
  assert.ok(report.loopClimb.after < -70, "the dry loop returns unchanged")
  near(report.subida.endMs, 3_000, 0, "Subida lands on the chosen downbeat")
  assert.ok(report.subida.thinDb < -8, `Subida thinned the band by ${report.subida.thinDb} dB`)
  assert.equal(report.subida.overs, 0, "releasing Subida must not overload the downbeat")
  assert.ok(report.subida.last10msDb < -20, "the band stays thin right up to the marked beat")
  near(report.subida.first10msDb, 0, 1.5, "Subida keeps the first 10 ms of the downbeat, dB")
  assert.ok(report.subida.cancelledDb < -70, "cancelling restores the dry deck through the original downbeat")
  near(report.subida.attackDb, 0, 1.5, "Subida downbeat against the dry attack, dB")
  assert.ok(report.subida.heldDb < -70, `Subida changed the DJ’s closed filter by ${report.subida.heldDb} dB`)
  assert.ok(report.subida.afterDb < -60, `Subida's released deck differs from dry by ${report.subida.afterDb} dB`)
  const hotClimb = report.hotClimb
  assert.deepEqual([hotClimb.startMs, hotClimb.endMs], [1000, 3000], "the hot climb is the hand's four beats")
  assert.ok(hotClimb.dryPeak < 0.98, `the hot record alone peaks at ${hotClimb.dryPeak}`)
  assert.ok(hotClimb.peak <= 0.98 && hotClimb.first15msPeak <= 0.98, `Subida lifted a hot record's peak over the headroom ceiling: ${JSON.stringify(hotClimb)}`)
  assert.ok(hotClimb.afterDb < -70, `the hot record after its climb landed differs from dry by ${hotClimb.afterDb} dB`)
  assert.ok(hotClimb.quietPeak < 0.8 && hotClimb.quietLinearDb < -100, `the headroom touched a quiet climb: ${JSON.stringify(hotClimb)}`)
  const {hotDrop} = report
  assert.ok(hotDrop.peak <= 0.98 && hotDrop.last15msPeak <= 0.98, `Queda lifted a hot record's peak over the headroom ceiling: ${JSON.stringify(hotDrop)}`)
  assert.ok(hotDrop.afterDb < -70, `the hot record after the Queda differs from dry by ${hotDrop.afterDb} dB`)
  for (const [chop, levels] of Object.entries(report.headroom)) {
    near(db(levels.dryPeak), -2, 1, `${chop}: dry band peak after EQ, dBFS`)
    assert.equal(levels.overs, 0, `Jato + Dub + ${chop}: ${levels.overs} full-scale samples, peak ${db(levels.wetPeak)} dBFS`)
    // The jet covers nearly all of this stretch and alone adds 1.2 dB (jato.loudnessDb above):
    // the Dub over it and the cut under it must not add to that.
    near(levels.wholeDb, 0, 1.5, `Jato + Dub + ${chop}: band level against the dry record, dB`)
    assert.ok(levels.beforeCutDb < 2, `Jato + Dub before the ${chop}: ${levels.beforeCutDb} dB over the record`)
  }
  // Queda do grave: one bar; under 150 Hz the record is 20 dB down or more all through it while
  // the rest is untouched; the record's own samples up to the bar and again from the "one".
  const {queda, reverso, phaser, tremolo, stack} = report
  near(queda.beats, 4, 0, "queda: one bar")
  for (const [i, bands] of queda.inside.entries()) {
    assert.ok(bands.lowDb < -20 && bands.at150Db < -20, `queda, window ${i}: the lows are ${bands.lowDb} dB (30-150 Hz), ${bands.at150Db} dB at 150 Hz`)
    near(bands.midDb, 0, 0.5, `queda, window ${i}: 600 Hz-2 kHz`)
    near(bands.highDb, 0, 0.5, `queda, window ${i}: 2-8 kHz`)
  }
  assert.ok(queda.firstChangedMs >= 0 && queda.firstChangedMs < 1, `queda starts on the bar's downbeat: ${queda.firstChangedMs} ms`)
  assert.ok(queda.lastChangedMs <= 0.05 && queda.lastChangedMs > -1, `queda's last changed sample against the one: ${queda.lastChangedMs} ms`)
  assert.ok(queda.beforeDb < -100 && queda.afterDb < -100 && queda.oneDb < -100, `queda leaves the record's own samples outside its bar: ${JSON.stringify(queda)}`)
  near(queda.first10msDb, 0, 1, "queda: the first 10 ms of the one against the record, dB")
  near(queda.attackDb, 0, 1, "queda: the kick on the one against the record, dB")
  assert.ok(queda.lowsInBarDb < -3, `queda takes the band's lows: ${queda.lowsInBarDb} dB over the bar`)
  for (const edge of ["stepAtStart", "stepAtOne"]) assert.ok(queda[edge] <= 1.2, `queda ${edge}: ${queda[edge]} times the record's own largest step (a click)`)
  assert.equal(queda.overs, 0, "queda: full-scale samples")
  assert.ok(queda.wetPeak <= queda.dryPeak * 1.06, `queda: peak ${queda.wetPeak} against the record's ${queda.dryPeak}`)
  assert.ok(queda.cancelAfter50msDb < -60, `queda cancelled mid-bar: ${queda.cancelAfter50msDb} dB`)

  // Eco reverso: a second of swell that is loudest in its last 10 ms and silent from the word on.
  near(reverso.startMs, 1_000, 0, "reverso starts where it was planned")
  near(reverso.endMs, 2_000, 0, "reverso ends on the line")
  assert.ok(reverso.peakBeforeLineMs >= 3 && reverso.peakBeforeLineMs <= 12, `reverso's loudest 10 ms are centred ${reverso.peakBeforeLineMs} ms before the line`)
  assert.ok(reverso.endsBeforeLineMs >= 0 && reverso.endsBeforeLineMs < 1, `reverso's last sample: ${reverso.endsBeforeLineMs} ms before the line`)
  assert.ok(reverso.startsAfterBlockStartMs >= 0, `reverso's first sample: ${reverso.startsAfterBlockStartMs} ms after its start`)
  assert.ok(reverso.afterLineRms < 1e-6 && reverso.beforeBlockRms < 1e-6, `reverso is silent outside its swell: ${reverso.beforeBlockRms}, ${reverso.afterLineRms}`)
  assert.ok(reverso.riseDb > 25, `reverso rises ${reverso.riseDb} dB from its first tenth to its last`)
  for (const [i, level] of reverso.tenthsDb.entries()) assert.ok(i === 0 || level > reverso.tenthsDb[i - 1], `reverso tenth ${i}: ${reverso.tenthsDb}`)
  assert.ok(reverso.loudest10msVsWordDb < -6 && reverso.peakVsWordPeakDb < -6, `reverso stays under the word: ${reverso.loudest10msVsWordDb} dB, peak ${reverso.peakVsWordPeakDb} dB`)
  assert.ok(reverso.swellVoiceBandShareDb > reverso.wordVoiceBandShareDb + 6, `reverso is the voice band: ${reverso.swellVoiceBandShareDb} dB against the word's ${reverso.wordVoiceBandShareDb} dB`)
  assert.ok(reverso.lastStep < 0.01, `reverso ends without a step: ${reverso.lastStep}`)
  assert.equal(reverso.overs, 0, "reverso: full-scale samples")
  assert.ok(reverso.cancelAfter60msRms < 1e-5, `reverso cancelled while rising: ${reverso.cancelAfter60msRms}`)

  // Phaser: the notches follow the planned sweep up and back, deep, never louder than the record
  // at any frequency, the lows left alone, the level within a dB and nothing after the block.
  near(phaser.cycles, 1, 0, "phaser: one sweep over eight beats")
  for (const point of phaser.sweep) {
    near(point.centreHz / point.plannedHz, 1, 0.2, `phaser notches at ${point.part * 100}% of the block: ${point.centreHz} Hz, planned ${point.plannedHz}`)
    assert.ok(point.highestDb < 0.5, `phaser at ${point.part * 100}%: ${point.highestDb} dB over the record somewhere`)
    assert.ok(point.bassDb > -1, `phaser at ${point.part * 100}%: 40-120 Hz ${point.bassDb} dB`)
    if (point.part <= 0.75) assert.ok(point.deepestDb < -12, `phaser at ${point.part * 100}%: deepest third of an octave ${point.deepestDb} dB`)
  }
  const centre = part => phaser.sweep.find(point => point.part === part).centreHz
  assert.ok(centre(0.5) > 3 * centre(0.1), `phaser notches move: ${centre(0.1)} Hz to ${centre(0.5)} Hz`)
  for (const part of [0.1, 0.25, 0.4]) near(centre(1 - part) / centre(part), 1, 0.05, `phaser comes back the way it went, ${part * 100}%`)
  near(phaser.noiseLevelDb, 0, 1, "phaser: noise level against the record, dB")
  near(phaser.bandLevelDb, 0, 1, "phaser: band level against the record, dB")
  assert.equal(phaser.overs, 0, "phaser: full-scale samples")
  assert.ok(phaser.wetPeak <= phaser.dryPeak * 1.06, `phaser: peak ${phaser.wetPeak} against the record's ${phaser.dryPeak}`)
  assert.ok(phaser.beforeDb < -100 && phaser.afterDb < -60 && phaser.bandAfterDb < -60, `phaser ends with its block: ${phaser.afterDb} dB, ${phaser.bandAfterDb} dB`)
  near(phaser.end.send, 0, 0.001, "phaser: send at the end")
  assert.ok(phaser.cancelAfter100msDb < -60, `phaser cancelled: ${phaser.cancelAfter100msDb} dB`)

  // Tremolo: an eighth at the record's tempo, 35% down half way, whole on every eighth and on the one.
  near(tremolo.beats, 8, 0, "tremolo block, beats")
  near(tremolo.stepMs, 250, 0, "tremolo: an eighth at 120 BPM")
  for (const [i, dip] of tremolo.dips.entries()) {
    assert.ok(1 - dip >= 0.30 && 1 - dip <= 0.40, `tremolo depth in eighth ${i}: ${Math.round((1 - dip) * 100)}%`)
    near(tremolo.dipAtMs[i], 125, 1, `tremolo: eighth ${i} is lowest half way, ms`)
    assert.ok(tremolo.onEighth[i] > 0.995, `tremolo is whole on eighth ${i + 1}: ${tremolo.onEighth[i]}`)
  }
  for (const [i, ms] of tremolo.periodMs.entries()) near(ms, 250, 1, `tremolo period ${i}, ms`)
  assert.ok(tremolo.beforeDb < -100 && tremolo.afterDb < -100, `tremolo leaves the record alone outside its block: ${tremolo.beforeDb}, ${tremolo.afterDb}`)
  near(tremolo.endDry, 1, 0.001, "tremolo: dry at the end")
  assert.ok(tremolo.cancelAtDipAfter50msDb < -40, `tremolo cancelled at its lowest: ${tremolo.cancelAtDipAfter50msDb} dB`)
  near(tremolo.cancelEndDry, 1, 0.01, "tremolo cancelled: dry")
  // Cancelled at its lowest, the level eases back up from there (no step up to the record).
  const eased = tremolo.cancelGains.slice(1)
  assert.ok(eased[0] < 0.7 && eased.at(-1) > 0.99 && eased.every((gain, i) => i === 0 || (gain >= eased[i - 1] && gain - eased[i - 1] < 0.2)),
    `tremolo cancelled at its lowest: ${tremolo.cancelGains}`)

  // The three together on the mastered band: no sample at full scale, and the record whole on the one.
  assert.equal(stack.overs, 0, `Phaser + Queda + Eco reverso: ${stack.overs} full-scale samples, peak ${stack.wetPeak}`)
  assert.ok(stack.wetPeak <= stack.dryPeak * 1.12, `Phaser + Queda + Eco reverso: peak ${stack.wetPeak} against the record's ${stack.dryPeak}`)
  near(stack.beforeQuedaDb, 0, 1, "Phaser under the stack, before the Queda: band level against the record, dB")
  near(stack.attackDb, 0, 1, "Phaser + Queda + Eco reverso: the kick on the one, dB")
  assert.ok(stack.oneDb < -60, `Phaser + Queda + Eco reverso: the record after the one differs by ${stack.oneDb} dB`)
  assert.ok(report.sweptVerse.peak < 1, `Varredura + Dub: peak ${db(report.sweptVerse.peak)} dBFS`)
  near(report.sweptVerse.wholeDb, 0, 1, "Varredura + Dub: whole phrase against dry, dB")
  near(report.sweptVerse.overlapDb, 0, 1, "Varredura + Dub: simultaneous effects against dry, dB")
  const chopped = report.choppedPhaser
  near(chopped.openDb, 0, 0.5, "Phaser + Tremolo: open stroke, dB")
  assert.ok(chopped.holeDb < -2 && chopped.holeDb > -5, `Phaser + Tremolo: pulse ${chopped.holeDb} dB`)
  assert.ok(chopped.cancelDb < -60, `Cancelling both restores the dry passage: ${chopped.cancelDb} dB`)
  assert.ok(chopped.nextDb < -60 && chopped.nextVsDryDb > -30, `Next Tremolo against a fresh passage: ${JSON.stringify(chopped)}`)
  near(report.versePeak.dry, 0.995, 0.001, "hot dry reference at the deck output")
  assert.ok(report.versePeak.mix < 1, "the parallel room on a hot master stays below full scale: " + JSON.stringify(report.versePeak))
  assert.ok(report.roomPeak.mix < 1 && report.roomPeak.afterDb < -70,
    "the plain Salão on a hot master stays below full scale and lets the record go: " + JSON.stringify(report.roomPeak))
  const verseLevels = report.verseRoom
  assert.ok(verseLevels.slice(0, 4).every(level => level > -30 && level < -5), "room across all four verse windows: " + verseLevels)
  assert.ok(verseLevels[4] < -75, "dry chorus after the verse: " + verseLevels)
  for (const [kind, [during, rest, after]] of Object.entries(report.autoRest)) {
    assert.ok(during < -80 && rest > -65 && after < -80, kind + " automatic return in and around the rest: " + [during, rest, after])
  }
  for (const [kind, m] of Object.entries(report.reentryBridge)) {
    assert.equal(m.endMs, 12_900, kind + " handoff ends half a beat after the located voice")
    assert.ok(m.during < -80 && m.before > -75 && m.afterVoice > -55 && m.afterVoice < -12 && m.afterClose < -80,
      kind + " sustained but quiet vocal handoff: " + JSON.stringify(m))
  }
  for (const [kind, m] of Object.entries(report.softEntry)) {
    assert.equal(m.delayMs, 500)
    assert.ok(m.startMs < 11800 && m.earlyDb > -60 && m.earlyDb < -12 &&
      m.restDb < -6 && m.afterVoiceDb < -12 && m.afterClose < -80,
      kind + " quiet early return: " + JSON.stringify(m))
  }
  assert.ok(report.roomEdges.first < report.roomEdges.middle - 9, "Salão blooms gradually: " + JSON.stringify(report.roomEdges))
  assert.ok(report.roomEdges.after < -80 && report.roomEdges.tailMs === 13_250 && report.roomEdges.sameDb < -70, "Salão returns to dry at the measured boundary")
  const horizon = report.horizonte
  assert.ok(horizon.reconstructedPeak < 1 && horizon.reconstructedPeak > .85, JSON.stringify(horizon))
  assert.ok(horizon.midError < 1e-6 && horizon.endError < 1e-6 && horizon.cancelError < 1e-6, JSON.stringify(horizon))
  assert.ok(horizon.highDb > 3 && Math.abs(horizon.lowDb) < 0.2 && horizon.peak < 1, JSON.stringify(horizon))
  const octave=report.oitava
  assert.ok(octave.residual>.04 && octave.peak<1 && octave.octaveDb>octave.fundamentalDb+25 &&
    octave.octaveDb>octave.bassDb+35 && octave.before<-90 && octave.after<-90 && octave.cancel<-90,JSON.stringify(octave))
  const focus=report.foco
  assert.ok(focus.residual>.025 && focus.peak<1 && focus.pitchDb>focus.bassDb+35 &&
    focus.before<-90 && focus.after<-90 && focus.cancel<-90,JSON.stringify(focus))
  const suspension = report.suspensao
  assert.ok(suspension.residual > .03 && suspension.peak < 1, JSON.stringify(suspension))
  assert.ok(suspension.pitchDb > suspension.bassDb + 30 && suspension.before < -90 &&
    suspension.after < -90 && suspension.cancel < -90, JSON.stringify(suspension))
  const warmth = report.calor
  assert.ok(warmth.residual > .001 && warmth.peak < 1, JSON.stringify(warmth))
  assert.ok(warmth.before < -90 && warmth.after < -90 && warmth.cancel < -90, JSON.stringify(warmth))
  const accent = report.acento
  assert.equal(accent.attacks.length,2)
  assert.ok(accent.attacks.every((ms,i)=> Math.abs(ms - [1500,2500][i]) < 35), JSON.stringify(accent))
  assert.ok(accent.lift.every(db=>db > 1) && accent.between < -60 && accent.after < -60 && accent.cancel < -60 && accent.peak < 1, JSON.stringify(accent))
  assert.equal(report.manualHandoff.tailMs, 16_350)
  assert.ok(report.manualHandoff.sameDb < -70, "manual and Auto must sound alike: " + JSON.stringify(report.manualHandoff))
  console.log("fx_remix_sound: every measurement passed")
} finally {
  await browser.close()
}

function db(ratio) {
  return 20 * Math.log10(ratio)
}

// The measurement tool itself must also follow the tracked grid.
await import("./fx_listen_grid.mjs")
