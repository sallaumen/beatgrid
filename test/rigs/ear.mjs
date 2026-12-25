// What reaches the speakers, not how it was asked for: for each deck, `[0]` when silent, else
// [level, record, head ms, rate, bass dB, high-pass Hz, low-pass Hz, echo send].
// The level is the largest product of gains from a sounding source to the destination, without
// the delays: an echo tail is not in it.
export function ear(engine, {ctx, a, b}) {
  const elements = {a, b}, round = x => +x.toFixed(3)
  const path = (node, end, seen = new Set()) => {
    if (node === end) return 1
    if (node.type === "delay" || node.type === "convolver" || seen.has(node)) return 0
    seen.add(node)
    let best = 0
    for (const next of node.outputs) best = Math.max(best, path(next, end, seen))
    seen.delete(node)
    return best * (node.type === "gain" ? Math.abs(node.gain.value) : 1)
  }
  const media = Object.fromEntries(["a", "b"].map(d =>
    [d, [...ctx.nodes].filter(node => node.type === "mediaSource" && node.outputs.has(engine.decks[d].mediaGain))]))
  return () => JSON.stringify(["a", "b"].map(d => {
    const deck = engine.decks[d], el = elements[d], out = path(deck.input, ctx.destination)
    const live = el.paused || el.ended ? [] : [...media[d]]
    for (const source of ctx.sources) {
      if (source.buffer && source.startAt <= ctx.currentTime && source.stopAt > ctx.currentTime) live.push(source)
    }
    const level = out < .0005 ? 0 : out * Math.max(0, ...live.map(source => path(source, deck.input)))
    return level < .001 ? [0] : [round(level), String(deck.trackId).replace(/^.*:/, ""), Math.round(deck.positionMs()), round(deck.playbackRate),
      round(deck.bass.gain.value), Math.round(deck.hpf.frequency.value), Math.round(deck.lpf.frequency.value), round(deck.echoSend.gain.value)]
  }))
}

// The first thing the room would notice, or null. A twentieth of the level, 60 ms of the record,
// 1% of tempo: below that the two are the same to an ear.
export function apart(before, after) {
  for (const d of [0, 1]) {
    const a = before[d], b = after[d], deck = "AB"[d]
    if (Math.max(a[0], b[0]) < .05) continue
    if (!a[0] || !b[0]) return `deck ${deck} ${b[0] ? "sounds" : "is silent"}`
    if (Math.abs(a[0] - b[0]) > .05) return `level of ${deck}`
    if (a[1] !== b[1]) return `record on ${deck}`
    if (Math.abs(a[2] - b[2]) > 60) return `head of ${deck}`
    if (Math.abs(a[3] - b[3]) > .01) return `tempo of ${deck}`
    if (Math.abs(a[4] - b[4]) > 1.5) return `bass of ${deck}`
    for (const f of [5, 6]) if (Math.abs(Math.log2((a[f] + 1) / (b[f] + 1))) > .3) return `filter of ${deck}`
    if (Math.abs(a[7] - b[7]) > .1) return `echo of ${deck}`
  }
  return null
}
