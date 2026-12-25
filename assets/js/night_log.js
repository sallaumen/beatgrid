// One queue as it stood at the first observed program lead. The id includes
// the slot in a group. A recording can legitimately be in two different slots.
const PREFIX = "beatgrid:after:v1:"
const MAX_RUNS = 6
const LIMIT = 360
const GAP = 60 * 60 * 1000

function initialQueue(setId) {
  const list = document.getElementById("dj-queue-list")
  if (!setId || list?.dataset.setId !== setId) return {name: setId ? "Fila indisponível" : "Sem set", plan: null}
  const name = document.querySelector('#dj-groups[data-active="true"]')?.title ||
    document.getElementById("dj-original-set")?.title || "Fila"
  const rows = list.querySelectorAll("li[data-dj-entry]")
  if (rows.length > LIMIT) return {name, plan: null}
  const plan = Array.from(rows, ({dataset: {trackId, title, artist}}) => ({id: trackId, title, artist}))
  return {name, plan}
}

function local() {
  try { return globalThis.localStorage } catch { return null }
}

function keys(storage) {
  const result = []
  try {
    for (let i = 0; i < storage.length; i++) {
      const key = storage.key(i)
      if (key?.startsWith(PREFIX)) result.push(key)
    }
  } catch { return [] }
  return result
}

function valid(night) {
  const track = t => typeof t?.id === "string" && typeof t.title === "string"
  const stamp = at => Number.isFinite(at) && Math.abs(at) <= 8.64e15
  return stamp(night?.at) && typeof night.name === "string" &&
    Array.isArray(night.plays) && night.plays.length && night.plays.every(t => track(t) && stamp(t.at)) &&
    (night.plan === null || Array.isArray(night.plan) && night.plan.every(track)) &&
    Array.isArray(night.scores) && night.scores.every(s => Number.isFinite(s?.points) && stamp(s.at) &&
      typeof s.where === "string" && typeof s.reason === "string")
}

export function readNights(storage = local()) {
  if (!storage) return []
  const nights = []
  for (const key of keys(storage)) {
    try {
      const night = JSON.parse(storage.getItem(key))
      if (valid(night)) nights.push({...night, key})
    } catch { /* A corrupt night does not hide other nights. */ }
  }
  return nights.sort((a, b) => b.at - a.at)
}

export function forgetNight(key, storage = local()) {
  if (!storage || !key?.startsWith(PREFIX)) return false
  try {
    storage.removeItem(key)
    return true
  } catch { return false }
}

function idle(fn) {
  if (globalThis.requestIdleCallback) requestIdleCallback(fn, {timeout: 2000})
  else setTimeout(fn, 100)
}

// Storage and serialisation run outside the booth's timer and meter callbacks.
// Separate keys keep two open booths from overwriting one another.
export function createNightLog({storage = local(), queue = initialQueue, now = Date.now, defer = idle} = {}) {
  let run, last, dirty = new Set()
  function flush() {
    for (const item of dirty) {
      try {
        // A deleted night must stay deleted even when its booth is still open.
        if (item.saved && !storage.getItem(item.key)) continue
        storage.setItem(item.key, JSON.stringify(item.data))
        if (!item.saved) {
          item.saved = true
          for (const old of readNights(storage).slice(MAX_RUNS)) forgetNight(old.key, storage)
        }
      } catch { /* Quota or access denied. Never interrupt the booth. */ }
    }
    dirty.clear()
  }

  function append(list, value) {
    if (list.length < LIMIT) list.push(value)
    else if (run.data.partial) return
    else run.data.partial = true
    if (!dirty.size) defer(flush)
    dirty.add(run)
  }

  return {
    observe(setId, deck, snap, tracks) {
      const track = tracks[deck]
      if (!storage || !track?.id || !snap[deck]?.playing || snap[deck].trackId !== track.id || snap.breather) return
      const at = now()
      const gap = last && at - last.at >= GAP
      const same = last?.id === track.id && last.deck === deck
      last = {id: track.id, deck, at}
      if (same && !gap) return
      if (!run || run.setId !== setId || gap) {
        run = {key: PREFIX + at + "-" + Math.random().toString(36).slice(2), setId,
          data: {at, ...queue(setId), plays: [], scores: []}}
      }
      const {id, title, artist} = track
      append(run.data.plays, {id, title, artist, at})
    },
    score(setId, lance) {
      if (lance && run && run.setId === setId) {
        const {points, where, reason, at, source} = lance
        append(run.data.scores, {at, points, where, reason: source && source !== "Troca" ? source + " · " + reason : reason})
      }
    },
    flush,
  }
}

export function comparePlan({plan, plays}) {
  const pending = new Map((plan || []).map((t, i) => [t.id, {...t, position: i + 1}]))
  const seen = new Set()
  const rows = plays.map(play => {
    const position = pending.get(play.id)?.position ?? null
    const again = seen.has(play.id)
    pending.delete(play.id)
    seen.add(play.id)
    return {...play, position, again}
  })
  return {rows, missing: [...pending.values()]}
}
