// What a failed browser check prints, so a CI failure explains itself: console
// errors and warnings, uncaught page errors, failed requests and HTTP errors.
export function watchPage(page) {
  const seen = []
  page.on("console", message => {
    if (["error", "warning"].includes(message.type())) seen.push(`console.${message.type()}: ${message.text()}`)
  })
  page.on("pageerror", error => seen.push(`pageerror: ${error.message}`))
  page.on("requestfailed", request => seen.push(`requestfailed: ${request.url()} (${request.failure()?.errorText})`))
  page.on("response", response => {
    if (response.status() >= 400) seen.push(`http ${response.status()}: ${response.url()}`)
  })
  return () => `--- browser diagnostics (${seen.length}) ---\n${seen.slice(-40).join("\n")}`
}

// Loads a library track onto a deck. In the booth's Mesa view the crates live
// behind Faixas, so the load goes through Faixas and comes back to Mesa.
export async function loadFromLibrary(page, trackId, deck) {
  const button = page.locator(`#dj-library-track-${trackId} button[phx-value-deck=${deck}]`)
  const hidden = !(await button.isVisible())
  if (hidden) await page.locator("#dj-source-focus").click()
  await button.click()
  if (hidden) await page.locator("#dj-mix-focus").click()
}

// Waits until a loaded deck's media element has buffered its record. The booth lets PLAY
// through at canplay; on Linux WebKit (GStreamer) a record started then, before its
// buffering has begun, can stay at 0 s with the download stalled.
export function bufferedDeck(page, deck) {
  return page.waitForFunction(deck => document.querySelector(`#dj-audio-${deck}`).readyState === 4, deck)
}

// Records what each deck's media element went through (play, seeks, stalls), for boothState.
export function watchDecks(page) {
  return page.evaluate(() => {
    window.__deckEvents = []
    const started = performance.now()
    for (const d of ["a", "b"]) {
      const el = document.querySelector(`#dj-audio-${d}`)
      for (const event of ["loadstart", "canplay", "play", "playing", "pause", "seeking", "seeked", "waiting", "stalled",
        "suspend", "abort", "emptied", "ended", "error"]) {
        el.addEventListener(event, () => window.__deckEvents.push(
          `${Math.round(performance.now() - started)} ms ${d} ${event} at ${el.currentTime.toFixed(3)} s, readyState ${el.readyState}`))
      }
    }
  })
}

// What the booth itself knew when a check failed: each deck's transport and media
// element, the audio clock, the booth's own log of loads, hints and refusals, and
// the media events watchDecks recorded.
export async function boothState(page) {
  try {
    return "--- booth state ---\n" + await page.evaluate(() => {
      const engine = window.__djEngine
      if (!engine) return "no engine on the page"
      const deck = d => {
        const {el, entry, trackId, loadToken, playToken, wantsPlayback, playPending, _pendingSeekMs, dropCue} = engine.decks[d]
        return `${d}: ` + JSON.stringify({trackId, loadToken, playToken, wantsPlayback, playPending, pendingSeekMs: _pendingSeekMs,
          dropCue, decoded: !!entry, paused: el.paused, ended: el.ended, seeking: el.seeking, readyState: el.readyState,
          networkState: el.networkState, currentTime: el.currentTime, error: el.error?.code ?? null,
          status: document.querySelector(`#dj-media-status-${d}`)?.dataset.state})
      }
      const log = [...document.querySelectorAll("#dj-log p")].map(line => line.textContent)
      return [deck("a"), deck("b"), `audio clock: ${engine.ctx.state} at ${engine.ctx.currentTime.toFixed(3)} s`,
        `page: ${document.visibilityState}, LiveView ${window.liveSocket?.isConnected() ? "connected" : "disconnected"} over ${window.liveSocket?.socket.transport?.name}`,
        "booth log, newest first:", ...log, "media events:", ...(window.__deckEvents || []).slice(-40)].join("\n")
    })
  } catch (error) {
    return `--- booth state unavailable: ${error.message} ---`
  }
}
