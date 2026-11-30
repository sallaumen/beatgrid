// Keep both views on the same mounted decks, sources and audio elements.
export function mountSourceWorkspace(booth) {
  const doc = booth.ownerDocument
  const win = doc.defaultView
  const available = win.matchMedia("(min-width: 64rem) and (min-height: 36rem)")
  const events = new AbortController()
  const options = {signal: events.signal}
  const desk = booth.querySelector("#dj-mix-focus")
  const sources = booth.querySelector("#dj-source-focus")
  const search = () => booth.querySelector("#dj-lib-query")
  const inSources = () => booth.dataset.sourceFocus === "true"

  function setSources(active) {
    booth.dataset.sourceFocus = String(active)
    desk.setAttribute("aria-pressed", String(!active))
    sources.setAttribute("aria-pressed", String(active))
  }

  function openSources() {
    if (!available.matches) return
    booth.querySelector('#dj-preflight-toggle[aria-expanded="true"]')?.click()
    setSources(true)
    search().focus({preventScroll: true})
  }

  function showDesk() {
    if (inSources()) setSources(false)
  }

  sources.addEventListener("click", openSources, options)
  desk.addEventListener("click", showDesk, options)
  available.addEventListener("change", event => {
    if (!event.matches) showDesk()
  }, options)
  win.addEventListener("keydown", event => {
    if (!available.matches || event.defaultPrevented || event.isComposing ||
        event.altKey || event.ctrlKey || event.metaKey || doc.querySelector("dialog[open]")) return
    const target = event.target
    if (target.closest?.("#dj-preflight, [role=dialog]")) return
    const editing = target.matches?.("input:not([type=range]), textarea, select") || target.isContentEditable
    if (event.key === "/" && !editing) {
      event.preventDefault()
      if (!event.repeat) openSources()
    } else if (event.key === "Escape" && inSources() && (!editing || target === search())) {
      event.preventDefault()
      if (target === search() && target.value) {
        target.value = ""
        target.dispatchEvent(new Event("input", {bubbles: true}))
      } else {
        showDesk()
        sources.focus({preventScroll: true})
      }
    }
  }, options)
  return {showDesk, destroy() { events.abort() }}
}
