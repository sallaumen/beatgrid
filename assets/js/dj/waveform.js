import {prepareHeadphoneFold} from "./headphone_fold.js"
import {drawLyrics} from "./lyrics_lane.js"

// Serato-style scrolling waveforms for the Discotecagem console.
//
// The audio file is fetched once, decoded off the playback path and reduced to
// a peak envelope (~50 buckets/second). A moving deck draws from that small
// array every frame: the playhead is FIXED at the canvas center and the wave scrolls
// under it — turn the platter and you see exactly where the needle is going.

// Keep the envelope and scratch PCM together. A cached envelope alone would
// leave a revisited deck permanently unable to scratch until a page reload.
const clips = new Map()
// Stereo rehearsal buffers and scratch PCM share the two platter slots.
const MAX_CLIPS = 2
const platterTracks = new Map()

export function retainScratch(platter, trackId) {
  const previous = platterTracks.get(platter)
  if (trackId == null) platterTracks.delete(platter)
  else platterTracks.set(platter, trackId)
  const pending = clips.get(previous)?.loading
  if (pending && previous !== trackId && ![...platterTracks.values()].includes(previous)) {
    clips.delete(previous)
    pending.abort()
  }
}

export function loadPeaks(trackId, src, ctx) {
  let clip = clips.get(trackId)
  clips.delete(trackId)
  if (!clip || clip.failed) {
    clip = {pcm: null, loading: new AbortController()}
    clip.ready = decode(clip, src, ctx).catch(error => {
      if (clips.get(trackId) === clip) clips.set(trackId, {failed: true})
      throw error
    }).finally(() => { clip.loading = null })
  }
  clips.set(trackId, clip)
  if (clips.size > MAX_CLIPS) {
    const mounted = new Set(platterTracks.values())
    for (const id of clips.keys()) {
      if (mounted.has(id)) continue
      clips.delete(id)
      break
    }
  }
  return clip.ready
}

// Only an existing decode may delay a live rate change. Never start a fetch here.
export function pendingAudioDecode(trackId) {
  const clip = clips.get(trackId)
  return clip?.loading ? clip.ready : null
}

export function audioDecodeFailed(trackId) {
  return clips.get(trackId)?.failed === true
}

export function getDeckAudio(trackId) {
  return clips.get(trackId)?.audio || null
}

export function getScratchPcm(trackId) {
  return clips.get(trackId)?.pcm || null
}

// The last sounding stereo bucket is measured once, before any CUE or mixer routing.
export function getRecordedEnding(trackId) {
  return clips.get(trackId)?.recordedEnding ?? null
}

export function getTrackPeak(trackId) {
  return clips.get(trackId)?.peak ?? 0
}

// The decoder runs off the page's thread; what follows it does not. Hand the page back
// every few ms: one long task here lands an effect armed on the other deck late.
const SLICE_MS = 5, BLOCK = 1 << 20
// Not a timer: nested timeouts are clamped to 4 ms.
const turn = () => new Promise(resolve => {
  const {port1, port2} = new MessageChannel()
  port1.onmessage = () => { port1.close(); resolve() }
  port2.postMessage(null)
})

function pacer(signal) {
  let since = performance.now()
  return async () => {
    if (performance.now() - since < SLICE_MS) return
    await turn()
    signal.throwIfAborted()
    since = performance.now()
  }
}

function foldBlock(pcm, left, right, from, to, share, step) {
  for (let i = from; i < to; i++, share += step) {
    pcm[i] = left[i] * (1 - Math.abs(share)) + right[i] * share
  }
  return share
}

// The scratch head reads mono. Use the same phase-safe balance heard in one ear.
async function scratchSamples(audio, left, right, rest) {
  if (audio.numberOfChannels === 1) return left.slice()
  const points = prepareHeadphoneFold(audio, left, right)
  if (left.length > BLOCK) await rest()
  const pcm = new Float32Array(left.length)
  let start = 0
  for (let p = 0; p < points.length; p++) {
    const next = points[p + 1]
    const end = next ? Math.round(next.time * audio.sampleRate) : pcm.length
    let share = points[p].share
    const step = next && end > start ? (next.share - share) / (end - start) : 0
    for (let from = start; from < end; from += BLOCK) {
      share = foldBlock(pcm, left, right, from, Math.min(end, from + BLOCK), share, step)
      if (from + BLOCK < end) await rest()
    }
    start = end
  }
  return pcm
}

