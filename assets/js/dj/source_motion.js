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
  const motion = window.matchMedia("(prefers-reduced-motion: no-preference)")
  const panel = list.closest(".dj-source-panel")
  const active = new Set()
  const style = getComputedStyle(panel)
  const token = name => style.getPropertyValue("--motion-" + name).trim()
  const timings = {
    enter: {duration: parseFloat(token("disclosure")), easing: token("out")},
    move: {duration: parseFloat(token("disclosure")), easing: token("standard")},
    exit: {duration: parseFloat(token("exit")), easing: token("in")}
  }
  let previous

  function play(node, kind, frames, cleanup) {
    const animation = node.animate(frames, {
      id: "record-" + kind, ...timings[kind]
    })
    active.add(animation)
    animation.oncancel = animation.onfinish = () => {
      active.delete(animation)
      cleanup?.()
    }
  }

  function stop() {
    for (const animation of active) animation.cancel()
    active.clear()
    previous = null
  }

  return {
    capture() {
      if (!motion.matches || !list.clientHeight || !Number.isFinite(timings.enter.duration)) return
      previous = titles(list)
    },
    update(skip = false) {
      const before = previous
      previous = null
      if (!before || skip || !motion.matches || !list.clientHeight) return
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
        layer.append(ghost)
      }
      if (layer.childElementCount) {
        panel.append(layer)
        play(layer, "exit", [{opacity: .8}, {opacity: 0, transform: "translateX(-8px)"}],
          () => layer.remove())
      }
      for (const [id, {title, rect}] of after) {
        const old = before.visible.get(id)
        if (!old) {
          play(title, "enter", [{opacity: 0, transform: "translateX(8px)"},
            {opacity: 0, offset: .42}, {opacity: 1, transform: "none"}])
        } else {
          const y = Math.max(-18, Math.min(18, old.rect.top - rect.top))
          if (Math.abs(y) > 1) play(title, "move", [
            {opacity: .48, transform: `translateY(${y}px)`}, {opacity: 1, transform: "none"}
          ])
        }
      }
    },
    stop
  }
}
