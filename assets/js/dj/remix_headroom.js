// Remix effects that can boost peaks use this parallel return. The deck's
// direct path stays connected: a zero correction leaves its samples and timing intact.
const KNEE = 0.8, CEILING = 0.98, RANGE = 4, EDGE_S = 0.015
const SEND_SETTLE_S = 0.05 // five time constants of the closing send
let curve

function peakCorrection() {
  // The WaveShaper indexes [-1, 1]. Its input is scaled down so over-range peaks still
  // have a distinct index. Return only the difference from dry, with matched slope at the knee.
  return curve ??= Float32Array.from({length: 4001}, (_, i) => {
    const x = RANGE * (i - 2000) / 2000
    const over = Math.max(0, Math.abs(x) - KNEE), room = CEILING - KNEE
    return Math.sign(x) * (-room * Math.expm1(-over / room) - over)
  })
}

export function createRemixHeadroom(ctx, input, output) {
  let scale, shaper, mix
  let windows = []

  function connect() {
    scale = ctx.createGain()
    scale.gain.value = 1 / RANGE
    shaper = ctx.createWaveShaper()
    shaper.curve = peakCorrection()
    mix = ctx.createGain()
    mix.gain.value = 0
    input.connect(scale)
    scale.connect(shaper)
    shaper.connect(mix)
    mix.connect(output)
  }

  function schedule() {
    const now = ctx.currentTime, gain = mix.gain, current = gain.value
    windows = windows.filter(w => w.end > now)
    const edges = new Set([now + EDGE_S])
    for (const {start, end, closeS} of windows) {
      for (const time of [start, start + EDGE_S, end - closeS, end]) if (time > now) edges.add(time)
    }
    gain.cancelScheduledValues(now)
    gain.setValueAtTime(current, now)
    for (const time of [...edges].sort((a, b) => a - b)) {
      // Overlapping effects share one correction; a ringing Dub keeps its own window.
      const strength = windows.reduce((max, w) => Math.max(max,
        Math.min(1, (time - w.start) / EDGE_S, (w.end - time) / w.closeS)), 0)
      gain.linearRampToValueAtTime(strength, time)
    }
  }

  return {
    // closeS: how long the fade out before `end` takes.
    protect(start, end, tailS = 0, {coverEdges = false, coverStart = coverEdges, closeS = EDGE_S} = {}) {
      if (!mix) connect()
      // A looping filter can peak on the wrap itself. Finish fading in
      // before its first sample and only fade out after its last.
      // A filter switched in at `start` peaks from its first sample: coverStart finishes the
      // fade in before it and still ends on `end`, where the record returns uncorrected.
      const window = {start: coverStart ? start - EDGE_S : start, end: coverEdges ? end + EDGE_S : end, closeS}
      windows.push(window)
      schedule()
      return () => {
        if (!windows.includes(window)) return
        // Closing Dub's send leaves the captured audio in its delay. The last captured
        // samples ring from the cancellation, even if the original block was much longer.
        if (tailS > 0 && ctx.currentTime > start) window.end = Math.min(end, ctx.currentTime + SEND_SETTLE_S + tailS)
        else windows = windows.filter(w => w !== window)
        schedule()
      }
    },
    destroy() {
      if (!mix) return
      input.disconnect(scale)
      scale.disconnect()
      shaper.disconnect()
      mix.disconnect()
      mix = null
      shaper = null
      scale = null
      windows = []
    },
  }
}
