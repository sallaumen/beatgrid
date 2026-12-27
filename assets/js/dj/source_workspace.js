import {mountNight} from "./night_map.js"

// During debounce the form already shows the new search or BPM range while
// the mounted rows still belong to the previous one. Then LiveView marks
// changes and explicit page/sort actions as loading until the patch lands.
export function libraryReady(doc = document) {
  const query = doc.getElementById("dj-lib-query")
  if (!query || query.value !== doc.getElementById("dj-lib-list")?.dataset.query) return false
  if (query.form.matches(".phx-change-loading, .phx-submit-loading")) return false
  if (query.form.querySelector(".phx-click-loading") || doc.querySelector("#dj-lib-pages .phx-click-loading")) return false
  for (const field of query.form.querySelectorAll('input[type="number"]')) {
    if (field.value === field.defaultValue) continue
    if (!field.defaultValue || field.valueAsNumber !== Number(field.defaultValue)) return false
  }
  return true
}

// Keep both views on the same mounted decks, sources and audio elements.
export function mountSourceWorkspace(booth, context) {
  const doc = booth.ownerDocument
  const win = doc.defaultView
  const available = win.matchMedia("(min-width: 64rem) and (min-height: 36rem)")
  const events = new AbortController()
  const options = {signal: events.signal}
  const desk = booth.querySelector("#dj-mix-focus")
  const sources = booth.querySelector("#dj-source-focus")
  const search = () => booth.querySelector("#dj-lib-query")
  const nightButton = booth.querySelector("#dj-night-focus")
  const inNight = () => booth.dataset.sourceFocus === "night"
  const night = nightButton && mountNight({...context, booth, wide: available, openSources, showDesk})
  let previous = false
  const inSources = () => booth.dataset.sourceFocus === "true"
  const catalog = booth.querySelector("#dj-lib-list")
  let pendingEntry = null

  function enterResults() {
    if (pendingEntry === null || !libraryReady(doc)) return
    if (doc.activeElement === search() && search().value === pendingEntry) {
      catalog.querySelector("[data-dj-entry] .dj-source-identity a")?.focus()
    }
    pendingEntry = null
  }

  // A sort or filter can change the results without changing the query.
  const results = new MutationObserver(enterResults)
  results.observe(catalog, {attributes: true, attributeFilter: ["data-revision"]})
  for (const event of ["input", "blur"]) {
    search().addEventListener(event, () => { pendingEntry = null }, options)
  }

  // LiveView preserves the value if the DJ returns to the input before
  // the clear patch. Clear immediately so the next keystroke starts fresh.
  search().form.addEventListener("click", event => {
    if (event.target.closest?.("#dj-lib-clear")) search().value = ""
  }, options)

  function browseRows(event, target) {
    if (event.shiftKey || !["ArrowUp", "ArrowDown"].includes(event.key)) return
    const down = event.key === "ArrowDown"
    if (target === search() && down) {
      event.preventDefault()
      pendingEntry = target.value
      enterResults()
      return
    }
    const row = target.closest?.("[data-dj-entry]")
    if (!row || !booth.contains(row)) return
    const list = row.parentElement
    event.preventDefault()
    const step = focused => {
      // Prepending rows can blur the button during the DOM patch.
      if (doc.activeElement !== target && !(focused === target && doc.activeElement === doc.body)) return
      const neighbor = down ? row.nextElementSibling : row.previousElementSibling
      if (!neighbor) return
      const deck = target.getAttribute("phx-value-deck")
      const column = deck ? `button[phx-value-deck="${deck}"]` : ".dj-source-identity a"
      // A verse hit offers a second load button for the same deck.
      const verse = target.hasAttribute("phx-value-at_ms") && neighbor.querySelector(column + "[phx-value-at_ms]")
      const next = verse || neighbor.querySelector(column)
      if (next?.disabled) neighbor.querySelector(".dj-source-identity a")?.focus()
      else next?.focus()
    }
    if (down ? row.nextElementSibling : row.previousElementSibling) return step()
    if (list === catalog && catalog.requestLibraryPage?.(down, step)) return
    if (!down) {
      const heading = list === catalog ? search() : booth.querySelector("#dj-queue-title button")
      heading.focus()
    }
  }

  function setSources(active) {
    if (inNight()) night.close()
    booth.dataset.sourceFocus = String(active)
    nightButton?.setAttribute("aria-pressed", "false")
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
    if (inSources() || inNight()) setSources(false)
  }

  booth.addEventListener("dj:locate-queue-track", event => event.target.focus(), options)
  function toggleNight() {
    if (!night) return
    if (inNight()) {
      if (previous && available.matches) openSources()
      else { showDesk(); nightButton.focus({preventScroll: true}) }
      return
    }
    previous = inSources()
    booth.querySelector('#dj-preflight-toggle[aria-expanded="true"]')?.click()
    booth.dataset.sourceFocus = "night"
    for (const button of [desk, sources, nightButton]) button.setAttribute("aria-pressed", String(button === nightButton))
    night.open()
  }

  nightButton?.addEventListener("click", toggleNight, options)
  sources.addEventListener("click", openSources, options)
  desk.addEventListener("click", showDesk, options)
  available.addEventListener("change", event => {
    // The night has its own phone layout; the sources only stand beside the decks when wide.
    if (!event.matches && inSources()) showDesk()
  }, options)
  win.addEventListener("keydown", event => {
    if (event.defaultPrevented || event.isComposing ||
        event.altKey || event.ctrlKey || event.metaKey || doc.querySelector("dialog[open]")) return
    const target = event.target
    if (target.closest?.("#dj-preflight, [role=dialog]")) return
    const field = target.matches?.("input, textarea, select, [contenteditable=true]") && !target.closest(".dj-record-map") || target.isContentEditable
    if (night && !field && event.key.toLowerCase() === "m" && !event.shiftKey) {
      event.preventDefault()
      if (!event.repeat) toggleNight()
      return
    }
    if (inNight() && night.key(event)) return
    const filters = booth.querySelector("#dj-lib-filters[open]")
    if (event.key === "Escape" && filters) {
      event.preventDefault()
      filters.open = false
      filters.querySelector("summary").focus()
      return
    }
    // The library is also usable in Mesa, even without a workspace switch.
    if (event.key === "Escape" && target === search() && target.value) {
      event.preventDefault()
      target.value = ""
      target.dispatchEvent(new Event("input", {bubbles: true}))
      return
    }
    browseRows(event, target)
    if (!available.matches || event.defaultPrevented) return
    const editing = target.matches?.("input:not([type=range]), textarea, select") || target.isContentEditable
    if (event.key === "/" && !editing) {
      event.preventDefault()
      if (!event.repeat) openSources()
    } else if (event.key === "Escape" && inSources() && (!editing || target === search())) {
      event.preventDefault()
      showDesk()
      sources.focus({preventScroll: true})
    }
  }, options)
  return {inSources, inNight, showDesk, refreshNight: () => night?.refresh(), destroy() { night?.destroy(); results.disconnect(); events.abort() }}
}
