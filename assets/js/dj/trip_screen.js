// Modo Viagem: the same engine on a clean screen. Its big buttons run the keyboard's
// actions. Clicks are delegated from the document because LiveView patches the toggle.
import {fmt, paintText} from "./paint.js"
import {drawEnvelope} from "./record_map.js"
import {tripTransitionLabel, tripTransportLabel, tripVersionPath} from "./trip_identity.js"

// "Respiro · próxima em 8s" is a sentence and a number: the number is what is read from afar.
export function splitCountdown(text) {
  const [, words, number] = text.match(/^(.*?)(\d[\d:]*s?)?$/)
  return [words, number || ""]
}

export function mountTrip({doc, engine, actions, clearToast, accents}) {
  const byId = id => doc.getElementById(id)
  const dialog = byId("dj-trip")
  const events = new AbortController(), {signal} = events
  const wave = byId("trip-wave")
  const [canvas, ahead, head, fire] = wave.children
  let drawn = ""

  function paintWave(active, snap, peaks) {
    const {clientWidth, clientHeight} = canvas, ratio = doc.defaultView.devicePixelRatio || 1
    const key = [active && snap[active].trackId, peaks?.length || 0, clientWidth, clientHeight].join()
    if (key !== drawn) {
      drawn = key
      canvas.width = clientWidth * ratio
      canvas.height = clientHeight * ratio
      drawEnvelope(canvas, active && peaks, accents[active], Math.round(3 * ratio))
    }
    const total = active ? snap[active].durMs : 0
    const at = ms => Math.min(100, Math.max(0, 100 * ms / total)) + "%"
    head.hidden = !total
    ahead.style.left = head.style.left = total ? at(snap[active].posMs) : "0%"
    const fireMs = total && snap.auto ? engine.firePointMs() : null
    fire.hidden = !Number.isFinite(fireMs)
    if (!fire.hidden) fire.style.left = at(fireMs)
  }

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
    countdown(text, color) {
      const el = byId("trip-countdown"), [words, number] = splitCountdown(text)
      paintText(el.firstElementChild, words)
      paintText(el.lastElementChild, number)
      el.style.color = color
    },
    paint({tracks, hint, waves}) {
      if (!dialog.open) return
      const snap = engine.snapshot(), active = snap.activeDeck
      const track = active && tracks[active], next = hint?.track
      const candidates = [tracks.a, tracks.b, next]
      const text = (id, value) => paintText(byId(id), value)
      text("trip-transport-label", tripTransportLabel(snap, active && engine.decks[active]))
      text("trip-title", track ? track.title : "—")
      // A long name takes a smaller size instead of losing its end behind the wave.
      byId("trip-title").toggleAttribute("data-long", (track?.title.length || 0) > 48)
      text("trip-artist", track?.artist || "")
      text("trip-version", tripVersionPath(track, candidates))
      text("trip-pos", active && snap[active].durMs ? `${fmt(snap[active].posMs)} / ${fmt(snap[active].durMs)}` : "")
      paintWave(active, snap, waves[active]?.peaks)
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
