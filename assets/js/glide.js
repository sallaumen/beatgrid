// A list that changes around the DJ slides each row from where it was on screen, so the eye
// keeps the one it was on. Read the places before the change, glide with the frame after it.
export function rowPlaces(rows, pane) {
  return new Map([...rows].map(row => [row.id, {row, y: row.offsetTop - pane.scrollTop}]))
}

export function glideRows(before, now, pane) {
  if (matchMedia("(prefers-reduced-motion: reduce)").matches) return
  const seen = y => y > -100 && y < pane.clientHeight
  for (const [id, {row, y}] of now) {
    const old = before.get(id)?.y
    if (old === undefined || old === y || !seen(y)) continue
    // From out of sight, only the side it came from.
    const by = seen(old) ? old - y : Math.sign(old - y) * 48
    row.animate([{transform: `translateY(${by}px)`}, {transform: "none"}],
      {duration: 200, easing: "cubic-bezier(.2, 0, 0, 1)"})
  }
}
