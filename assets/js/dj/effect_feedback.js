import {filterCutoffHz} from "./deck_mix.js"

const kilohertz = new Intl.NumberFormat("pt-BR", {maximumFractionDigits: 2})

export function describeFilter(position) {
  if (position === 0) return {label: "Filtro aberto", frequency: "", path: "M0 2H48", mirrored: false}

  const hertz = filterCutoffHz(position)
  const frequency = hertz >= 1000 ? `${kilohertz.format(hertz / 1000)} kHz` : `${Math.round(hertz)} Hz`
  // The knee uses the same logarithmic frequency axis for either side of the dial.
  const x = 48 * Math.log(hertz / 10) / Math.log(2000)
  const mirrored = position > 0
  const knee = Math.round(mirrored ? 48 - x : x)
  const path = `M-4 2H${knee - 3}q3 0 5 3l5 6h48`
  return {label: mirrored ? "Corta graves" : "Corta agudos", frequency, path, mirrored}
}

export function paintFilter(input, readout) {
  const value = Number(input.value)
  const {label, frequency, path, mirrored} = describeFilter(value / 100)
  readout.dataset.engaged = String(value !== 0)
  readout.querySelector("[data-filter-label]").textContent = label
  readout.querySelector("[data-filter-frequency]").textContent = frequency
  const curve = readout.querySelector("[data-filter-curve]")
  curve.setAttribute("d", path)
  curve.setAttribute("transform", mirrored ? "translate(48 0) scale(-1 1)" : "")
  input.setAttribute("aria-valuetext", value ? `${label}, ${frequency}, ${Math.abs(value)}%` : label)
}

export function paintTransitionEcho(light, {deck, on, delayMs}) {
  if (on) light.style.setProperty("--echo-interval", `${delayMs}ms`)
  light.dataset.on = String(on)
  light.querySelector("[data-echo-label]").textContent = on ? `${deck.toUpperCase()} · ${delayMs} ms` : "Encerrado"
}