// Reuse the 20 ms stereo peaks. Require a sustained fall across two windows,
// then veto a returning accent in either channel. Do this once per decode.
function fadesAtEnd(peaks, bps) {
  if (peaks.length < 16 * bps) return false
  const rms = values => Math.sqrt(values.reduce((sum, x) => sum + x*x, 0) / values.length)
  const body = rms(peaks.subarray(-16 * bps, -10 * bps))
  const middle = rms(peaks.subarray(-10 * bps, -5 * bps))
  const tail = peaks.subarray(-5 * bps)
  if (!(body > .03 && middle < body * .6 && rms(tail) < middle * .5)) return false
  if (tail.some(x => x > body * .8)) return false
  for (let i = 0; i < tail.length; i += bps) {
    const level = rms(tail.subarray(i, i + bps))
    if (!(level > .0001 && level < body * .25)) return false
  }
  return true
}

async function decode(clip, src, ctx) {
  const {signal} = clip.loading
  const res = await fetch(src, {signal})
  if (!res.ok) throw new Error(`audio fetch failed: ${res.status}`)
  const buf = await res.arrayBuffer()
  signal.throwIfAborted()
  const audio = await ctx.decodeAudioData(buf)
  // A running decoder cannot be aborted, but an abandoned buffer needs no scratch copy.
  signal.throwIfAborted()
  const ch0 = audio.getChannelData(0)
  const ch1 = audio.numberOfChannels > 1 ? audio.getChannelData(1) : ch0
  const rest = pacer(signal)

  const pcm = await scratchSamples(audio, ch0, ch1, rest)

  const bps = 50, every = Math.ceil(BLOCK * bps / audio.sampleRate)
  const total = Math.ceil(audio.duration * bps)
  const peaks = new Float32Array(total)
  let peak = 0, firstSoundS = null, lastSoundS = 0
  for (let i = 0; i < total; i++) {
    const start = Math.ceil(i * audio.sampleRate / bps)
    const end = Math.min(Math.ceil((i + 1) * audio.sampleRate / bps), ch0.length)
    const max = bucketPeak(ch0, ch1, start, end)
    peaks[i] = max
    if (max > 0.0001) { // −80 dBFS in either channel, round outwards
      firstSoundS ??= start / audio.sampleRate
      lastSoundS = end / audio.sampleRate
    }
    peak = Math.max(peak, max)
    if (i % every === every - 1) await rest()
  }

  // Publish the record whole: a reader never sees the buffer without its scratch copy.
  clip.audio = audio
  clip.pcm = pcm
  clip.peak = peak
  if (lastSoundS && audio.numberOfChannels <= 2 && ch0.length === ch1.length &&
      Math.abs(ch0.length - audio.duration * audio.sampleRate) <= 1) {
    clip.recordedEnding = {durationS: audio.duration, firstSoundS, lastSoundS, fades: fadesAtEnd(peaks, bps)}
  }
  return {peaks, bps, durationS: audio.duration, sampleRate: audio.sampleRate}
}

function bucketPeak(ch0, ch1, start, end) {
  let max = 0
  for (let j = start; j < end; j++) {
    const a = Math.abs(ch0[j])
    if (a > max) max = a
    const b = Math.abs(ch1[j])
    if (b > max) max = b
  }
  return max
}

const MARKER_COLORS = {cue: "#ffb020", intro: "#5ad1a0", outro: "#ff5d6c"}

