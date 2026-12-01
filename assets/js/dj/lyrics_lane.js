// The lyric band under a deck's zoomed wave: what is sung where the needle drops.
// Lines come from the stored transcription; nothing is transcribed in the browser.

const LAST_LINE_S = 5

// Lines inside the visible window, each cut where the next line starts. `toS` is
// the sung span (what the playhead highlights); the text may run on to `textToS`.
export function visibleLyrics(lines, startS, windowS, posS) {
  const shown = []
  const all = lines || []
  for (let i = 0; i < all.length; i++) {
    const line = all[i]
    const fromS = line.ms / 1000
    const nextS = all[i + 1] ? all[i + 1].ms / 1000 : Infinity
    const endS = line.end_ms != null ? line.end_ms / 1000 : Math.min(nextS, fromS + LAST_LINE_S)
    const toS = Math.min(endS, nextS)
    if (toS <= startS || fromS >= startS + windowS) continue
    shown.push({label: line.label, fromS, toS, textToS: nextS, current: posS >= fromS && posS < toS})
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
