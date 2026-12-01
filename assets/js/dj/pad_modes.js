// The pads under each deck play one bank at a time: Cues, Loop or FX. The tabs
// follow the ARIA tabs pattern (arrows move, Home/End jump, one tab in the Tab
// order) and the choice is remembered per deck. Hidden banks still answer their
// keys and MIDI: switching tabs only changes what the hand sees.

export const PAD_MODES = Object.freeze(["cues", "loop", "fx"])
const DEFAULT_MODE = "fx"
const modeKey = d => `beatgrid:pad-mode:${d}`

export function mountPadModes({doc, storage = null, decks = ["a", "b"]}) {
  const aborts = new AbortController()
  const tab = (d, mode) => doc.getElementById(`dj-padmode-${d}-${mode}`)
  const panel = tabEl => tabEl && doc.getElementById(tabEl.getAttribute("aria-controls"))

  function show(d, mode, {focus = false, remember = true} = {}) {
    for (const m of PAD_MODES) {
      const t = tab(d, m), p = panel(t)
      if (!t || !p) continue
      const on = m === mode
      t.setAttribute("aria-selected", String(on))
      t.tabIndex = on ? 0 : -1
      p.hidden = !on
      if (on && focus) t.focus()
    }
    doc.getElementById(`dj-pads-client-${d}`)?.setAttribute("data-mode", mode)
    if (!remember) return
    try {
      storage?.setItem(modeKey(d), mode)
    } catch { /* refused storage: the choice holds for this session */ }
  }

  for (const d of decks) {
    let saved = null
    try {
      saved = storage?.getItem(modeKey(d))
    } catch { /* refused storage: start on the default bank */ }
    show(d, PAD_MODES.includes(saved) ? saved : DEFAULT_MODE, {remember: false})
    PAD_MODES.forEach((mode, i) => {
      const t = tab(d, mode)
      t?.addEventListener("click", () => show(d, mode), {signal: aborts.signal})
      t?.addEventListener("keydown", e => {
        const to = {ArrowRight: i + 1, ArrowLeft: i - 1, Home: 0, End: PAD_MODES.length - 1}[e.key]
        if (to == null) return
        e.preventDefault()
        show(d, PAD_MODES[(to + PAD_MODES.length) % PAD_MODES.length], {focus: true})
      }, {signal: aborts.signal})
    })
  }

  return {show, destroy: () => aborts.abort()}
}
