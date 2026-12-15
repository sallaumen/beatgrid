// Native details own disclosure, focus order and mutual exclusion. Only the
// floating workbench needs viewport placement and light dismissal.
export function mountBoothTools(root) {
  const events = new AbortController()
  const capture = {capture: true, signal: events.signal}
  const transition = root.querySelector("#dj-details-trans")
  const openTool = () => root.querySelector(":scope > details[open]")
  let docked
  let tabbing = false

  const layout = () => {
    const embedded = getComputedStyle(root).getPropertyValue("--tools-docked").trim() === "1"
    if (embedded !== docked) {
      docked = embedded
      delete root.dataset.side
      const current = openTool()
      if (embedded && !current) transition.open = true
      if (!embedded && current) current.open = false
    }
    const open = openTool()
    if (docked || !open) return
    const bar = root.getBoundingClientRect()
    const trigger = open.querySelector("summary").getBoundingClientRect()
    const body = open.querySelector(".dj-tool-body")
    const frame = root.closest("#workspace-content")?.getBoundingClientRect()
    const below = Math.min(innerHeight, frame?.bottom ?? innerHeight) - bar.bottom
    const above = bar.top - Math.max(0, frame?.top ?? 0)
    const up = below < Math.min(body.scrollHeight + 12, above)
    root.dataset.side = up ? "above" : "below"
    root.style.setProperty("--tool-space", Math.max(0, (up ? above : below) - 8) + "px")
    root.style.setProperty("--tool-left", Math.max(0, Math.min(trigger.left - bar.left, bar.width - body.offsetWidth)) + "px")
  }

  const dismissOutside = event => {
    if (!docked && !root.contains(event.target)) {
      const open = openTool()
      if (open) open.open = false
    }
  }
  root.addEventListener("toggle", layout, capture)
  // Docked, the tools are tabs: clicking the open one keeps it open.
  root.addEventListener("toggle", event => {
    if (docked && event.target.parentElement === root && !openTool()) event.target.open = true
  }, capture)
  document.addEventListener("pointerdown", event => {
    tabbing = false
    dismissOutside(event)
  }, capture)
  // WebKit can focus the outer workspace between pointerdown and click on a
  // button. Only keyboard traversal should dismiss the tool by moving focus.
  document.addEventListener("focusin", event => {
    if (tabbing || !root.getClientRects().length) dismissOutside(event)
  }, capture)
  document.addEventListener("keydown", event => {
    tabbing = event.key === "Tab"
    if (event.key !== "Escape" || docked || !root.getClientRects().length || document.querySelector("dialog[open]")) return
    const open = openTool()
    if (!open) return
    event.preventDefault()
    event.stopPropagation()
    open.open = false
    open.querySelector("summary").focus({preventScroll: true})
  }, capture)
  const observer = new ResizeObserver(layout)
  observer.observe(root)
  window.addEventListener("resize", layout, {signal: events.signal})
  layout()
  return () => {
    events.abort()
    observer.disconnect()
  }
}

// The armed hint's transition is the one T fires: its chip carries the key.
export function markPlanned(buttons, type) {
  for (const button of buttons) {
    const planned = button.dataset.djFire === type
    if (button.dataset.planned === String(planned)) continue
    button.dataset.planned = String(planned)
    if (planned) button.setAttribute("aria-keyshortcuts", "T")
    else button.removeAttribute("aria-keyshortcuts")
  }
}

// A second press can already point the other way while the first handoff
// is still audible. Only the engine's confirmed destination owns this label.
export function mountHandoff(buttons, label, caption) {
  let live
  function clear() {
    if (!live) return
    delete live.dataset.live
    live.removeAttribute("aria-current")
    label.textContent = "Crossfader"
    caption.textContent = "Direção"
    live = null
  }
  return {
    get active() { return !!live },
    start({deck, type}) {
      clear()
      live = buttons.find(button => button.dataset.djFire === type)
      if (!live) return
      live.dataset.live = "true"
      live.setAttribute("aria-current", "true")
      label.textContent = live.textContent.trim() + (deck === "b" ? " A → B" : " B → A")
      caption.textContent = "Ao clicar"
    },
    clear
  }
}
