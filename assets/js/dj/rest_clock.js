// The pause between two records: how long the room rests and when the next one is due.
// It knows no deck and no audio. The caller says whether the pause still stands (`isOpen`),
// how much silence the next record opens with (`openingMs`), and starts that record (`enter`).
export function createRestClock(durationMs, {isOpen, openingMs, enter}) {
  let deadline = null // null while the outgoing record still plays
  let credit = 0 // the part of the rest that the next record's own silence will cover
  let timer = null

  // The phrase before the rest waits here too, so one stop() leaves nothing pending.
  function later(ms, fn) {
    clearTimeout(timer)
    timer = setTimeout(fn, ms)
  }

  const remainingMs = () => Math.max(deadline - performance.now(), 0)

  // `enter` may refuse a record that is not ready, so an expired rest can end again.
  function end(byHand = false) {
    if (!isOpen()) return
    // A replacement, a hand cue or a rate change may withdraw the credit; T does not wait for it.
    if (!byHand && credit > 0) {
      const still = Math.min(credit, openingMs())
      deadline += credit - still
      credit = still
      const left = deadline - performance.now()
      if (left > 0) return later(left, end)
    }
    deadline = performance.now()
    clearTimeout(timer)
    enter({byHand, credited: credit > 0})
  }

  return {
    get begun() { return deadline !== null },
    get overdue() { return deadline !== null && deadline <= performance.now() },
    remainingMs,
    later,
    // The record ended. `heardMs` of silence already passed, `releaseMs` of echo is still to come.
    begin({heardMs, releaseMs, creditMs}) {
      const wait = Math.max(0, durationMs - heardMs) + (durationMs > 0 ? releaseMs : 0)
      credit = Math.min(durationMs, creditMs)
      deadline = performance.now() + wait - credit
      later(wait - credit, end)
    },
    // W: the new length before the rest begins, what is left once it has.
    extend(ms) {
      if (deadline === null) return durationMs += ms
      deadline = Math.max(deadline, performance.now()) + ms
      later(remainingMs(), end)
      return remainingMs()
    },
    end,
    stop() { clearTimeout(timer) },
  }
}
