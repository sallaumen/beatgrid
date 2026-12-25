// The auto-scratch panel: hold the pad and the deck that is NOT on air scratches the
// chosen pattern; the panel's fader mirrors the one crossfader of the desk.
import {paintText} from "./paint.js"

const CYCLES = ["½", "1", "2", "4"]
const REFUSED = {empty: "deck sem faixa", not_ready: "aguarde a faixa carregar", held: "solte o prato primeiro",
  busy: "espere a passagem terminar"}

export function mountScratchPanel({doc, win, engine, log}) {
  const byId = id => doc.getElementById(id)
  const events = new AbortController(), {signal} = events
  const pad = byId("dj-scratch-pad"), rate = byId("dj-scratch-rate"), fader = byId("dj-scratch-xfader")
  const patterns = [...doc.querySelectorAll("[data-dj-scratch-pat]")]
  let pattern = "baby", held = null

  function target() {
    const air = engine.audibleDeck()
    if (air) return air === "a" ? "b" : "a"
    if (engine.decks.b.trackId != null) return "b"
    return engine.decks.a.trackId != null ? "a" : "b"
  }

  for (const button of patterns) button.addEventListener("click", () => {
    pattern = button.dataset.djScratchPat
    for (const other of patterns) other.dataset.on = String(other === button)
  }, {signal})

  rate.addEventListener("input", () => {
    const step = Number(rate.value), cycles = CYCLES[step - 1]
    byId("dj-scratch-division").value = cycles
    rate.setAttribute("aria-valuetext", `${cycles} ${step <= 2 ? "ciclo" : "ciclos"} por batida`)
    engine.setAutoScratchRate("a", step)
    engine.setAutoScratchRate("b", step)
  }, {signal})

  pad.addEventListener("mousedown", event => {
    event.preventDefault()
    if (pad.dataset.on === "true") return
    engine.resume()
    const deck = target(), started = engine.startAutoScratch(deck, pattern)
    if (!started.ok) return log(`scratch: ${REFUSED[started.reason] || "indisponível"}`)
    held = deck
    pad.dataset.on = "true"
  }, {signal})
  win.addEventListener("mouseup", () => {
    if (pad.dataset.on !== "true") return
    pad.dataset.on = "false"
    if (held) engine.stopAutoScratch(held)
    held = null
  }, {signal})

  fader.addEventListener("input", () => engine.setCrossfader(Number(fader.value) / 100), {signal})
  fader.addEventListener("pointerup", () => fader.blur(), {signal})

  return {
    crossfade(pos) {
      const value = Math.round(pos * 100)
      if (Number(fader.value) !== value) fader.value = value
    },
    // A load or a transition took the deck over: the pad must not look held.
    ended(deck) {
      if (held !== deck) return
      pad.dataset.on = "false"
      held = null
    },
    paint() {
      const deck = target()
      paintText(byId("dj-scratch-target"), engine.decks[deck].trackId != null ? `Deck ${deck.toUpperCase()}` : "—")
    },
    destroy() { events.abort() }
  }
}
