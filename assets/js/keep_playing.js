// The browser owns the sound: a page load, or leaving the booth, destroys the decks.

const sounding = audio => Boolean(audio) && !audio.paused && !audio.ended

// In a breather, or while a record plays from its decoded copy, no element sounds and the set
// is still live. The engine knows.
export function boothSounding() {
  const decks = ["dj-audio-a", "dj-audio-b"].map(id => document.getElementById(id))
  return decks.some(sounding) || (decks.some(Boolean) && Boolean(window.__djEngine?.sessionDeck?.()))
}

export function pageSounding() {
  return boothSounding() || sounding(document.getElementById("player-audio"))
}

// LiveView reloads the page when the server refuses to mount it again, for instance
// while Postgres is out of reach. With a record playing, only the connection starts over.
export function keepPageWhilePlaying(liveSocket, retryMs = 2000) {
  const reload = liveSocket.reloadWithJitter
  let retry = null
  liveSocket.reloadWithJitter = function (...args) {
    if (!pageSounding()) return reload.apply(this, args)
    if (retry) return
    this.disconnect()
    retry = setTimeout(() => {
      retry = null
      this.connect()
    }, retryMs)
  }
  // Cmd+R, closing the tab or a code reload in the middle of a set: the browser asks first.
  window.addEventListener("beforeunload", event => { if (boothSounding()) event.preventDefault() })
  // The back gesture swaps the page without unloading it, so the browser does not ask.
  // LiveView returns to the booth's history entry when the navigation is refused.
  window.addEventListener("phx:before-navigate", event => {
    const {pop, href} = event.detail
    if (!pop || !boothSounding() || new URL(href).pathname === "/discotecagem") return
    event.preventDefault()
    window.dispatchEvent(new Event("beatgrid:kept-booth"))
  })
}
