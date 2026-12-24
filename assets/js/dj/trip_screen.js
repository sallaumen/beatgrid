// Modo Viagem: the same engine on a clean screen. Its big buttons run the keyboard's
// actions. Clicks are delegated from the document because LiveView patches the toggle.
import {fmt, paintText} from "./paint.js"
import {tripTransitionLabel, tripTransportLabel, tripVersionPath} from "./trip_identity.js"

export function mountTrip({doc, engine, actions, clearToast}) {
  const byId = id => doc.getElementById(id)
  const dialog = byId("dj-trip")
  const events = new AbortController(), {signal} = events

  doc.addEventListener("click", event => {
    if (event.target.closest("#dj-trip-toggle")) {
      if (dialog.open) return
      clearToast("dj-toast")
      dialog.showModal()
      return
    }
    const act = event.target.closest("[data-trip]")?.dataset.trip
    if (act === "off") dialog.close()
    else if (act) actions[act]?.()
  }, {signal})
  dialog.addEventListener("close", () => clearToast("trip-toast"), {signal})

  return {
    get open() { return dialog.open },
    paint({tracks, hint}) {
      if (!dialog.open) return
      const snap = engine.snapshot(), active = snap.activeDeck
      const track = active && tracks[active], next = hint?.track
      const candidates = [tracks.a, tracks.b, next]
      const text = (id, value) => paintText(byId(id), value)
      text("trip-transport-label", tripTransportLabel(snap, active && engine.decks[active]))
      text("trip-title", track ? track.title : "—")
      text("trip-artist", track?.artist || "")
      text("trip-version", tripVersionPath(track, candidates))
      text("trip-pos", active && snap[active].durMs ? `${fmt(snap[active].posMs)} / ${fmt(snap[active].durMs)}` : "")
      text("trip-next", next ? next.title : "Sem próxima armada")
      text("trip-next-artist", next?.artist || "")
      text("trip-next-version", tripVersionPath(next, candidates))
      text("trip-next-transition", tripTransitionLabel(hint))
      text("trip-auto", snap.auto ? "AUTO: ligado" : "AUTO: desligado")
      byId("trip-auto").style.color = snap.auto ? "#ffb020" : ""
    },
    destroy() { events.abort() }
  }
}
