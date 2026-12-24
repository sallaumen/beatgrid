// The pauta under a deck's pads: the roteiro sliding toward the needle, in two lanes
// (VOZ, BANDA), read like a pedal score. Each move opens an explanation without changing
// playback. A separate action removes or restores it before Auto gets there. Above the lanes, standing still,
// the next move with its count and the line it lands on. The booth's frame loop calls
// paint(positionMs).

import {PAUTA, repeatLength} from "./fx_roteiro.js"
import {FX_NAMES as NAMES} from "./fx_traits.js"
import {clock} from "./one_click_fx.js"

const GAP_PX = 4 // the least air between two chips that share a row
export const VOICE_ROWS = 2
export const BAND_ROWS = 2 // a remix bed and a move into a turn (a climb, a Repete) sound together
const BAND_ROW_PX = 14 // the least a band row needs for its name

const INTO_TURN = Object.freeze(["subida", "repete", "queda"]) // band moves that run into a "one": a section's, or a phrase's for the Queda in a solo
const tempos = n => `${n} ${n === 1 ? "tempo" : "tempos"}`

// Beats until a move starts sounding: a voice move on its word, a band move where its run begins.
export function startsIn(item, playhead) {
  if (item.layer !== "banda") return item.beatsLeft
  return Math.max(0, Math.round((item.x0 - playhead) * (PAUTA.behind + PAUTA.ahead)))
}

const when = beats => beats === 0 ? "agora" : `em ${tempos(beats)}`

// Where the decision panel opens inside its room (its deck's pad bank, in window px): under
// the control that opened it, else over it, else along the room's bottom; centred on that
// control as far as the room's sides allow. size is the panel's, already held to the room.
export function placeDecision(trigger, room, size, gap = 4) {
  const left = Math.max(room.left, Math.min(trigger.left + trigger.width / 2 - size.width / 2, room.right - size.width))
  const below = trigger.bottom + gap, above = trigger.top - gap - size.height
  const top = below + size.height <= room.bottom ? below : above >= room.top ? above : room.bottom - size.height
  return {left: Math.round(left), top: Math.round(top)}
}

// x0 is the word for a voice effect and the beginning of the run for a band effect.
const byStart = (a, b) => a.x0 - b.x0 || a.x1 - b.x1

function markNextByLane(items) {
  const next = {voz: null, banda: null}
  for (const item of items) {
    if (item.state !== "next" && item.state !== "later") continue
    if (!next[item.layer] || byStart(item, next[item.layer]) < 0) next[item.layer] = item
  }
  return items.map(item => {
    if (item.state === "later" && next[item.layer] === item) return {...item, state: "next"}
    if (item.state === "next" && next[item.layer] !== item) return {...item, state: "later"}
    return item
  })
}