// A stopped deck keeps its canvas while the other platter scrolls. Marker edits
// replace the list; loopState returns a new object, so compare its visible bounds.
export function mountDeckWave(canvas, deck, seekTo) {
  let parked = null
  let frame, displayedLoad, pending
  const events = new AbortController()
  const options = {signal: events.signal}
  const cancel = () => { pending = null }
  function invalidate() {
    parked = null
    frame = null
    cancel()
  }
  canvas.addEventListener("contextrestored", invalidate, options)

  // The wave keeps moving between press and click. Pick the sample shown
  // under the pointer now, but only seek after a completed click on this load.
  canvas.addEventListener("pointerdown", event => {
    cancel()
    if (event.button !== 0 || event.isPrimary === false || !frame?.entry || displayedLoad !== deck.loadToken) return
    const {left, width} = canvas.getBoundingClientRect()
    const offset = (event.clientX - left) / width - 0.5
    const seconds = frame.posS + offset * frame.windowS
    // Empty margins before the intro and after the ending are not audio.
    if (seconds >= 0 && seconds < frame.entry.durationS) {
      pending = {load: displayedLoad, ms: seconds * 1000}
    }
  }, options)
  canvas.addEventListener("pointercancel", cancel, options)
  canvas.addEventListener("click", () => {
    const target = pending
    cancel()
    if (target && target.load === deck.loadToken) seekTo(target.ms)
  }, options)

  function resize(pixelRatio) {
    const width = Math.floor(canvas.clientWidth * pixelRatio)
    const height = Math.floor(canvas.clientHeight * pixelRatio)
    if (canvas.width === width && canvas.height === height) return
    canvas.width = width
    canvas.height = height
    invalidate()
  }

  function draw(state) {
    frame = state
    displayedLoad = deck.loadToken
    const loop = state.loop?.on ? state.loop : null
    const picture = state.playing ? null : [state.entry, state.posS, state.windowS, state.bpm,
      state.gridPhaseMs, state.markers, state.launchMs, state.reviewMs, loop?.startMs, loop?.endMs, state.fireMs, state.accent, state.label,
      JSON.stringify(state.throwShapes || []), state.suggestions, JSON.stringify(state.roteiro || []),
      state.lyrics, state.lyricsBand]
    if (picture && parked && picture.every((value, i) => value === parked[i])) return
    drawWave(canvas, state)
    parked = picture
  }

  return {draw, resize, destroy() { events.abort(); invalidate() }}
}

