// Reads the waves of the rows near the screen and keeps them while the page lives. A row says
// where its levels are in `data-levels`; the server decodes the whole recording for each.
const READERS = 2
const LOUD = 210 // a level only the most compressed masters pass

const read = new Map()

// The row's levels: undefined until they are read, null when the file has no sound to show.
export const levelsOf = el => read.get(el.dataset.levels)

// The loudest slice between two (fractional) places of the recording, 0..1.
export function loudness(levels, start, stop) {
  const from = Math.min(levels.length - 1, Math.floor(start))
  const to = Math.max(from + 1, Math.floor(stop))
  return Math.min(1, Math.max(...levels.subarray(from, to)) / LOUD) ** .6
}

// `arrived(el, heard)` runs once for each row whose reading ends.
export function mountWaveReader(pane, arrived) {
  const near = new Set(), busy = new Set()
  const life = new AbortController()

  async function next() {
    if (busy.size >= READERS || life.signal.aborted) return
    const el = [...near].find(row => levelsOf(row) === undefined && !busy.has(row.dataset.levels))
    if (!el) return
    const address = el.dataset.levels
    busy.add(address)
    next()
    try {
      const answer = await fetch(address, {signal: life.signal})
      read.set(address, answer.ok ? new Uint8Array(await answer.arrayBuffer()) : null)
      arrived(el, answer.ok)
    } catch { near.delete(el) }
    busy.delete(address)
    next()
  }

  const sight = new IntersectionObserver(entries => {
    for (const {target, isIntersecting} of entries) isIntersecting ? near.add(target) : near.delete(target)
    next()
  }, {root: pane, rootMargin: "200px"})
  // A reading cut by the page's own exit shows as an error in WebKit: end it first.
  window.addEventListener("beforeunload", () => life.abort(), {signal: life.signal})

  return {
    next,
    watch: el => sight.observe(el),
    forget(el) { sight.unobserve(el); near.delete(el) },
    destroy() { life.abort(); sight.disconnect() },
  }
}
