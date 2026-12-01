// The lyric band under a deck's zoomed wave: what is sung where the needle drops.
// Lines come from the stored transcription; nothing is transcribed in the browser.

const LAST_LINE_MS = 5_000

// Where each line is sung, in recording milliseconds: the one reading shared by
// this band, the record map and the one-click throws. `toMs` is the drawn span:
// the recognizer's end (only when it is after the start; five seconds stand in
// otherwise), cut where the next line starts and where the recording ends.
// `endMs`, `voiceEndMs` (where the singer really stops) and `gapMs` (the rest
// after it) are the line's own values, null when missing or unusable.
export function lineSpans(lines, durationMs = Infinity) {
  const timed = (lines || []).filter(line => Number.isFinite(line?.ms))
  return timed.map((line, index) => {
    const fromMs = line.ms
    const nextMs = timed[index + 1]?.ms ?? Infinity
    const endMs = Number.isFinite(line.end_ms) && line.end_ms > fromMs ? line.end_ms : null
    const voiceEndMs = Number.isFinite(line.voice_end_ms) && line.voice_end_ms >= fromMs ? line.voice_end_ms : null
    const gapMs = Number.isFinite(line.gap_ms) && line.gap_ms >= 0 ? line.gap_ms : null
    return {line, index, fromMs, toMs: Math.min(endMs ?? fromMs + LAST_LINE_MS, nextMs, durationMs), nextMs, endMs, voiceEndMs, gapMs}
  })
}

// Lines inside the visible window. `toS` is the sung span (what the playhead
// highlights); the text may run on to `textToS`, where the next line starts.
export function visibleLyrics(lines, startS, windowS, posS) {
  const shown = []
  for (const span of lineSpans(lines)) {
    const fromS = span.fromMs / 1000, toS = span.toMs / 1000
    if (toS <= startS || fromS >= startS + windowS) continue
    shown.push({label: span.line.label, fromS, toS, textToS: span.nextMs / 1000, current: posS >= fromS && posS < toS})
  }
  return shown
}

let family = null

// Paint the band at `top`: a start tick per line and its text clipped to its span.
export function drawLyrics(g, lines, {startS, windowS, posS, pxPerS, top, width, height, ratio}) {
  family ??= (globalThis.document && getComputedStyle(document.body).fontFamily) || "sans-serif"
  g.fillStyle = "rgba(0,0,0,.35)"
  g.fillRect(0, top, width, height)
  g.font = `600 ${10 * ratio}px ${family}`
  g.textBaseline = "middle"
  const pad = 3 * ratio
  for (const line of visibleLyrics(lines, startS, windowS, posS)) {
    const x0 = (line.fromS - startS) * pxPerS
    const x1 = Math.min((line.textToS - startS) * pxPerS, width)
    // DESIGN.md ink ramp: ink for the line being sung, ink-muted for the rest.
    g.fillStyle = line.current ? "#eef0f5" : "#9498a6"
    if (x0 >= 0) g.fillRect(x0, top, ratio, height)
    g.save()
    g.beginPath()
    g.rect(Math.max(x0, 0), top, x1 - Math.max(x0, 0), height)
    g.clip()
    g.fillText(line.label, Math.max(x0, 0) + pad, top + height / 2)
    g.restore()
  }
}
