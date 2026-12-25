// A long VBR file's native seek position can drift by minutes. Start each
// jump at an exact server cut and keep the public clock in recording ms.
const CUT_MS = 180_000
const MIN_CUT_MS = 5_000
const SETTLE_MS = 150

export function mountRecordingTransport(audio, {url, duration, onTime, onPlaying, onError}) {
  const length = Number.isFinite(duration) && duration > 0 ? Math.round(duration) : null
  let cut = null, at = 0, generation = 0
  let playing = false, requested = false, finished = false, destroyed = false, settling = null
  audio.dataset.positionMs = "0"

  function reportPlaying(active) {
    if (playing === active) return
    playing = active
    onPlaying?.(active)
  }

  function reportTime(ms) {
    if (at === ms) return
    at = ms
    audio.dataset.positionMs = String(ms)
    onTime?.(ms)
  }

  function position() {
    if (!cut || !audio.readyState) return at
    const elapsed = Math.round(audio.currentTime * 1000)
    return Math.min(cut.to, Math.max(cut.start, cut.from + elapsed))
  }

  function settle() {
    clearTimeout(settling)
    settling = null
  }

  function pause() {
    if (destroyed) return
    settle()
    generation++
    requested = false
    reportTime(position())
    audio.pause()
    reportPlaying(false)
  }

  function fail(error) {
    if (!cut) return
    pause()
    cut = null
    onError?.(error)
  }

  function play() {
    const token = ++generation
    requested = true
    const rejected = error => {
      if (token === generation) fail(error)
    }
    try {
      audio.play().catch(rejected)
    } catch (error) {
      rejected(error)
    }
  }

  function range(start) {
    // The endpoint rejects cuts shorter than five seconds. Only in that
    // final sliver do we need a small offset within the server's cut.
    if (!length || length < MIN_CUT_MS) return {start, from: 0, to: length ?? Infinity, src: url}
    const from = Math.min(start, length - MIN_CUT_MS)
    const to = Math.min(length, from + CUT_MS)
    return {start, from, to, src: url + (url.includes("?") ? "&" : "?") + "from=" + from + "&to=" + to}
  }

  // Fetch at most one continuation and only as its boundary approaches.
  // A jump, teardown, or late response must not revive a superseded cut.
  let next, local
  function release() {
    next?.controller.abort()
    const api = audio.ownerDocument?.defaultView.URL
    if (next?.blob) api.revokeObjectURL(next.blob)
    if (local) api.revokeObjectURL(local)
    local = next = null
  }

  async function prepare() {
    const win = audio.ownerDocument?.defaultView
    if (!win || !requested || next || !cut || cut.to >= length || at < cut.to - 5000) return
    const {start, src} = range(cut.to)
    const controller = new AbortController()
    const pending = next = {controller, start}
    try {
      const response = await win.fetch(src, {signal: controller.signal})
      if (!response.ok) return
      const bytes = await response.blob()
      if (next === pending) pending.blob = win.URL.createObjectURL(bytes)
    } catch {
      // The regular media request is still available at the boundary.
    }
  }

  function seek(ms, autoplay = true, resume = false) {
    if (destroyed || !Number.isFinite(ms)) return
    settle()
    generation++
    requested = false
    cut = null
    audio.pause()
    const start = Math.min(length ?? Infinity, Math.max(0, Math.round(ms)))
    const ready = autoplay && next?.start === start && next.blob
    if (ready) next.blob = null
    release()
    local = ready
    finished = start === length
    reportTime(start)
    if (resume && !finished) return settling = setTimeout(() => seek(at), SETTLE_MS)
    if (!autoplay || finished) return reportPlaying(false)

    cut = range(start)
    try {
      audio.src = local || cut.src
      audio.load()
      if (start > cut.from) audio.currentTime = (start - cut.from) / 1000
      play()
    } catch (error) {
      fail(error)
    }
  }

  const active = () => requested || settling !== null

  // Every cut is an ffmpeg run on the server. A held key moves the clock at
  // once and asks for a single cut where it stops; a paused recording stays paused.
  function move(ms) {
    seek(ms, false, active())
  }

  function toggle() {
    if (destroyed) return
    if (active()) pause()
    else if (cut) play()
    else seek(finished ? 0 : at)
  }

  // A new load aborts the old play promise, but media events already queued
  // on this element may still arrive. Check the live element for each one.
  const listeners = {
    play() {
      if (requested && !audio.paused) reportPlaying(true)
    },
    pause() {
      if (requested && audio.paused && !audio.ended) pause()
    },
    timeupdate() {
      if (cut) reportTime(position())
      prepare()
    },
    ended() {
      if (!requested || !cut || !audio.ended) return
      if (cut.to < length) return seek(cut.to)
      reportTime(length ?? position())
      finished = true
      cut = null
      requested = false
      generation++
      reportPlaying(false)
    },
    error() {
      if (audio.error) fail(audio.error)
    },
  }
  for (const [type, handler] of Object.entries(listeners)) audio.addEventListener(type, handler)

  function destroy() {
    if (destroyed) return
    for (const [type, handler] of Object.entries(listeners)) audio.removeEventListener(type, handler)
    pause()
    release()
    destroyed = true
    cut = null
    audio.removeAttribute("src")
    audio.load()
  }

  return {position, active, seek, move, toggle, pause, destroy}
}
