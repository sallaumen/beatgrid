// The browser owns the sound: a page load, or leaving the booth, destroys the decks.

const sounding = audio => Boolean(audio) && !audio.paused && !audio.ended

export function boothSounding() {
  return ["dj-audio-a", "dj-audio-b"].some(id => sounding(document.getElementById(id)))
}

function pageSounding() {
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
}