// A chip's second line: its state when it has one to tell, else the line it lands on.
const STATE_TEXT = {armed: "armado", on: "soando", skipped: "fora do roteiro"}
const VOICE_PRIORITY = {on: 0, armed: 1, next: 2, past: 4}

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
    case "medindo": return "Lendo a gravação para montar o roteiro."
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
  const rows = new Map() // move id → its last row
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
  const panel = root.querySelector("[data-decision-panel]")
  const title = panel?.querySelector("[data-decision-title]")
  const body = panel?.querySelector("[data-decision-body]")
  const action = panel?.querySelector("[data-decision-action]")
  const closeButton = panel?.querySelector("[data-decision-close]")
  const opener = root.querySelector("[data-decision-open]")
  let selection = null
  const onClick = (button, fn) => button?.addEventListener("click", fn, {signal: aborts.signal})
  const part = (tag, text) => {
    const node = doc.createElement(tag)
    node.textContent = text
    return node
  }
  function openDecision(id, trigger) {
    if (!panel) return
    const view = fx.inspect(d, last.positionMs, id)
    selection = {id, trigger, load: view.load}
    write(title, `Deck ${d.toUpperCase()} · decisão em ${clock(id && view.entries.length ? view.entries[0].atMs : view.atMs)}`)
    body.replaceChildren()
    if (view.context) body.append(part("p", view.context))
    for (const row of view.entries) {
      const entry = doc.createElement("div")
      entry.append(part("strong", `${row.kind ? NAMES[row.kind] : "Trecho"} · ${row.status}`), part("p", row.reason))
      for (const other of row.alternatives) entry.append(part("p", `${NAMES[other.kind]} · ${other.reason}`))
      body.append(entry)
    }
    // One action at a time: stop what the engine already runs, else take out (or return) what it has not started.
    const move = id && view.entries.find(row => row.id === id && (row.canStop || row.canSkip))
    selection.act = move ? (move.canStop ? "stop" : "skip") : null
    action.hidden = !move
    if (move) write(action, move.canStop ? "Parar agora" : move.skipped ? "Devolver ao roteiro" : "Retirar do roteiro")
    panel.showPopover()
    place(trigger)
    closeButton.focus({preventScroll: true})
  }
  // The panel stays inside its own deck's pad bank, at the control that opened it: never up over
  // the decks' transports and clocks. shortcut: placed once per opening; a window resized
  // while it is open leaves it there until it is opened again.
  function place(trigger) {
    const win = doc.defaultView
    if (!win) return
    const bank = (doc.getElementById(`dj-padbank-${d}`) ?? root).getBoundingClientRect()
    const room = {left: Math.max(bank.left, 0), top: Math.max(bank.top, 0),
      right: Math.min(bank.right, win.innerWidth), bottom: Math.min(bank.bottom, win.innerHeight)}
    panel.style.maxWidth = `${room.right - room.left}px`
    panel.style.maxHeight = `${room.bottom - room.top}px`
    const {left, top} = placeDecision(trigger.getBoundingClientRect(), room, {width: panel.offsetWidth, height: panel.offsetHeight})
    panel.style.inset = `${top}px auto auto ${left}px`
  }
  function closeDecision() {
    if (!selection) return
    const trigger = selection.trigger
    selection = null
    panel.hidePopover()
    const target = trigger === opener || trigger.parentNode ? trigger : opener
    target?.focus({preventScroll: true})
  }
  onClick(opener, () => openDecision(null, opener))
  onClick(closeButton, closeDecision)
  panel?.addEventListener("keydown", e => {
    if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); closeDecision() }
  }, {signal: aborts.signal})
  onClick(action, () => {
    if (!selection?.id) return
    const view = fx.inspect(d, last.positionMs, selection.id)
    const row = view.load === selection.load && view.entries.find(row => row.id === selection.id)
    // The button does what it said when the panel opened, or nothing: "Retirar" never stops a move that started meanwhile.
    if (selection.act === "stop") { if (row?.canStop) fx.stop(d, selection.id) }
    else if (row?.canSkip) fx.skip(d, selection.id)
    closeDecision()
  })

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
      button.setAttribute("aria-haspopup", "dialog")
      button.setAttribute("aria-controls", `dj-pauta-decision-${d}`)
      onClick(button, () => openDecision(button.dataset.id, button))
      chips.set(item.id, button)
      lanes[item.layer]?.append(button)
    }
    return button
  }

  function drop(id, button) {
    // A focused chip that leaves the pauta hands the focus on, so the keyboard never falls to the page.
    let focus
    if (doc.activeElement === button) {
      const heir = [...chips.values()].find(other => other !== button && other.getAttribute("aria-disabled") !== "true")
      focus = heir || root
      focus.focus?.({preventScroll: true})
    }
    button.remove()
    chips.delete(id)
    rows.delete(id)
    return focus
  }

  function paintNext(view, coming) {
    if (!next) return
    const far = !coming && view.why == null ? view.ahead : null
    if (next.hidden !== !(coming || far)) next.hidden = !(coming || far)
    const move = coming || far
    if (move) {
      write(nextParts.name, move.name)
      set(next, "held", String(Boolean(move.afterLoop)))
      write(nextParts.count, move.afterLoop ? "após o loop" :
        coming ? when(startsIn(coming, view.playhead)) : `em ${clock(far.atMs)}`)
      const line = move.label ? `“${move.label}”` : INTO_TURN.includes(move.kind) && !move.sliceBeats ? "até a virada" : ""
      write(nextParts.line, move.sliceBeats ? [repeatLength(move.sliceBeats), line].filter(Boolean).join(" · ") : line)
      attr(nextParts.line, "title", nextParts.line.textContent)
    }
  }

  return {
    paint(positionMs) {
      const view = fx.pauta(d, positionMs)
      const {playhead} = view
      // Each lane has its own next move: the band's climb may start before the voice's word.
      const items = markNextByLane(view.items)
      last = {items, playhead, positionMs}
      if (selection && selection.load !== view.load) closeDecision()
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
        if (item.support) set(button, "support", "true")
        const [name, count, line] = button.children
        const counting = item.state === "next" || item.state === "armed"
        const held = item.afterLoop && (counting || item.state === "later")
        set(button, "held", String(Boolean(held)))
        const state = held ? "após o loop" : STATE_TEXT[item.state]
        write(name, item.name)
        const beats = startsIn(item, playhead)
        write(count, counting && !held ? String(beats) : "")
        write(line, state || (item.support ? "toque de apoio" : item.label ? `“${item.label}”` : INTO_TURN.includes(item.kind) ? "até a virada" : ""))
        const label = [`${item.name}${item.label ? ` em “${item.label}”` : ""}`, state,
          !held && (counting || (item.layer === "banda" && item.state === "later")) && when(beats),
          item.hand && "armado à mão", item.support && "toque de apoio", "ver decisão"].filter(Boolean).join(", ")
        attr(button, "aria-label", label)
        attr(button, "title", label)
      }
      let focusedMove
      for (const [id, button] of chips) {
        if (!seen.has(id)) focusedMove = drop(id, button) ?? focusedMove
      }

      // 2. Read the sizes once, 3. then place every chip inside its lane.
      const sizes = items.map(item => {
        const button = chips.get(item.id), lane = lanes[item.layer]
        const width = lane ? Math.min(lane.clientWidth, lane.getBoundingClientRect().width) : 0
        return [item, button, width, button.getBoundingClientRect().width]
      })
      const band = [] // time spans to fit in rows after every band chip is measured
      const voice = [] // [button, item, left, width] of each voice chip, for the pass below
      const bandLane = lanes.banda, bandRows = (bandLane?.clientHeight ?? Infinity) >= 2 * BAND_ROW_PX ? BAND_ROWS : 1
      if (bandLane) set(bandLane, "rows", String(bandRows))
      for (const [item, button, lane, own] of sizes) {
        if (!(lane > 0)) continue
        const width = chipWidth(lane)
        const laneStyle = lanes[item.layer].style
        if (laneStyle.getPropertyValue("--chip-w") !== `${width}px`) laneStyle.setProperty("--chip-w", `${width}px`)
        const {left, width: run} = placeChip(item, lane, width, playhead, item.layer === "banda" ? own : width)
        if (item.layer === "voz") {
          if (!rows.has(item.id)) {
            const others = items.filter(o => o.layer === "voz" && rows.has(o.id))
              .map(o => ({row: rows.get(o.id), left: chipLeft(o.x1, lane, width, playhead)}))
            rows.set(item.id, pickRow(left, others, width + GAP_PX))
          }
          voice.push([button, item, left, width])
        } else {
          band.push({item, button, left, width: Math.max(run ?? 0, own)})
        }
        const moved = `translateX(${Math.round(left)}px)`
        if (button.style.transform !== moved) button.style.transform = moved
        const wide = run == null ? "" : `${Math.round(run)}px`
        if (button.style.width !== wide) button.style.width = wide
      }

      // Sounding and upcoming words get the first rows. Every other word keeps its button
      // at the right beat in the same lane, reachable by scrolling or tabbing.
      const rank = item => VOICE_PRIORITY[item.state] ?? 3
      voice.sort((a, b) => rank(a[1]) - rank(b[1]) || a[1].x1 - b[1].x1)
      const placed = Array.from({length: VOICE_ROWS}, () => [])
      function placeRow(button, item, row) {
        if (doc.activeElement === button && rows.get(item.id) !== row) focusedMove = button
        rows.set(item.id, row)
        set(button, "row", String(row))
        const top = row === 0 ? "" : `calc(${row} * (var(--pauta-row-height) + 2px))`
        if (button.style.top !== top) button.style.top = top
      }
      for (const [button, item, left, width] of voice) {
        const free = positions => positions.every(at => Math.abs(at - left) >= width + GAP_PX)
        const previous = rows.get(item.id)
        let row = previous < VOICE_ROWS && free(placed[previous]) ? previous : placed.findIndex(free)
        if (row < 0) row = placed.push([]) - 1
        placed[row].push(left)
        placeRow(button, item, row)
      }
      if (lanes.voz) set(lanes.voz, "scroll", String(placed.length > VOICE_ROWS))

      // Keep the time axis, full names and keyboard targets when a chop falls inside a bed.
      // A bank too short for all the rows can scroll to the other moves at that same beat.
      const rowEnds = Array(bandRows).fill(-Infinity)
      band.sort((a, b) => a.left - b.left || a.item.x0 - b.item.x0)
      for (const {item, button, left, width} of band) {
        const previous = rows.get(item.id)
        const free = rowEnds.findIndex(end => end + GAP_PX <= left)
        let row = free < 0 ? rowEnds.length : free
        if (previous != null && previous < bandRows && rowEnds[previous] + GAP_PX <= left) row = previous
        rowEnds[row] = left + width
        placeRow(button, item, row)
      }
      if (bandLane) set(bandLane, "scroll", String(rowEnds.length > bandRows))
      if (focusedMove?.parentNode?.dataset.scroll === "true") focusedMove.scrollIntoView?.({block: "nearest", inline: "nearest"})

      const quiet = items.length === 0
      if (empty.hidden !== !quiet) empty.hidden = !quiet
      if (quiet) write(empty, emptyText(view))
      paintNext(view, items.filter(item => item.state === "next" || item.state === "armed")
        .sort((a, b) => Number(!!a.afterLoop) - Number(!!b.afterLoop) || byStart(a, b))[0])
    },

    // The skip key: the nearest move that has not sounded yet leaves the roteiro, one Auto
    // holds armed included; pressed again before the needle gets there, it comes back.
    // The booth refuses a move whose capture already runs: the key passes to the one after.
    skipNext() {
      return last.items.filter(item => !item.hand && item.x1 > last.playhead &&
        ["armed", "next", "later", "skipped"].includes(item.state))
        .sort(byStart).some(item => fx.skip(d, item.id))
    },

    destroy() {
      closeDecision()
      aborts.abort()
      for (const button of chips.values()) button.remove()
      chips.clear()
      rows.clear()
    },
  }
}
