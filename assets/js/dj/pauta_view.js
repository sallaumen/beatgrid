// The pauta under a deck's pads: the roteiro sliding toward the needle, in two lanes
// (VOZ, BANDA), read like a pedal score. Each move is a button: tapping takes it out of
// the roteiro (or puts it back) before Auto gets there. Above the lanes, standing still,
// the next move with its count and the line it lands on. The booth's frame loop calls
// paint(positionMs).

import {PAUTA} from "./fx_roteiro.js"
import {clock} from "./one_click_fx.js"

const GAP_PX = 4 // the least air between two chips that share a row
export const VOICE_ROWS = 2
export const BAND_ROWS = 2 // a remix bed and the chop into its downbeat sound together
const BAND_ROW_PX = 14 // the least a band row needs for its name
const CHIP_CHROME_PX = 24 // a band chip's padding (2 × 5 px), border (2 px) and its two column gaps (2 × 4 px), with a margin

const INTO_TURN = Object.freeze(["subida", "repete"]) // band moves that run into a section's "one"
const tempos = n => `${n} ${n === 1 ? "tempo" : "tempos"}`

// Beats until a move starts sounding: a voice move on its word, a band move where its run begins.
export function startsIn(item, playhead) {
  if (item.layer !== "banda") return item.beatsLeft
  return Math.max(0, Math.round((item.x0 - playhead) * (PAUTA.behind + PAUTA.ahead)))
}

const when = beats => beats === 0 ? "agora" : `em ${tempos(beats)}`

const firstLater = (items, layer) => items.filter(item => item.layer === layer && item.state === "later")
  .sort((a, b) => a.x1 - b.x1)[0]

// A chip's second line: its state when it has one to tell, else the line it lands on.
const STATE_TEXT = {armed: "armado", on: "soando", skipped: "fora do roteiro"}

// A voice chip's width: a share of its lane, so two rows of them hold a busy Alta.
export function chipWidth(laneWidth) {
  return Math.round(Math.max(84, Math.min(112, laneWidth * 0.31)))
}

// Where a move's left edge sits in its lane, in px. Behind the needle the lane is to
// scale; ahead of it the 16 beats are squeezed into what a whole chip leaves free, so a
// chip is never cut at the right edge and still meets the needle exactly on its word.
export function chipLeft(x, laneWidth, chip, playhead) {
  if (x <= playhead) return Math.max(0, x) * laneWidth
  const needle = playhead * laneWidth
  return needle + (Math.min(1, x) - playhead) / (1 - playhead) * Math.max(0, laneWidth - chip - needle)
}

// A voice chip starts at its word; a band chip spans its run and keeps room for its name.
export function placeChip(item, laneWidth, chip, playhead, ownWidth = chip) {
  const at = x => chipLeft(x, laneWidth, chip, playhead)
  if (item.layer !== "banda") return {left: at(item.x1), width: null}
  const from = at(item.x0)
  return {left: Math.max(0, Math.min(from, laneWidth - ownWidth)), width: Math.max(0, at(item.x1) - from)}
}

// The row a new band chip takes: the first where its run [left, right] (px) meets no chip
// already there (others: [{row, left, right}]), else the one it overlaps least.
export function pickBandRow(left, right, others, rows = BAND_ROWS) {
  let best = 0, bestOverlap = Infinity
  for (let row = 0; row < rows; row++) {
    const overlap = others.filter(o => o.row === row)
      .reduce((sum, o) => sum + Math.max(0, Math.min(right, o.right) - Math.max(left, o.left) + GAP_PX), 0)
    if (overlap === 0) return row
    if (overlap < bestOverlap) [best, bestOverlap] = [row, overlap]
  }
  return best
}

// The row a new voice chip takes: the first where it clears every chip already there
// (others: [{row, left}], in px), else the roomiest.
export function pickRow(left, others, minPx, rows = VOICE_ROWS) {
  let best = 0, bestClear = -1
  for (let row = 0; row < rows; row++) {
    const clear = Math.min(Infinity, ...others.filter(o => o.row === row).map(o => Math.abs(o.left - left)))
    if (clear >= minPx) return row
    if (clear > bestClear) [best, bestClear] = [row, clear]
  }
  return best
}

