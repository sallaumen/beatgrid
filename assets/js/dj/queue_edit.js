// The Fila is the selected set's running order. Drag a record (from the queue
// or the library) to a place in the queue, Alt+↑/↓ or Delete on a queue row,
// or + in the library (⇧ makes it the Próxima). Nothing here arms a deck.
const QUEUE = "#dj-queue-list"

// The ordinal a record takes when dropped before/after `row`. A queue record
// moving down leaves a hole above the drop line, so it lands one place higher.
export function dropOrdinal({rowPosition, after, fromPosition = null}) {
  const to = after ? rowPosition + 1 : rowPosition
  return fromPosition !== null && fromPosition < to ? to - 1 : to
}

export function mountQueueEdit(booth, push) {
  const events = new AbortController()
  const options = {signal: events.signal}
  const queue = () => booth.querySelector(QUEUE)
  const member = id => booth.querySelector(`#dj-queue-track-${id}`)
  let dragged = null
  let marked = null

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

  const unmark = () => {
    if (marked) delete marked.dataset.drop
    marked = null
  }

  const editable = target =>
    target.matches?.("input:not([type=range]), textarea, select") || target.isContentEditable

  function place(event) {
    const list = queue()
    // LiveView can replace a set or move the source while a drag is in flight.
    if (!list || list.dataset.setId !== dragged.setId || !list.contains(event.target)) return null
    if (dragged.source && dragged.source.parentElement !== list) return null
    const row = event.target.closest("[data-dj-entry]")
    if (!row) return {row: null, after: true}
    const box = row.getBoundingClientRect()
    return {row, after: event.clientY > box.top + box.height / 2}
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

  function addRecord(add, at) {
    const {setId: set_id, trackId: track_id} = add.dataset
    push("queue_add", {set_id, track_id, at}, afterLibraryEdit(add, set_id))
  }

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

  booth.addEventListener("dragstart", event => {
    const row = event.target
    const list = queue()
    if (!row.matches?.('[data-dj-entry][draggable="true"]') || !list) return
    // A library drag can move an existing seat. Remember it so a removal
    // during the drag cancels the gesture instead of putting it back.
    const id = row.dataset.trackId
    dragged = {id, setId: list.dataset.setId, source: row.parentElement === list ? row : member(id)}
    event.dataTransfer.effectAllowed = "move"
    event.dataTransfer.setData("text/plain", row.querySelector(".dj-source-identity a")?.textContent.trim() ?? "")
  }, options)

  booth.addEventListener("dragover", event => {
    const spot = dragged && place(event)
    if (!spot) return unmark()
    event.preventDefault()
    event.dataTransfer.dropEffect = "move"
    const target = spot.row ?? queue().lastElementChild
    if (!target) return unmark()
    const side = spot.row && !spot.after ? "before" : "after"
    if (marked !== target) unmark()
    marked = target
    target.dataset.drop = side
  }, options)

  booth.addEventListener("drop", event => {
    const spot = dragged && place(event)
    const record = dragged
    unmark()
    dragged = null
    if (!spot) return
    event.preventDefault()
    const list = queue()
    const last = list.lastElementChild
    const row = spot.row ?? last
    const set_id = list.dataset.setId
    if (!row) return push("queue_add", {set_id, track_id: record.id, at: "end"})
    const source = record.source ?? member(record.id)
    const fromPosition = source ? Number(source.dataset.position) : null
    const to = dropOrdinal({rowPosition: Number(row.dataset.position), after: spot.after, fromPosition})
    if (fromPosition === null) push("queue_add", {set_id, track_id: record.id, to: String(to)})
    else if (to !== fromPosition) push("queue_move", {set_id, track_id: record.id, to: String(to)})
  }, options)

  booth.addEventListener("dragend", () => { unmark(); dragged = null }, options)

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
