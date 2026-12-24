// A recording's waveform on a canvas, from the levels the server measures (one byte per
// slice). Drawn in the canvas's own text color. A file that cannot be read stays blank.
// `view` is the stretch shown, in fractions of the record; what lies outside it is blank.
export function mountTrackWave(canvas, view = {from: 0, to: 1}) {
  let levels = null, life = null, wanted = null

  function draw() {
    const {clientWidth: w, clientHeight: h} = canvas
    if (!w || !h) return
    const scale = devicePixelRatio || 1, pen = canvas.getContext("2d")
    canvas.width = w * scale
    canvas.height = h * scale
    if (!levels) return
    pen.scale(scale, scale)
    pen.fillStyle = getComputedStyle(canvas).color
    // One bar every 3 px, the loudest slice it covers, against the record's own peak.
    const bars = Math.floor(w / 3), peak = Math.max(1, ...levels)
    const slice = n => Math.floor((view.from + n * (view.to - view.from) / bars) * levels.length)
    for (let n = 0; n < bars; n++) {
      const from = slice(n), to = Math.max(from + 1, slice(n + 1))
      if (from < 0 || from >= levels.length) continue
      const tall = Math.max(1, Math.max(...levels.subarray(from, to)) / peak * h)
      pen.fillRect(n * w / bars, (h - tall) / 2, 2, tall)
    }
  }
  const watch = new ResizeObserver(draw)
  watch.observe(canvas)

  return {
    // Resolves to whether the wave asked for is on the canvas.
    async show(url) {
      if (url === wanted) return levels !== null
      life?.abort()
      life = new AbortController()
      wanted = url
      levels = null
      draw()
      if (!url) return false
      try {
        const answer = await fetch(url, {signal: life.signal})
        const body = answer.ok ? new Uint8Array(await answer.arrayBuffer()) : null
        if (url !== wanted) return false
        levels = body
      } catch { return false }
      draw()
      return levels !== null
    },
    destroy() {
      life?.abort()
      watch.disconnect()
    },
  }
}
