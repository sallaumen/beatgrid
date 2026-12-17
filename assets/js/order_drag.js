// Share the gesture, not the write. Each list owns its identities, allowed
// destinations and server event. Nothing moves in the DOM before the reply.
export function mountOrderDrag(root, {signal, begin, locate, commit}) {
  const options = {signal}
  let drag, marked, control

  function unmark() {
    if (marked) delete marked.dataset.drop
    marked = null
  }

  function clear() {
    unmark()
    if (drag) delete drag.row.dataset.dragSource
    drag = null
    control = null
  }

  // Native dragstart targets the draggable ancestor, even over nested controls.
  root.addEventListener("pointerdown", event => {
    if (drag) clear()
    control = event.target.closest('button, input, textarea, select, summary, [contenteditable=true], a:not([draggable="false"])')
  }, {capture: true, signal})

  root.addEventListener("dragstart", event => {
    const source = begin(event.target)
    if (!source) return
    if (control && source.row.contains(control)) return event.preventDefault()
    drag = source
    drag.row.dataset.dragSource = ""
    setPreview(event.dataTransfer, drag)
  }, options)

  function destination(event) {
    if (!drag || drag.row.isConnected === false) return null
    return locate(event, drag)
  }

  root.addEventListener("dragover", event => {
    const spot = destination(event)
    if (!spot) return unmark()
    event.preventDefault()
    event.dataTransfer.dropEffect = "move"
    if (marked !== spot.row) unmark()
    marked = spot.row
    const side = spot.after ? "after" : "before"
    if (marked && marked.dataset.drop !== side) marked.dataset.drop = side
  }, options)

  root.addEventListener("dragleave", event => {
    if (marked && !marked.contains(event.relatedTarget)) unmark()
  }, options)

  root.addEventListener("drop", event => {
    const spot = destination(event)
    const source = drag
    clear()
    if (!spot) return
    event.preventDefault()
    commit(spot, source)
  }, options)

  root.addEventListener("dragend", clear, options)
  signal.addEventListener("abort", clear, {once: true})
}

export function belowMiddle(event, row) {
  const box = row.getBoundingClientRect()
  return event.clientY > box.top + box.height / 2
}

// Build a small native drag image. Never clone a row: it can contain a block
// label, live meters, linked artwork and controls for both decks.
function setPreview(transfer, {row, position, count = 1, block = false}) {
  const title = row.querySelector("[data-drag-title]")?.textContent.trim() ?? ""
  transfer.effectAllowed = "move"
  transfer.setData("text/plain", title)
  if (!transfer.setDragImage) return

  const doc = row.ownerDocument
  const preview = doc.createElement("div")
  preview.className = "order-preview"
  preview.setAttribute("aria-hidden", "true")
  const part = (tag, text) => {
    const element = doc.createElement(tag)
    element.textContent = text
    preview.append(element)
    return element
  }
  const kind = block ? "Bloco" : "Faixa"
  const number = position ? " " + String(position).padStart(2, "0") : ""
  const detail = row.querySelector("[data-drag-detail]")?.textContent.trim()
  part("i", "").className = block ? "hero-queue-list" : "hero-musical-note"
  part("strong", title)
  if (detail && detail !== "—") part("small", detail)
  part("span", count > 1 ? count + " faixas" : kind + number)

  // Keep it attached until WebKit has taken the snapshot; let the OS follow
  // the pointer and auto-scroll, with no per-frame DOM work.
  doc.body.append(preview)
  transfer.setDragImage(preview, 14, 12)
  requestAnimationFrame(() => preview.remove())
}
