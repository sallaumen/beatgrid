// Keyboard steps through a stopped deck's sung lines: which deck, and which line.

// A cue reads back a few ms off the line it was placed on; inside this it is "here".
const HERE_MS = 150

// Where the needle is parked. A decoded-only deck holds a cue as a pending seek that
// the media element never sees, so read the platter, like the wave does.
export const needleMs = deck => deck.platterTime() * 1000

// The neighbouring line from the needle. Mid-line, back returns to that line's start.
export function stepLine(lines, posMs, dir) {
  const all = lines || []
  if (dir > 0) return all.find(line => line.ms > posMs + HERE_MS) || null
  return all.findLast(line => line.ms < posMs - HERE_MS) || null
}

// decks: [{id, lines, audible, open}]. One stopped deck with lyrics is the target;
// with two, the one whose list is open. Otherwise the reason the keys refuse.
export function lyricStepDeck(decks) {
  const sung = decks.filter(deck => deck.lines?.length)
  if (!sung.length) return {refusal: "none"}
  const stopped = sung.filter(deck => !deck.audible)
  if (!stopped.length) return {refusal: "on_air", deck: sung[0].id}
  const open = stopped.filter(deck => deck.open)
  const pick = stopped.length === 1 ? stopped : open
  return pick.length === 1 ? {deck: pick[0].id} : {refusal: "both"}
}
