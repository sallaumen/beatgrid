// The position of the control is independent of the deck levels, curve and master signal.
export function mountCrossfader(mixer, move) {
  const input = mixer.querySelector("#dj-xfader")
  const slot = input.parentElement
  const readout = mixer.querySelector("#dj-cross-position")
  const stops = [...mixer.querySelectorAll("[data-cross-target]")]
  input.addEventListener("input", () => move(Number(input.value) / 100))
  for (const stop of stops) {
    stop.addEventListener("click", () => {
      if (stop.getAttribute("aria-pressed") !== "true") move(Number(stop.dataset.crossTarget) / 100)
    })
  }

  let last
  return pos => {
    const value = Math.round(pos * 100)
    // A glide or a 7-bit MIDI fader can round to center before it reaches center.
    const stop = pos === 0 || pos === 0.5 || pos === 1 ? value : null
    const side = pos < 0.5 ? "A" : "B"
    const rounded = Math.round(Math.abs(pos - 0.5) * 200)
    let distance = String(rounded)
    if (stop === null && rounded === 0) distance = "<1"
    if (stop === null && rounded === 100) distance = ">99"
    const text = stop === 50 ? "Centro" : distance + "% " + side
    if (input.value !== String(value)) input.value = value
    if (last === text) return
    last = text
    const description = stop === null ? distance + "% para " + side : text
    input.setAttribute("aria-valuetext", description)
    readout.textContent = text
    readout.dataset.side = stop === 50 ? "" : side
    slot.dataset.side = readout.dataset.side
    slot.style.setProperty("--distance", String(Math.abs(value - 50) / 50))
    for (const button of stops) {
      const pressed = String(stop === Number(button.dataset.crossTarget))
      if (button.getAttribute("aria-pressed") !== pressed) button.setAttribute("aria-pressed", pressed)
    }
  }
}
