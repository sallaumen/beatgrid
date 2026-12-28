import {belowMiddle, mountOrderDrag} from "../order_drag.js"

// The Fila is the selected set's running order. Drag a record (from the queue
// or the library) to a place in the queue, Alt+↑/↓ or Delete on a queue row,
// or + in the library (⇧ makes it the Próxima). Nothing here arms a deck.
const QUEUE = "#dj-queue-list"
const DRAW_LIMIT_MS = 2000

// The ordinal a record takes when dropped before/after `row`. A queue record
// moving down leaves a hole above the drop line, so it lands one place higher.
export function dropOrdinal({rowPosition, after, fromPosition = null}) {
  const to = after ? rowPosition + 1 : rowPosition
  return fromPosition !== null && fromPosition < to ? to - 1 : to
}

export function mountQueueEdit(booth, push, say = () => {}) {
  const events = new AbortController()
  const options = {signal: events.signal}
  const queue = () => booth.querySelector(QUEUE)
  const member = id => booth.querySelector(`#dj-queue-track-${id}`)

  // Mirror only committed edits, never playback updates or optimistic drops.
  const announcement = booth.querySelector("#dj-queue-announce")
  if (announcement) {
    let timeout
    const observer = new MutationObserver(() => {
      const legend = booth.querySelector(".dj-source-queue .dj-source-legend")
      const text = announcement.textContent.trim()
      if (!legend || !text) return
      legend.dataset.queueNotice = text
      clearTimeout(timeout)
      timeout = setTimeout(() => { delete legend.dataset.queueNotice }, 2400)
    })
    observer.observe(announcement, {childList: true, characterData: true, subtree: true})
    events.signal.addEventListener("abort", () => {
      observer.disconnect()
      clearTimeout(timeout)
    })
  }

  const editable = target =>
    target.matches?.("input:not([type=range]), textarea, select") || target.isContentEditable

  function place(event, dragged) {
    const list = queue()
    // LiveView can replace a set or move the source while a drag is in flight.
    if (!list || list.dataset.setId !== dragged.setId || !list.contains(event.target)) return null
    if (dragged.row.dataset.trackId !== dragged.id) return null
    if (dragged.source && dragged.source.parentElement !== list) return null
    const row = event.target.closest("[data-dj-entry]")
    if (!row) return {row: list.lastElementChild, after: true}
    return {row, after: belowMiddle(event, row)}
  }

  // A LiveView patch can remove the focused button. A later search or set
  // change takes precedence over restoring focus after the reply.
  function afterEdit(target, setId, restore) {
    const doc = booth.ownerDocument
    if (doc?.activeElement !== target) return
    return () => {
      if (events.signal.aborted || queue()?.dataset.setId !== setId) return
      if (doc.activeElement === doc.body || doc.activeElement === target) restore()
    }
  }

  function afterLibraryEdit(button, setId) {
    const row = button.closest("[data-dj-entry]")
    const id = row.dataset.trackId
    return afterEdit(button, setId, () => {
      row.querySelector(`[aria-controls="dj-queue-track-${id}"]`)?.focus()
    })
  }

  // A keyboard swap leaves the new locator ready, just like adding a track.
  booth.addEventListener("phx:push:queue_replace", ({target, detail}) => {
    if (detail.originalEvent?.detail !== 0) return
    const restore = afterLibraryEdit(target, queue()?.dataset.setId)
    if (restore) detail.loadingComplete.then(restore)
  }, options)

  // The button stays until the reply, and a group queue accepts repeats, so a
  // double click would queue the record twice.
  const adding = new Set()

  function addRecord(add, at) {
    const {setId: set_id, trackId: track_id} = add.dataset
    const key = `${set_id} ${track_id}`
    if (adding.has(key)) return
    adding.add(key)
    const restore = afterLibraryEdit(add, set_id)
    // Without a callback, push returns a promise that also settles when the connection drops.
    Promise.resolve(push("queue_add", {set_id, track_id, at}))
      .then(restore, () => {})
      .finally(() => adding.delete(key))
  }

  // While a later push of the booth is still out, LiveView holds the new rows back, so an edit
  // is answered before the page shows it.
  async function pushDrawn(event, params) {
    let drawn, limit
    const hear = ({detail}) => { drawn = detail.lockComplete }
    booth.addEventListener(`phx:push:${event}`, hear)
    const pushed = push(event, params)
    booth.removeEventListener(`phx:push:${event}`, hear)
    const reply = await pushed
    await Promise.race([drawn, new Promise(resolve => { limit = setTimeout(resolve, DRAW_LIMIT_MS) })])
    clearTimeout(limit)
    return reply
  }

  // "Achar" (⌘K) hands over a song from any corner of the booth. The queue may be behind
  // another panel, so the answer is also said where the DJ is looking.
  const order = () => Array.from(queue()?.querySelectorAll("[data-dj-entry]") || [], row => row.dataset.trackId)
  const changed = "A fila mudou. Confira a ordem."
  function undoRequest(set_id, undo, answer) {
    const current = order()
    if (set_id !== undo.set || current.join() !== undo.order.join()) return answer({error: changed})
    const track_id = undo.id
    if (member(track_id)?.matches("[aria-current=step]")) return answer({error: "Essa é a faixa no ar."})
    if (current.join() === undo.before.join()) return answer({restored: true})
    // Another tab can edit after this check, before the server gets the lock.
    const params = {set_id, track_id, order: current}
    if (undo.seat) params.seat = undo.seat
    const edit = undo.position
      ? pushDrawn("queue_move", {...params, to: String(undo.position)})
      : pushDrawn("queue_remove", params)
    edit.then(() => {
      answer(order().join() === undo.before.join() ? {restored: true} : {error: changed})
    }, () => answer({error: changed}))
  }

  booth.addEventListener("beatgrid:queue", ({detail}) => {
    const {track: track_id, at, quiet, answer, undo} = detail
    const set_id = booth.querySelector("#dj-console")?.dataset.setId
    const fail = error => quiet ? answer({error}) : say(error)
    if (!set_id) return quiet && fail(changed)
    if (undo && quiet) return undoRequest(set_id, undo, answer)
    if (member(track_id)?.matches("[aria-current=step]")) return fail("Essa é a faixa no ar.")
    const before = quiet ? order() : announcement?.textContent
    const params = {set_id, track_id, at}
    // Only offer Undo for an edit based on the same order the server locked.
    if (quiet) Object.assign(params, {quiet: true, order: before})
    pushDrawn("queue_add", params).then(result => {
      if (!quiet) {
        const text = announcement?.textContent
        if (text !== before) say(text.trim())
        return
      }
      if (result?.error) return fail(result.error)
      if (!result?.position) return fail(changed)
      // What the server committed. A page that shows anything else has another hand's edit in it.
      const committed = before.filter(id => id !== result.id)
      committed.splice(result.position - 1, 0, result.id)
      const current = order()
      if (current.join() !== committed.join() ||
          booth.querySelector("#dj-console")?.dataset.setId !== set_id) return fail(changed)
      const position = before.indexOf(result.id) + 1
      answer({...result, undo: {set: set_id, id: result.id, seat: result.seat, order: current, before, position}})
    }, () => quiet && fail("Sem conexão. Confira a fila quando voltar."))
  }, options)

  function refocus(id) {
    booth.ownerDocument.getElementById(`dj-queue-track-${id}`)?.querySelector(".dj-source-identity a")?.focus()
  }

  // The Undo button disappears on success. Keyboard users can keep editing
  // the restored recording, unless they moved focus while the reply was in flight.
  booth.addEventListener("phx:push:queue_undo", ({target, detail}) => {
    if (detail.originalEvent?.detail !== 0) return
    const id = target.dataset.undoTrack
    const restore = afterEdit(target, queue()?.dataset.setId, () => refocus(id))
    if (restore) detail.loadingComplete.then(restore)
  }, options)

  mountOrderDrag(booth, {
    signal: events.signal,
    begin(row) {
      const list = queue()
      if (!row.matches?.('[data-dj-entry][draggable="true"]') || !list) return
      // A library drag can move an existing seat. Remember it so a removal
      // during the drag cancels the gesture instead of putting it back.
      const id = row.dataset.trackId
      const source = row.parentElement === list ? row : member(id)
      return {row, id, source, setId: list.dataset.setId, position: row.dataset.position}
    },
    locate: place,
    commit({row, after}, record) {
      const set_id = record.setId
      if (!row) return push("queue_add", {set_id, track_id: record.id, at: "end"})
      const source = record.source ?? member(record.id)
      const fromPosition = source ? Number(source.dataset.position) : null
      const to = dropOrdinal({rowPosition: Number(row.dataset.position), after, fromPosition})
      if (fromPosition === null) push("queue_add", {set_id, track_id: record.id, to: String(to)})
      else if (to !== fromPosition) push("queue_move", {set_id, track_id: record.id, to: String(to)})
    }
  })

  booth.addEventListener("click", event => {
    const add = event.target.closest?.("[data-queue-add]")
    if (!add) return
    addRecord(add, event.shiftKey ? "next" : "end")
  }, options)

  function step(target, direction) {
    const picker = target.matches?.("[data-queue-position]")
    const row = target.closest("[data-dj-entry]")
    const list = queue()
    if (!list || row?.parentElement !== list || (picker && row.matches("[aria-current=step]"))) return
    const id = row.dataset.trackId
    const set_id = list.dataset.setId
    const to = Number(row.dataset.position) + direction
    if (to < 1 || to > list.children.length) return
    push("queue_move", {set_id, track_id: id, to: String(to)}, afterEdit(target, set_id, () => {
      if (!picker) {
        if (booth.ownerDocument.activeElement !== target) refocus(id)
        return
      }
      const moved = booth.querySelector(`#dj-queue-track-${id} [data-queue-position]`)
      moved?.focus()
      moved?.scrollIntoView({block: "nearest"})
    }))
  }

  booth.addEventListener("change", event => {
    const picker = event.target
    if (!picker.matches?.("[data-queue-position]")) return
    const direction = picker.value
    picker.value = "" // Only the server's reply changes the displayed position.
    if (direction === "up" || direction === "down") step(picker, direction === "up" ? -1 : 1)
  }, options)

  booth.addEventListener("keydown", event => {
    if (event.defaultPrevented || event.isComposing || event.ctrlKey || event.metaKey) return
    if (event.target.matches?.("[data-queue-position]") && ["ArrowUp", "ArrowDown"].includes(event.key)) {
      event.preventDefault()
      if (!event.repeat) step(event.target, event.key === "ArrowUp" ? -1 : 1)
      return
    }
    if (editable(event.target)) return
    const add = event.target.closest?.("[data-queue-add]")
    if (add && event.key === "Enter" && event.shiftKey) {
      event.preventDefault()
      addRecord(add, "next")
      return
    }
    const list = queue()
    const row = event.target.closest?.("[data-dj-entry]")
    if (!list || !row || row.parentElement !== list) return
    const id = row.dataset.trackId
    const set_id = list.dataset.setId
    if (event.altKey && (event.key === "ArrowUp" || event.key === "ArrowDown")) {
      event.preventDefault()
      step(event.target, event.key === "ArrowUp" ? -1 : 1)
    } else if (!event.altKey && (event.key === "Delete" || event.key === "Backspace")) {
      const remove = row.querySelector('[phx-click="queue_remove"]')
      if (!remove || remove.disabled) return
      event.preventDefault()
      // A reply focuses the neighbor while the DJ may still be holding Delete.
      if (event.repeat) return
      const neighbor = (row.nextElementSibling ?? row.previousElementSibling)?.dataset.trackId
      push("queue_remove", {set_id, track_id: id}, afterEdit(event.target, set_id, () => neighbor && refocus(neighbor)))
    }
  }, options)

  return {destroy() { events.abort() }}
}
