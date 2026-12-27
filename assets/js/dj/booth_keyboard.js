// Booth shortcuts and the pointer-to-keyboard handoff for its faders.

// Whether the focused control uses this key itself. A field that takes typing keeps every
// key. The FX sheet stays open over a playing record, so its tabs, switches, sliders and
// scrolling catalog keep only Space and the named keys (arrows, Home, End, Page, Enter, Tab,
// Escape): every shortcut character still reaches the booth from there. A record overview,
// which keeps focus after a click so the arrows can seek, follows the same rule.
export function controlKeepsKey(target, key) {
  if (!target?.tagName) return false
  const {tagName, type} = target
  const shares = Boolean(target.closest?.("#dj-fxsheet") || target.closest?.(".dj-record-map"))
  const input = tagName === "INPUT" && !(shares && (type === "range" || type === "checkbox"))
  if (input || tagName === "TEXTAREA" || tagName === "SELECT" || target.isContentEditable) return true
  return shares && (key.length > 1 || key === " ")
}

export function standbyStatus(deck) {
  const side = deck.id.toUpperCase()
  if (deck.el.error) return `Falha no deck ${side}`
  return deck.ready() ? `${side} pronto · troca manual` : `Carregando ${side}…`
}

export function mountBoothKeyboard(booth, rehearsal) {
  const doc = rehearsal.ownerDocument
  const surface = rehearsal.closest("#dj-booth")
  let pointerPicker = null
  const keys = e => {
    pointerPicker = null
    if (rehearsal.open || e.defaultPrevented || e.isComposing || e.metaKey || e.ctrlKey || e.altKey) return
    const t = e.target
    if (t?.closest?.("#dj-show-history:popover-open")) return
    // Safari hands a clicked button's focus to the page's <main>: an ancestor of the
    // booth is as neutral as the body.
    if (t?.tagName && t !== doc.body && t !== doc.documentElement && !surface.contains(t) && !t.contains?.(surface)) return
    if (controlKeepsKey(t, e.key)) return
    const k = e.key.toLowerCase()
    if (e.repeat && ["t", "x", "a", "e", "s", "r", "p", "u", "g", "n"].includes(k)) return e.preventDefault()
    if (/^[123]$/.test(k) && !e.shiftKey) {
      const row = surface.querySelector(`[data-standby="${k}"]:enabled`)
      if (!row?.getClientRects().length || doc.querySelector("dialog[open]")) return
      e.preventDefault()
      if (!e.repeat) {
        row.click()
        focusWhenReady(row)
      }
      return
    }
    const throwKind = {e: "eco", s: "salao", r: "radio", p: "plateia", u: "subida", g: "pingpong"}[k]
    if (k === "t") {
      booth.actFire()
      // This may be the record going on air: the arrows go back to the crossfader.
      if (t?.closest?.(".dj-record-map")) t.blur()
    } else if (k === "w") {
      // Holding W postpones one second per key repeat.
      booth.actPostpone(1_000)
    } else if (k === "x") {
      booth.actCancel()
    } else if (k === "a") {
      booth.actAuto()
    } else if (throwKind) {
      // The one-click effects on the deck on air (E S R P U G); Shift sends it to the other deck.
      booth.actThrow(throwKind, e.shiftKey)
    } else if (k === "n") {
      // Not this one: Auto's next effect leaves the roteiro (again, it comes back).
      booth.actSkipFx(e.shiftKey)
    } else if (k === "?") {
      booth.keys.toggle()
    } else if (k === "," || k === ".") {
      // The < > pair, unshifted on every layout: previous / next sung line.
      booth.actLyricStep(k === "." ? 1 : -1)
    } else if (e.key === "ArrowLeft" || e.key === "ArrowRight") {
      const pos = booth.engine.snapshot().xfadePos
      booth.engine.setCrossfader(Math.min(1, Math.max(0, pos + (e.key === "ArrowRight" ? 0.06 : -0.06))))
    } else {
      return
    }
    e.preventDefault()
  }
  const finishSlider = e => {
    const t = e.target
    if (t?.tagName !== "INPUT" || t.type !== "range" || !surface.contains(t)) return
    if (rehearsal.open || t.closest?.(".dj-record-map") || t.closest?.("#dj-fxsheet")) t.focus({preventScroll: true})
    else t.blur()
  }
  const events = new AbortController()
  // Keep the second stroke deliberate. Move focus only once the requested
  // deck is ready, and abandon the handoff on any intervening input.
  let pending
  const cancel = () => { pending = null }
  doc.addEventListener("pointerdown", cancel, {signal: events.signal})
  doc.addEventListener("keydown", cancel, {signal: events.signal})
  // Only number shortcuts hand over focus. Holding Enter on a row must
  // never turn a repeated keydown into a cut.
  function focusWhenReady(row) {
    const choice = pending = {until: performance.now() + 3000}
    const deck = row.getAttribute("phx-value-deck")
    const id = row.getAttribute("phx-value-track_id")
    const focus = () => {
      if (events.signal.aborted || pending !== choice || performance.now() > choice.until) return
      const cut = surface.querySelector("[data-dj-fire=cut]:enabled")
      const receiver = booth.engine.decks[deck]
      if (receiver.trackId === id && receiver.ready() && !receiver.el.error && cut?.getClientRects().length) {
        cut.focus()
        cancel()
      } else doc.defaultView.requestAnimationFrame(focus)
    }
    doc.defaultView.requestAnimationFrame(focus)
  }
  const options = {signal: events.signal}
  doc.defaultView.addEventListener("keydown", keys, options)
  // The keyboard may still be typing a set name after the first native
  // change event. Only a pointer choice returns control to the transport.
  doc.addEventListener("pointerdown", e => {
    pointerPicker = e.target.closest?.("#dj-set-picker select")
  }, options)
  doc.addEventListener("change", e => {
    if (e.target === pointerPicker) e.target.blur()
    pointerPicker = null
  }, options)
  doc.addEventListener("pointerup", finishSlider, options)
  return () => events.abort()
}
