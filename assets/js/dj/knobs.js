// The rotary knobs: the invisible range input under each dial is the model, so mouse,
// wheel, keyboard and the controller all end in the same value. `drive` says what each
// input does to the sound; showing a value the engine already has never drives it again.
import {paintFilter} from "./effect_feedback.js"
import {softTakeover} from "./soft_takeover.js"

const SWEEP = 270

export function mountKnobs({doc, root, drive}) {
  const events = new AbortController(), {signal} = events
  const hands = new Map() // id of the input → whether the physical knob has reached it

  function render(knob, input) {
    const min = Number(input.min), max = Number(input.max), value = Number(input.value)
    const t = max > min ? (value - min) / (max - min) : 0
    const accent = knob.dataset.accent || "#8b7bf0"
    const track = "rgba(255,255,255,.08)"
    const face = knob.querySelector(".dj-knob-face")
    const rotor = knob.querySelector(".dj-knob-rotor")
    const number = knob.querySelector(".dj-knob-num")
    const v = t * SWEEP
    if (face && knob.dataset.bipolar === "true") {
      const lo = Math.min(SWEEP / 2, v), hi = Math.max(SWEEP / 2, v)
      face.style.background = `conic-gradient(from -135deg, ${track} 0deg ${lo}deg, ${accent} ${lo}deg ${hi}deg, ${track} ${hi}deg ${SWEEP}deg, transparent ${SWEEP}deg)`
    } else if (face) {
      face.style.background = `conic-gradient(from -135deg, ${accent} 0deg ${v}deg, ${track} ${v}deg ${SWEEP}deg, transparent ${SWEEP}deg)`
    }
    if (rotor) rotor.style.transform = `rotate(${-135 + v}deg)`
    if (number) number.textContent = `${value}${knob.dataset.unit || ""}`
    const response = input.getAttribute("aria-controls")
    if (response) paintFilter(input, doc.getElementById(response))
  }

  function wire(knob) {
    const input = knob.querySelector(".dj-knob-native")
    if (!input) return
    const on = (type, run, options) => input.addEventListener(type, run, {signal, ...options})
    const min = Number(input.min), max = Number(input.max), span = max - min
    const commit = value => {
      const next = Math.max(min, Math.min(max, Math.round(value)))
      if (String(next) === input.value) return
      input.value = next
      input.dispatchEvent(new Event("input", {bubbles: true}))
    }
    on("input", () => {
      drive[input.id]?.(Number(input.value) / 100)
      render(knob, input)
    })
    let pointer = null, startY = 0, startValue = 0
    on("pointerdown", e => {
      if (e.button !== 0 || pointer !== null) return
      input.setPointerCapture(e.pointerId)
      pointer = e.pointerId
      startY = e.clientY
      startValue = Number(input.value)
      e.preventDefault()
    })
    on("pointermove", e => {
      if (e.pointerId === pointer) commit(startValue + ((startY - e.clientY) / 150) * span)
    })
    for (const type of ["pointerup", "pointercancel", "lostpointercapture"]) {
      on(type, e => { if (e.pointerId === pointer) pointer = null })
    }
    on("wheel", e => {
      e.preventDefault()
      commit(Number(input.value) + (e.deltaY < 0 ? 1 : -1) * (span / 40))
    }, {passive: false})
    on("dblclick", () => commit(knob.dataset.bipolar === "true" ? (min + max) / 2 : min))
    if (input.getAttribute("aria-keyshortcuts") === "0") on("keydown", e => {
      if (e.key !== "0" || e.ctrlKey || e.altKey || e.metaKey || e.shiftKey) return
      e.preventDefault()
      e.stopPropagation()
      commit(0)
    })
    render(knob, input)
  }

  for (const knob of root.querySelectorAll("[data-knob]")) wire(knob)

  // A value the engine reports: redraw without driving it back.
  function show(id, value) {
    const input = doc.getElementById(id)
    input.value = value
    render(input.closest("[data-knob]"), input)
  }

  return {
    show,
    // A physical knob at 0..1 over the whole range. It rests anywhere while the screen goes
    // on, so it drives only after reaching the value on screen; "away" says it has not.
    turn(id, t) {
      const input = doc.getElementById(id), min = Number(input.min), span = Number(input.max) - min
      if (!hands.has(id)) hands.set(id, softTakeover())
      const answer = hands.get(id)(t, Math.max(1 / 127, 1 / span), (Number(input.value) - min) / span)
      if (answer !== "takes") return answer
      const value = Math.round(min + t * span)
      drive[id](value / 100)
      show(id, value)
      return answer
    },
    // The physical knobs now stand for other inputs.
    letGo() { hands.clear() },
    zero(id) {
      drive[id](0)
      show(id, 0)
    },
    destroy() { events.abort() }
  }
}