// Draw one deck's lane. `state`:
//   posS, playing, accent, entry (from loadPeaks) | null,
//   windowS (visible seconds), bpm (beat grid), gridPhaseMs,
//   markers [{ms,type}], loop {on,startMs,endMs}, label,
//   lyrics [{ms,end_ms,label}], lyricsBand — when either deck has lyrics both lanes
//   reserve the text band, so the two waves keep one amplitude scale
export function drawWave(canvas, state) {
  const w = canvas.width
  const h = canvas.height
  if (!w || !h) return
  const g = canvas.getContext("2d")
  g.clearRect(0, 0, w, h)

  const {entry} = state
  if (!entry) {
    g.fillStyle = "rgba(255,255,255,.25)"
    g.font = `${10 * (window.devicePixelRatio || 1)}px monospace`
    g.textBaseline = "middle"
    g.fillText(state.label || "", 8, h / 2)
    return
  }

  const {peaks, bps} = entry
  const windowS = state.windowS || 16
  const pxPerS = w / windowS
  const startS = state.posS - windowS / 2
  const ratio = globalThis.devicePixelRatio || 1
  const band = (state.lyricsBand ?? state.lyrics?.length) ? Math.min(13 * ratio, h / 3) : 0
  const waveH = h - band
  const mid = waveH / 2

  // beat grid from the effective tempo — a ruler, not a true beatgrid
  if (state.bpm) {
    const beatS = 60 / state.bpm
    const phaseS = (state.gridPhaseMs || 0) / 1000
    let k = Math.ceil((startS - phaseS) / beatS)
    g.strokeStyle = "rgba(255,255,255,.07)"
    g.lineWidth = 1
    for (; ; k++) {
      const t = phaseS + k * beatS
      if (t > startS + windowS) break
      const x = (t - startS) * pxPerS
      g.beginPath()
      g.moveTo(x, 0)
      g.lineTo(x, h)
      g.stroke()
    }
  }

  // the envelope, past dimmer than future — two passes so fillStyle changes
  // twice per frame, not once per column (canvas rect batching survives)
  const drawColumns = (x0, x1) => {
    for (let x = Math.max(Math.floor(x0), 0); x < Math.min(x1, w); x++) {
      const t = startS + x / pxPerS
      if (t < 0 || t > entry.durationS) continue
      const amp = peaks[Math.floor(t * bps)] || 0
      const y = Math.max(amp * (mid - 2), 1)
      g.fillRect(x, mid - y, 1, y * 2)
    }
  }
  const splitX = (state.posS - startS) * pxPerS
  g.fillStyle = `${state.accent}55`
  drawColumns(0, splitX)
  g.fillStyle = state.accent
  drawColumns(splitX, w)

  // loop region
  if (state.loop && state.loop.on && state.loop.endMs != null) {
    const x1 = (state.loop.startMs / 1000 - startS) * pxPerS
    const x2 = (state.loop.endMs / 1000 - startS) * pxPerS
    if (x2 > 0 && x1 < w) {
      g.fillStyle = "rgba(90,209,160,.18)"
      g.fillRect(Math.max(x1, 0), 0, Math.min(x2, w) - Math.max(x1, 0), h)
      g.strokeStyle = "rgba(90,209,160,.8)"
      for (const x of [x1, x2]) {
        if (x < 0 || x > w) continue
        g.beginPath()
        g.moveTo(x, 0)
        g.lineTo(x, h)
        g.stroke()
      }
    }
  }

  // Source coordinates stay intact: the shaded pre-roll remains seekable.
  if (state.launchMs > 0) {
    const left = Math.max(0, -startS * pxPerS)
    const right = (state.launchMs / 1000 - startS) * pxPerS
    if (right > left && left < w) {
      g.fillStyle = "rgba(0,0,0,.58)"
      g.fillRect(left, 0, Math.min(w, right) - left, waveH)
      g.fillStyle = MARKER_COLORS.intro
      g.fillRect(right - ratio, 0, 2 * ratio, waveH)
    }
  }

  drawThrows(g, state.throwShapes, {startS, pxPerS, w, waveH})
  drawSuggestions(g, state.suggestions, {startS, pxPerS, w, waveH})
  drawRoteiro(g, state.roteiro, {startS, pxPerS, w, waveH, ratio})

  // cue markers
  for (const m of state.markers || []) {
    const x = (m.ms / 1000 - startS) * pxPerS
    if (x < 0 || x > w) continue
    if (m.type === "intro" && m.ms === state.reviewMs && m.source === "auto") {
      g.fillStyle = MARKER_COLORS.cue
      for (let y = 0; y < h; y += 6 * ratio) g.fillRect(x - ratio, y, 2 * ratio, 3 * ratio)
      continue
    }
    g.fillStyle = MARKER_COLORS[m.type] || MARKER_COLORS.cue
    g.fillRect(x - 1, 0, 2, h)
    g.beginPath()
    g.moveTo(x - 4, 0)
    g.lineTo(x + 4, 0)
    g.lineTo(x, 6)
    g.closePath()
    g.fill()
  }

  // the AUTO fire point — where the next transition takes over (flag at the
  // bottom so it never collides with the cue-marker flags at the top)
  if (state.fireMs != null) {
    const x = (state.fireMs / 1000 - startS) * pxPerS
    if (x >= 0 && x <= w) {
      g.fillStyle = "#ff9f2e"
      g.fillRect(x - 1, 0, 2, h)
      g.beginPath()
      g.moveTo(x - 5, waveH)
      g.lineTo(x + 5, waveH)
      g.lineTo(x, waveH - 7)
      g.closePath()
      g.fill()
    }
  }

  if (band) {
    drawLyrics(g, state.lyrics, {startS, windowS, posS: state.posS, pxPerS, top: waveH, width: w, height: band, ratio})
  }

  // fixed playhead at center
  g.fillStyle = state.playing ? "#ffffff" : "rgba(255,255,255,.6)"
  g.fillRect(w / 2 - 1, 0, 2, h)
}

