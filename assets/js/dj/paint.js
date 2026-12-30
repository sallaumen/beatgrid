// What every booth readout does: a clock text, a tenth with its comma, and writing only what changed
// (the paint loop runs each frame, and an equal write still costs a relayout).
export const fmt = ms => {
  if (ms == null || !isFinite(ms)) return "0:00"
  const t = Math.max(Math.floor(ms / 1000), 0)
  return `${Math.floor(t / 60)}:${String(t % 60).padStart(2, "0")}`
}

export const tenths = value => value.toFixed(1).replace(".", ",")

export const paintText = (element, value) => {
  if (element && element.textContent !== value) element.textContent = value
}
