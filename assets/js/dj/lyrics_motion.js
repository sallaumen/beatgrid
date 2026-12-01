// Motion for a deck's lyrics: the sheet folding, the toggle answering, the list
// following the needle and the band's line handoff. Durations and curves are the
// tokens in tokens.css; reduced motion gets the same states as cuts.

const token = name => getComputedStyle(document.documentElement).getPropertyValue(name).trim()
const still = () => Boolean(globalThis.matchMedia?.("(prefers-reduced-motion: reduce)").matches)

// --motion-feedback, measured in track time: the band's picture depends only on
// the needle, so any frame rate paints the same ramp and a parked wave stays valid.
const HANDOFF_S = 0.11
const MARK_HOLD_MS = 800 // long enough for a glance coming back from Play
const INK_MUTED = [0x94, 0x98, 0xa6] // DESIGN.md ink ramp
const INK = [0xee, 0xf0, 0xf5]

// 0..1: how lit a band line is. It leads the needle so the line is fully lit on its
// first syllable (and on a deck cued exactly there), and is out by its last.
export function lineLevel(posS, fromS, toS) {
  if (still()) return posS >= fromS && posS < toS ? 1 : 0
  const ramp = Math.min(HANDOFF_S, (toS - fromS) / 2)
  const t = Math.max(0, Math.min(1, (posS - fromS + ramp) / ramp, (toS - posS) / ramp))
  return 1 - (1 - t) ** 3 // decelerating, the shape of --motion-standard
}

export const lyricInk = level =>
  `rgb(${INK_MUTED.map((c, i) => Math.round(c + (INK[i] - c) * level)).join(",")})`

// Where the list scrolls to show the current row; null when it is already in view.
// The next row glides, a seek further than one list height cuts.
export function followScroll({rowTop, rowHeight, scrollTop, boxHeight}) {
  if (rowTop >= scrollTop && rowTop + rowHeight <= scrollTop + boxHeight) return null
  const top = Math.max(0, rowTop - boxHeight / 3)
  return {top, smooth: Math.abs(top - scrollTop) <= boxHeight}
}

// Keep the current row in view unless the DJ is reading the list (pointer over it,
// which covers the wheel, or keyboard focus inside). Focus resting on the row that was
// current is the DJ walking the lines: it travels with the needle instead of pinning
// the list. `previous` is null for the first mark after opening or a LiveView patch:
// that one is placed, not travelled.
export function followLyricRow(row, previous) {
  const box = row.closest("ol")
  const focused = box.querySelector(":focus-visible")
  // After a patch dropped the mark (`previous` null), focus on a line is still the walk.
  const walking = focused && (focused === previous || (!previous && focused.dataset?.lyricMs != null))
  if (walking) row.focus({preventScroll: true})
  else if (focused || box.matches(":hover")) return
  const to = followScroll({rowTop: row.offsetTop, rowHeight: row.offsetHeight,
    scrollTop: box.scrollTop, boxHeight: box.clientHeight})
  if (to) box.scrollTo({top: to.top, behavior: to.smooth && previous && !still() ? "smooth" : "auto"})
}

// Close the sheet through the short exit; a reduced-motion close is the native cut.
export function foldLyrics(details) {
  const sheet = details.querySelector(".booth-lyrics-sheet")
  if (still() || !sheet?.animate) { details.open = false; return }
  const exit = sheet.animate({opacity: [1, 0]},
    {duration: parseFloat(token("--motion-exit")), easing: token("--motion-in"), fill: "forwards"})
  exit.onfinish = () => { details.open = false; exit.cancel() }
}

// The toggle holds full ink, then settles: where the list folded to, or that lyrics
// just arrived. Reduced motion keeps the hold and cuts back.
export function markLyricsToggle(details) {
  const summary = details?.querySelector("summary")
  if (!summary?.animate) return
  const settle = parseFloat(token("--motion-context"))
  summary.animate([
    {color: "var(--color-ink)"},
    {color: "var(--color-ink)", offset: MARK_HOLD_MS / (MARK_HOLD_MS + settle),
      easing: still() ? "steps(1, end)" : token("--motion-standard")},
    {},
  ], MARK_HOLD_MS + settle)
}