// One-click effects drawn from the engine's plan (fx_visuals.js throwShapes):
// the word, each echo repeat as tall as it is loud, the duck, the room's fade,
// the radio's shutters and the beat it opens on.
function drawThrows(g, shapes, {startS, pxPerS, w, waveH}) {
  const x = ms => (ms / 1000 - startS) * pxPerS
  const visible = (a, b) => b >= 0 && a <= w
  g.save()
  for (const shape of shapes || []) {
    g.globalAlpha = 1
    g.setLineDash([])
    g.fillStyle = g.strokeStyle = shape.colour
    if (shape.role === "effected") {
      // The record with the effect, mirrored like the wave it is drawn over.
      const mid = waveH / 2
      g.globalAlpha = .9
      g.lineWidth = 1.5
      if (shape.dashed) g.setLineDash([4, 3])
      for (const side of [-1, 1]) {
        g.beginPath()
        shape.values.forEach((amp, i) => {
          const px = x(shape.fromMs + i * shape.binMs), py = mid + side * Math.max(amp * (mid - 2), 1)
          if (i === 0) g.moveTo(px, py)
          else g.lineTo(px, py)
        })
        g.stroke()
      }
    } else if (shape.role === "word" || shape.role === "repeat") {
      const x1 = x(shape.fromMs), x2 = x(shape.toMs)
      if (!visible(x1, x2)) continue
      const y1 = shape.top * waveH, y2 = shape.bottom * waveH
      if (shape.role === "word" && shape.fadeFromMs != null) {
        // The send's own envelope: held, then the same equal-power fall the engine schedules.
        const xf = Math.min(Math.max(x(shape.fadeFromMs), x1), x2)
        g.globalAlpha = shape.alpha
        g.beginPath()
        g.moveTo(x1, y2)
        g.lineTo(x1, y1)
        for (let i = 0; i <= 8; i++) g.lineTo(xf + (x2 - xf) * i / 8, y2 - (y2 - y1) * Math.cos(i / 8 * Math.PI / 2))
        g.closePath()
        g.fill()
        g.globalAlpha = .85
        g.fillRect(x1, 0, Math.max(xf - x1, 1), 2)
        continue
      }
      if (shape.outline) {
        g.globalAlpha = shape.alpha
        if (shape.dashed) g.setLineDash([3, 3])
        g.strokeRect(x1 + .5, y1 + .5, Math.max(x2 - x1 - 1, 1), y2 - y1 - 1)
      } else {
        g.globalAlpha = shape.alpha
        g.fillRect(x1, y1, Math.max(x2 - x1, 1), y2 - y1)
      }
      if (shape.role === "word") {
        g.globalAlpha = .85
        g.fillRect(x1, 0, Math.max(x2 - x1, 1), 2)
      }
    } else if (shape.role === "duck" || shape.role === "open") {
      const at = x(shape.atMs)
      if (at < 0 || at > w) continue
      g.globalAlpha = shape.role === "duck" ? .55 : .9
      if (shape.role === "duck") g.setLineDash([2, 3])
      g.lineWidth = shape.role === "duck" ? 1 : 2
      g.beginPath()
      g.moveTo(at, 0)
      g.lineTo(at, waveH)
      g.stroke()
    } else if (shape.role === "room") {
      const x1 = x(shape.fromMs), x2 = x(shape.toMs)
      if (!visible(x1, x2)) continue
      const y2 = shape.bottom * waveH
      if (shape.outline) {
        g.globalAlpha = .45
        g.setLineDash([3, 3])
        g.strokeRect(x1 + .5, .5, Math.max(x2 - x1 - 1, 1), y2 - 1)
      } else {
        const fade = g.createLinearGradient(x1, 0, x2, 0)
        fade.addColorStop(0, shape.colour)
        fade.addColorStop(1, "transparent")
        g.globalAlpha = .34
        g.fillStyle = fade
        g.fillRect(x1, 0, x2 - x1, y2)
      }
    } else if (shape.role === "shutter") {
      const x1 = x(shape.fromMs), xc = x(shape.closedMs), x2 = x(shape.toMs)
      if (!visible(x1, x2)) continue
      const depth = waveH * .3
      for (const [edge, sign] of [[0, 1], [waveH, -1]]) {
        const inner = edge + sign * depth
        if (!shape.armed) {
          g.globalAlpha = .82
          g.fillStyle = "#0d0e14"
          g.beginPath()
          g.moveTo(x1, edge)
          g.lineTo(xc, inner)
          g.lineTo(x2, inner)
          g.lineTo(x2, edge)
          g.closePath()
          g.fill()
        }
        g.globalAlpha = .7
        g.strokeStyle = "#ffb020"
        if (shape.armed) g.setLineDash([3, 3])
        g.lineWidth = 1
        g.beginPath()
        g.moveTo(x1, edge)
        g.lineTo(xc, inner)
        g.lineTo(x2, inner)
        g.stroke()
      }
    }
  }
  g.restore()
}

