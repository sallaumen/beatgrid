// The records the booth can go on playing with no server: the next passages, as the server
// planned them, and their audio already in this browser.
//
// Every hint names the record it follows, so a hint is found by what is on the floor.
export function createReserve({
  download = src => fetch(src, {priority: "low"}).then(res => {
    if (!res.ok) throw new Error(`reserve fetch failed: ${res.status}`)
    return res.blob()
  }),
  urls = URL, inUse = () => false, onChange = () => {},
} = {}) {
  let hints = [], loading = false, closed = false
  const kept = new Map() // src the server gave → blob URL
  let refused = new Set() // tried in this plan: a missing file must not be asked for in a loop

  // One at a time: the armed record's own download comes first.
  async function fill() {
    if (loading) return
    loading = true
    for (let next; !closed && (next = hints.find(({track}) => !kept.has(track.src) && !refused.has(track.src)));) {
      const {src} = next.track, plan = refused
      try {
        const blob = await download(src)
        if (!closed) kept.set(src, urls.createObjectURL(blob))
      } catch { plan.add(src) }
      if (!closed) onChange()
    }
    loading = false
  }

  // Skips a record whose audio never arrived, and the DJ's second copy of the one on air:
  // found by its source, it would follow itself forever. `count` bounds a set on repeat.
  function* from(id) {
    let at = id
    for (let count = 0; count < hints.length; count++) {
      const hint = hints.find(h => h.source_track_id === at && h.track.id !== at)
      if (!hint) return
      at = hint.track.id
      if (kept.has(hint.track.src)) yield hint
    }
  }

  return {
    set(list) {
      hints = list
      refused = new Set()
      const wanted = new Set(hints.map(({track}) => track.src))
      for (const [src, url] of kept) {
        if (wanted.has(src) || inUse(url)) continue
        kept.delete(src)
        urls.revokeObjectURL(url)
      }
      onChange()
      fill()
    },

    // The passage out of `id`, with audio that needs no server.
    after(id) {
      const [hint] = from(id)
      if (!hint) return null
      const direct = hint.source_track_id === id
      return {
        ...hint,
        source_track_id: id,
        track: {...hint.track, src: kept.get(hint.track.src)},
        // The exit was timed for the skipped record.
        transition: direct ? hint.transition : {type: "crossfade", to_ms: hint.transition?.to_ms ?? null},
      }
    },

    // The browser could not open this copy: skipped like a missing file until the next plan.
    drop(id) {
      const src = hints.find(({track}) => track.id === id)?.track.src
      if (!kept.has(src)) return
      urls.revokeObjectURL(kept.get(src))
      kept.delete(src)
      refused.add(src)
      onChange()
    },

    ahead(id) {
      const records = [...from(id)]
      return {records: records.length, ms: records.reduce((sum, {track}) => sum + (track.duration_ms || 0), 0)}
    },

    destroy() {
      closed = true
      for (const url of kept.values()) urls.revokeObjectURL(url)
      kept.clear()
    },
  }
}
