// Snapshot only the titles in view. Never clone a row: a second deck control,
// draggable or track id would make a bad target while the list is changing.
function titles(list) {
  const bounds = list.getBoundingClientRect()
  const rows = list.children
  const visible = new Map()
  let low = 0
  let high = rows.length
  while (low < high) {
    const mid = (low + high) >> 1
    if (rows[mid].getBoundingClientRect().bottom <= bounds.top) low = mid + 1
    else high = mid
  }
  for (let i = low; i < rows.length; i++) {
    const row = rows[i]
    if (row.getBoundingClientRect().top >= bounds.bottom) break
    const title = row.querySelector(".dj-source-identity a")
    if (title) visible.set(row.id, {title, text: title.textContent.trim(), rect: title.getBoundingClientRect()})
  }
  return {visible, bounds}
}

export function recordMotion(list) {
  // A preference change can land between LiveView's capture and patch.
  const motionAllowed = () => window.matchMedia("(prefers-reduced-motion: no-preference)").matches
  const panel = list.closest(".dj-source-panel")
  const active = new Set()
  const style = getComputedStyle(panel)
  const token = name => style.getPropertyValue("--motion-" + name).trim()
  const timings = {
    enter: {duration: parseFloat(token("disclosure")), easing: token("out")},
    move: {duration: parseFloat(token("disclosure")), easing: token("standard")},
    exit: {duration: parseFloat(token("exit")), easing: token("in")}
  }
  // Apply easing within each phase. Easing the whole disclosure also
  // accelerates a zero-opacity keyframe and makes both names legible at once.
  const leave = timings.exit.duration
  const arrival = {delay: leave, fill: "backwards", duration: Math.max(0, timings.enter.duration - leave)}
  let leaving
  let previous
  let interaction

  function release() {
    interaction?.abort()
    interaction = null
  }

  function play(node, kind, frames, options) {
    const animation = node.animate(frames, {
      id: "record-" + kind, ...timings[kind], ...options
    })
    if (!interaction) {
      // The old titles live outside the scroller. Retire them as soon as
      // the DJ interacts with a new row. Ignore our own scroll reset.
      interaction = new AbortController()
      const options = {signal: interaction.signal, passive: true}
      const top = list.scrollTop
      list.addEventListener("scroll", () => { if (list.scrollTop !== top) stop() }, options)
      list.addEventListener("pointerdown", stop, options)
      list.addEventListener("keydown", stop, options)
    }
    active.add(animation)
    animation.oncancel = animation.onfinish = () => {
      active.delete(animation)
      if (!active.size) release()
      if (leaving === node) {
        node.remove()
        leaving = null
      }
    }
  }

  function stop() {
    release()
    for (const animation of active) animation.cancel()
    active.clear()
    leaving?.remove()
    leaving = null
    previous = null
  }

  return {
    capture() {
      if (!motionAllowed() || !list.clientHeight || !Number.isFinite(timings.enter.duration)) return
      previous = titles(list)
    },
    update(skip = false) {
      const before = previous
      previous = null
      if (!motionAllowed() || !list.clientHeight) return stop()
      if (!before || skip) return
      const after = titles(list).visible
      const order = [...before.visible.keys()]
      if (order.length === after.size && [...after.keys()].every((id, i) => id === order[i])) return
      stop()
      const panelBox = panel.getBoundingClientRect()
      const layer = document.createElement("div")
      layer.className = "dj-leaving-records"
      layer.setAttribute("aria-hidden", "true")
      layer.inert = true
      layer.style.top = before.bounds.top - panelBox.top + "px"
      layer.style.height = before.bounds.height + "px"
      for (const [id, {rect, text}] of before.visible) {
        if (after.has(id)) continue
        const ghost = document.createElement("span")
        ghost.textContent = text
        ghost.style.left = rect.left - panelBox.left + "px"
        ghost.style.top = rect.top - before.bounds.top + "px"
        ghost.style.width = rect.width + "px"
        ghost.style.height = rect.height + "px"
        layer.append(ghost)
      }
      if (layer.childElementCount) {
        leaving = layer
        panel.append(layer)
        play(layer, "exit", [{opacity: .8}, {opacity: 0, transform: "translateX(-8px)"}])
      }
      const phase = leaving ? arrival : undefined
      for (const [id, {title, rect}] of after) {
        const old = before.visible.get(id)
        if (!old) {
          play(title, "enter", [{opacity: 0, transform: "translateX(8px)"},
            {opacity: 1, transform: "none"}], phase)
        } else {
          const y = Math.max(-18, Math.min(18, old.rect.top - rect.top))
          if (Math.abs(y) > 1) play(title, "move", [
            {opacity: phase ? 0 : .48, transform: `translateY(${y}px)`}, {opacity: 1, transform: "none"}
          ], phase)
        }
      }
    },
    stop
  }
}