// Line ends whose rest holds a repeat: small open diamonds above the lyric band.
// Auto's roteiro (fx_roteiro.js): what is coming, named where it lands. The voice layer
// writes its name over the wave at the word; the band layer draws its run along the
// foot (the climb, the radio) with its name at the start. A move sounding now is lit.
// The canvas is in device pixels: every size here is CSS px times `ratio`.
const VOICE_INK = "#ffb020" // --amber
const BAND_INK = "#c4c7d0" // --text-secondary
const PLATE_INK = "#0b0c10" // --bg-base
export function drawRoteiro(g, moves, {startS, pxPerS, w, waveH, ratio = 1}) {
  if (!moves?.length) return
  const x = ms => (ms / 1000 - startS) * pxPerS
  const px = n => n * ratio
  g.save()
  g.font = `600 ${px(10)}px 'Space Grotesk', system-ui, sans-serif`
  g.textBaseline = "top"
  for (const move of moves) {
    const land = x(move.landMs), from = x(move.fromMs)
    if (land < -px(60) || from > w + px(4)) continue
    const ink = move.layer === "banda" ? BAND_INK : VOICE_INK
    const label = move.name
    const width = g.measureText(label).width + px(8)
    if (move.layer === "banda") {
      const y = waveH - px(3)
      g.globalAlpha = move.lit ? 1 : .6
      g.strokeStyle = ink
      g.lineWidth = px(2)
      g.setLineDash(move.lit ? [] : [px(4), px(3)])
      g.beginPath()
      g.moveTo(Math.max(from, 0), y)
      g.lineTo(land, y)
      g.stroke()
      g.setLineDash([])
      g.fillStyle = ink
      g.fillText(label, Math.max(from, px(2)), waveH - px(17))
      continue
    }
    const left = Math.min(Math.max(land - width / 2, 0), w - width)
    if (move.lit) {
      // The pedal on: the name in a lit plate, read at a glance while it sounds.
      g.globalAlpha = .95
      g.fillStyle = ink
      g.fillRect(left, px(3), width, px(14))
      g.fillStyle = PLATE_INK
    } else {
      g.globalAlpha = .75
      g.fillStyle = ink
      g.fillRect(land - px(.5), px(3), px(1), px(16))
    }
    g.fillText(label, left + px(4), px(5))
  }
  g.restore()
}

function drawSuggestions(g, marks, {startS, pxPerS, w, waveH}) {
  if (!marks?.length) return
  g.save()
  g.strokeStyle = "rgba(255,176,32,.55)"
  g.lineWidth = 1
  for (const mark of marks) {
    const at = (mark.atMs / 1000 - startS) * pxPerS
    if (at < -4 || at > w + 4) continue
    const y = waveH - 7
    g.beginPath()
    g.moveTo(at, y - 4)
    g.lineTo(at + 4, y)
    g.lineTo(at, y + 4)
    g.lineTo(at - 4, y)
    g.closePath()
    // A rest Auto may take, with Auto on: a solid lamp, not just an outline.
    if (mark.auto) {
      g.fillStyle = "#ffb020"
      g.fill()
    }
    g.stroke()
  }
  g.restore()
}