// Why the lanes are empty, in the DJ's terms (view: what fx.pauta reports).
export function emptyText({why, reason, total, ahead}) {
  switch (why) {
    case "sem-faixa": return "Carregue uma faixa para ver o roteiro."
    case "sem-bpm": return "Faixa sem BPM: sem os tempos, o Auto não monta roteiro."
    case "vazio": return `Sem roteiro: ${reason}.`
    case "desligado": return `Auto desligado: o roteiro desta faixa tem ${total} ${total === 1 ? "efeito" : "efeitos"}.`
    default: return ahead ? "Nada nos próximos 16 tempos." : "Roteiro completo nesta faixa."
  }
}

export function mountPauta({root, d, fx}) {
  const doc = root.ownerDocument
  const lanes = {voz: root.querySelector("[data-lane=voz]"), banda: root.querySelector("[data-lane=banda]")}
  const empty = root.querySelector("[data-pauta-empty]")
  const next = root.querySelector("[data-pauta-next]")
  const nextParts = next && {name: next.querySelector("[data-next-name]"), count: next.querySelector("[data-next-count]"),
    line: next.querySelector("[data-next-line]")}
  const chips = new Map() // move id → button
  const rows = new Map() // move id → its row in the voice lane, kept while it is on the pauta
  const needs = new Map() // band move id → the width its whole name and count need (px)
  const aborts = new AbortController()
  let last = {items: [], playhead: 0} // the latest paint, for the skip key

  const write = (el, text) => {
    if (el && el.textContent !== text) el.textContent = text
  }
  const set = (el, key, value) => {
    if (el.dataset[key] !== value) el.dataset[key] = value
  }
  const attr = (el, name, value) => {
    if (el.getAttribute(name) !== value) el.setAttribute(name, value)
  }
  const locked = item => Boolean(item.hand) || item.state === "past" || item.state === "on" || item.state === "armed"

  function chip(item) {
    let button = chips.get(item.id)
    if (!button) {
      button = doc.createElement("button")
      button.type = "button"
      button.className = "booth-pauta-chip"
      button.dataset.id = item.id
      for (const part of ["name", "count", "line"]) {
        const span = doc.createElement("span")
        span.className = `booth-pauta-chip-${part}`
        button.append(span)
      }
      // aria-disabled, never disabled: a chip that arms under the DJ's finger keeps the focus.
      button.addEventListener("click", () => {
        if (button.getAttribute("aria-disabled") !== "true") fx.skip(d, button.dataset.id)
      }, {signal: aborts.signal})
      chips.set(item.id, button)
      lanes[item.layer]?.append(button)
    }
    return button
  }

  function drop(id, button) {
    // A focused chip that leaves the pauta hands the focus on, so the keyboard never falls to the page.
    if (doc.activeElement === button) {
      const heir = [...chips.values()].find(other => other !== button && other.getAttribute("aria-disabled") !== "true")
      ;(heir || root).focus?.({preventScroll: true})
    }
    button.remove()
    chips.delete(id)
    rows.delete(id)
    needs.delete(id)
  }

  function paintNext(view, coming) {
    if (!next) return
    const far = !coming && view.why == null ? view.ahead : null
    if (next.hidden !== !(coming || far)) next.hidden = !(coming || far)
    if (coming) {
      write(nextParts.name, coming.name)
      write(nextParts.count, when(startsIn(coming, view.playhead)))
      write(nextParts.line, coming.label ? `“${coming.label}”` : INTO_TURN.includes(coming.kind) ? "até a virada" : "")
    } else if (far) {
      write(nextParts.name, far.name)
      write(nextParts.count, `em ${clock(far.atMs)}`)
      write(nextParts.line, far.label ? `“${far.label}”` : "")
    }
  }

  return {
    paint(positionMs) {
      const view = fx.pauta(d, positionMs)
      const {playhead} = view
      // Each lane has its own next move: the band's climb may start before the voice's word.
      const items = view.items.map(item => item.state === "later" && item === firstLater(view.items, item.layer) &&
        !view.items.some(other => other.layer === item.layer && other.state === "next") ? {...item, state: "next"} : item)
      last = {items, playhead}
      // Each lane draws the needle behind its moves, so a name stays readable as it crosses.
      const at = `${(playhead * 100).toFixed(2)}%`
      if (root.style.getPropertyValue("--needle") !== at) root.style.setProperty("--needle", at)

      // 1. What each chip says: its name, the beats left for the one coming, then its
      // state or the line it lands on.
      const seen = new Set()
      for (const item of items) {
        seen.add(item.id)
        const button = chip(item)
        set(button, "state", item.state)
        set(button, "hand", String(Boolean(item.hand)))
        const [name, count, line] = button.children
        const counting = item.state === "next" || item.state === "armed"
        const state = STATE_TEXT[item.state]
        write(name, item.name)
        const beats = startsIn(item, playhead)
        write(count, counting ? String(beats) : "")
        write(line, state || (item.label ? `“${item.label}”` : INTO_TURN.includes(item.kind) ? "até a virada" : ""))
        const action = item.hand ? "armado à mão" : item.state === "skipped" ? "toque para voltar ao roteiro"
          : locked(item) ? "" : "toque, ou tecla N, para tirar do roteiro"
        const label = [`${item.name}${item.label ? ` em “${item.label}”` : ""}`, state,
          counting && when(beats), action].filter(Boolean).join(", ")
        attr(button, "aria-label", label)
        attr(button, "title", label)
        attr(button, "aria-disabled", String(locked(item)))
      }
      for (const [id, button] of chips) if (!seen.has(id)) drop(id, button)

      // 2. Read the sizes once, 3. then place every chip inside its lane.
      const sizes = items.map(item => [item, chips.get(item.id), lanes[item.layer]?.clientWidth || 0])
        .map(([item, button, lane]) => [item, button, lane, button.offsetWidth || 0])
      const band = [] // [button, row, left, width, x0, need] of each band chip, for the pass below
      const voice = [] // [button, item, left, width] of each voice chip, for the pass below
      // Two band rows only where each is tall enough to read (BAND_ROW_PX); else one, and a
      // chop inside a bed shortens the bed instead of covering it (the pass below).
      const bandLane = lanes.banda, bandRows = (bandLane?.clientHeight ?? Infinity) >= 2 * BAND_ROW_PX ? BAND_ROWS : 1
      if (bandLane && bandLane.dataset.rows !== String(bandRows)) bandLane.dataset.rows = String(bandRows)
      for (const [item, button, lane, own] of sizes) {
        if (!(lane > 0)) continue
        const width = chipWidth(lane)
        if (root.style.getPropertyValue("--chip-w") !== `${width}px`) root.style.setProperty("--chip-w", `${width}px`)
        const {left, width: run} = placeChip(item, lane, width, playhead, item.layer === "banda" ? own : width)
        if (item.layer === "voz") {
          if (!rows.has(item.id)) {
            const others = items.filter(o => o.layer === "voz" && rows.has(o.id))
              .map(o => ({row: rows.get(o.id), left: chipLeft(o.x1, lane, width, playhead)}))
            rows.set(item.id, pickRow(left, others, width + GAP_PX))
          }
          voice.push([button, item, left, width])
        } else {
          // Band runs overlap (a bed and its chop): each keeps the row it got, so nothing jumps.
          const right = left + Math.max(run ?? 0, own)
          const placed = sizes.filter(([o]) => o.layer === "banda" && o !== item && rows.has(o.id))
            .map(([o, , , oOwn]) => {
              const at = placeChip(o, lane, width, playhead, oOwn)
              return {row: rows.get(o.id), left: at.left, right: at.left + Math.max(at.width ?? 0, oOwn)}
            })
          if (!rows.has(item.id) || rows.get(item.id) >= bandRows) rows.set(item.id, pickBandRow(left, right, placed, bandRows))
          set(button, "row", String(rows.get(item.id)))
          // What the chip needs for its whole name and count (its run may be longer than that),
          // read while it is on the pauta: off it, it measures nothing.
          const [name, count] = button.children, words = (name?.scrollWidth ?? NaN) + (count?.scrollWidth ?? NaN)
          if (button.parentNode && words > 0) needs.set(item.id, words + CHIP_CHROME_PX)
          band.push([button, rows.get(item.id), left, Math.max(run ?? 0, own), item.x0, needs.get(item.id) ?? own])
        }
        const moved = `translateX(${Math.round(left)}px)`
        if (button.style.transform !== moved) button.style.transform = moved
        const wide = run == null ? "" : `${Math.round(run)}px`
        if (button.style.width !== wide) button.style.width = wide
      }

      // Voice chips, what sounds or comes next first, then the nearest, what already passed last:
      // each keeps its row, or takes the other one when its own is taken; with both taken (Alta
      // throws on nearly every line and hands the floor the next one) the rest wait off the pauta
      // until there is room. The one the keyboard is on stays.
      const rank = item => ["on", "armed", "next"].includes(item.state) ? 0 : item.state === "past" ? 2 : 1
      voice.sort((a, b) => rank(a[1]) - rank(b[1]) || a[1].x1 - b[1].x1)
      const placed = Array.from({length: VOICE_ROWS}, () => [])
      for (const [button, item, left, width] of voice) {
        const free = row => placed[row].every(at => Math.abs(at - left) >= width + GAP_PX)
        let row = rows.get(item.id)
        if (!free(row)) row = placed.findIndex((_, r) => free(r))
        if (row < 0) {
          if (button.ownerDocument?.activeElement !== button) {
            if (button.parentNode) button.remove()
            continue
          }
          row = rows.get(item.id)
        }
        rows.set(item.id, row)
        set(button, "row", String(row))
        if (!button.parentNode) lanes.voz.append(button)
        placed[row].push(left)
      }

      // Beds play back to back: a chip that would touch the next one on its row ends a little
      // before it. A name is never cut: when that leaves no room for all of it (two that began
      // behind the lane's edge, a bed whose chop is now playing), the one that started earlier
      // steps out until there is room again.
      band.sort((a, b) => a[1] - b[1] || a[2] - b[2] || a[4] - b[4])
      band.forEach(([button, row, left, width, , need], i) => {
        const after = band.slice(i + 1).find(o => o[1] === row)
        const next = after ? after[2] : Infinity
        const crowded = left + width > next - GAP_PX
        const room = Math.floor(next - GAP_PX - left)
        // A name is never cut: without room for all of it the chip steps out. The one the
        // keyboard is on stays, so the focus never falls off the pauta.
        if (crowded && room < need && button.ownerDocument?.activeElement !== button) {
          if (button.parentNode) button.remove()
          return
        }
        if (!button.parentNode) lanes.banda.append(button)
        const wide = crowded ? `${Math.max(0, room)}px` : button.style.width
        if (button.style.width !== wide) button.style.width = wide
        const floor = crowded ? "0" : ""
        if (button.style.minWidth !== floor) button.style.minWidth = floor
      })

      const quiet = items.length === 0
      if (empty.hidden !== !quiet) empty.hidden = !quiet
      if (quiet) write(empty, emptyText(view))
      paintNext(view, items.filter(item => item.state === "next" || item.state === "armed")
        .sort((a, b) => startsIn(a, playhead) - startsIn(b, playhead))[0])
    },

    // The skip key: the next move Auto has not armed yet leaves the roteiro; pressed again
    // before the needle gets there, it comes back.
    skipNext() {
      const target = last.items.filter(item => !item.hand && item.x1 > last.playhead &&
        (item.state === "next" || item.state === "later" || item.state === "skipped"))
        .sort((a, b) => startsIn(a, last.playhead) - startsIn(b, last.playhead) || a.x1 - b.x1)[0]
      return target ? fx.skip(d, target.id) : false
    },

    destroy() {
      aborts.abort()
      for (const button of chips.values()) button.remove()
      chips.clear()
      rows.clear()
      needs.clear()
    },
  }
}
