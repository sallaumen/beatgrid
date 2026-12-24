// A physical fader stays where the hand left it while AUTO, SYNC or a new record
// moves the same control on screen. It takes the control back on reaching the
// position on screen, so a bump or one step of noise cannot jump the mix to it.
//
// Returns "takes" when the reported position may be applied, "away" the first time
// a deliberate move is still short of the control, and "rest" otherwise.
export function softTakeover() {
  let hand = null // last position the hardware reported
  let rest = null // where it stood when the control moved away from it
  let applied = null // last position it set, while nothing else moved the control
  let warned = false

  // `goal` is where the control is heading: an automatic glide owns it from the start.
  return (next, step, at, goal = at) => {
    const near = step * 1.01, before = hand
    hand = next
    if (applied !== null && Math.abs(goal - applied) > near) {
      applied = null
      rest = before
      warned = false
    }
    if (applied === null) {
      if (rest !== null && Math.abs(next - rest) <= near) return "rest"
      const reached = Math.abs(next - at) <= near || (before !== null && (before - at) * (next - at) <= 0)
      if (!reached) {
        const first = !warned
        warned = true
        return first ? "away" : "rest"
      }
    }
    applied = next
    return "takes"
  }
}
