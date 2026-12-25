// What the booth has on air, told to the app's other windows in this browser: the Retrato on a
// projector follows the set without the server knowing where the needle is.
const NAME = "beatgrid:on-air"

// One reading of the booth as the other windows need it; null when nothing sounds.
export function reading(snap, tracks) {
  const deck = snap.audibleDeck
  const id = tracks[deck]?.id
  const rest = snap.breather
  if (!rest && (!id || !snap[deck].playing)) return null
  // A group's record plays under "recording--place"; the window knows the recording.
  const track = (rest?.fromTrackId || id).slice(0, 36)
  if (rest) return {track, rest: rest.remainingMs / 1000}
  const {title, artist, duration_ms: ms} = tracks[deck]
  return {track, title, artist, ms, at: snap[deck].posMs / 1000}
}

// On a timer and not on the booth's paint loop: that one stops while the booth's window is
// covered, and the hall still has to know. `read` answers [snapshot, tracks].
export function announceOnAir(read, everyMs = 500) {
  const channel = globalThis.BroadcastChannel && new BroadcastChannel(NAME)
  let sounding = false
  const timer = channel && setInterval(() => {
    const now = reading(...read())
    if (now || sounding) channel.postMessage(now)
    sounding = Boolean(now)
  }, everyMs)
  return () => {
    clearInterval(timer)
    if (sounding) channel.postMessage(null)
    channel?.close()
  }
}

export function followOnAir(run) {
  const channel = globalThis.BroadcastChannel && new BroadcastChannel(NAME)
  if (channel) channel.onmessage = event => run(event.data)
  return () => channel?.close()
}
