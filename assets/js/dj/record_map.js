// The full-record envelope uses the same decoded peaks as the moving beat window.
// Draw the loudest sample in each pixel bucket, including short attacks and the tail.
export function drawEnvelope(canvas, peaks, accent, step = 1) {
  const g = canvas.getContext("2d")
  const {width, height} = canvas
  g.clearRect(0, 0, width, height)
  if (!peaks?.length || !width || !height) return
  g.fillStyle = accent
  for (let x = 0; x < width; x += step) {
    const from = Math.floor(x * peaks.length / width)
    const end = Math.max(from + 1, Math.floor((x + step) * peaks.length / width))
    let peak = 0
    for (let i = from; i < end; i++) peak = Math.max(peak, peaks[i])
    const amplitude = Math.max(1, peak * height)
    g.fillRect(x, (height - amplitude) / 2, Math.ceil(step * .6), amplitude)
  }
}

function durationOf(deck, wasReady) {
  if (deck.trackId == null) return 0
  const decoded = deck.entry || deck.stoppedRecordingState
  // During a seek the element can briefly keep only metadata. Disabling a
  // focused range here drops keyboard focus in Chromium.
  const rebuffering = wasReady && deck.el.readyState >= 1
  if (!decoded && (deck.el.error || (!deck.ready() && !rebuffering))) return 0
  const seconds = decoded && deck.durationMs > 0 ? deck.durationMs / 1000 : deck.el.duration
  return Number.isFinite(seconds) && seconds > 0 ? seconds : 0
}

function clock(seconds) {
  const total = Math.floor(seconds)
  return Math.floor(total / 60) + ":" + String(total % 60).padStart(2, "0")
}

export function mountRecordMap(root, deck, seekTo, accent) {
  const canvas = root.querySelector("canvas")
  const range = root.querySelector("input")
  const fill = root.querySelector("[data-map-fill]")
  const target = root.querySelector("[data-map-target]")
  const time = root.querySelector("[data-map-time]")
  const events = new AbortController()
  const options = {signal: events.signal}
  let painted
  let gesture = null
  let displayedLoad
  let lastPosition
  let lastTarget = null
  let endGesture
  let lastSecond
  let lastDuration

  const durationOfLoad = () => durationOf(deck, displayedLoad === deck.loadToken && lastDuration > 0)
  const invalidate = () => { painted = undefined }
  canvas.addEventListener("contextrestored", invalidate, options)
  range.addEventListener("pointerdown", event => {
    if (event.button > 0) return
    clearTimeout(endGesture)
    gesture = {load: displayedLoad, pointerId: event.pointerId}
  }, options)
  const pointerHost = range.ownerDocument || range
  // In WebKit the range can receive focus only after the drag. Suppress its
  // final native change even if the pointer moves again after Escape.
  pointerHost.addEventListener("keydown", event => {
    if (!gesture || event.key !== "Escape" || event.isComposing) return
    event.preventDefault()
    gesture.cancelled = true
    lastPosition = undefined
  }, options)
  // Native range controls send change and pointerup in different orders. A tap
  // at the existing position sends no change at all. Release the guard after
  // both events have finished, also when the pointer leaves the input.
  pointerHost.addEventListener("pointerup", event => {
    if (gesture && gesture.pointerId === event.pointerId) endGesture = setTimeout(() => { gesture = null }, 0)
  }, options)
  range.addEventListener("pointercancel", event => {
    if (gesture?.pointerId === event.pointerId) gesture = null
  }, options)
  range.addEventListener("change", () => {
    const duration = durationOfLoad()
    if (!gesture?.cancelled && (gesture?.load ?? displayedLoad) === deck.loadToken && duration) {
      seekTo(Math.max(0, Math.min(duration, Number(range.value))) * 1000)
    }
    gesture = null
    lastPosition = undefined
  }, options)
  range.addEventListener("keydown", event => {
    const duration = durationOfLoad()
    if (!duration || displayedLoad !== deck.loadToken || event.altKey || event.metaKey || event.ctrlKey) return
    const current = Number(range.value)
    const targets = {
      ArrowLeft: current - 1, ArrowDown: current - 1, ArrowRight: current + 1, ArrowUp: current + 1,
      PageDown: current - 10, PageUp: current + 10, Home: 0, End: duration,
    }
    if (event.key === " ") return event.preventDefault()
    if (!Object.hasOwn(targets, event.key)) return
    event.preventDefault()
    gesture = null
    const position = Math.max(0, Math.min(duration, targets[event.key]))
    range.value = String(position)
    seekTo(position * 1000)
  }, options)

  function resize(ratio) {
    const width = Math.floor(canvas.clientWidth * ratio)
    const height = Math.floor(canvas.clientHeight * ratio)
    if (canvas.width === width && canvas.height === height) return
    canvas.width = width
    canvas.height = height
    invalidate()
  }

  function paint(wave, position) {
    const peaks = wave?.peaks ?? null
    if (painted !== peaks) {
      drawEnvelope(canvas, peaks, accent)
      painted = peaks
    }
    const duration = durationOfLoad()
    displayedLoad = deck.loadToken
    const resized = duration !== lastDuration
    if (resized) {
      range.disabled = !duration
      range.max = String(duration || 1)
    }
    // A drag is only a proposal. Keep the solid playhead on the platter
    // and show the pending position separately until the native change.
    const dragging = Boolean(duration && gesture && !gesture.cancelled && gesture.load === displayedLoad)
    const seconds = duration ? Math.max(0, Math.min(duration, position)) : 0
    const destination = dragging ? Number(range.value) : null
    const modeChanged = dragging !== (lastTarget !== null)
    const moved = seconds !== lastPosition || resized
    if (moved) {
      fill.style.width = (duration ? 100 * seconds / duration : 0) + "%"
      lastPosition = seconds
    }
    if (!dragging && (moved || modeChanged)) range.value = String(seconds)
    if (modeChanged) target.hidden = !dragging
    if (dragging && (destination !== lastTarget || resized)) target.style.left = 100 * destination / duration + "%"
    lastTarget = destination
    const second = Math.floor(destination ?? seconds)
    if (second !== lastSecond || resized || modeChanged) {
      const value = (dragging ? "Ir para " : "") + clock(second)
      time.textContent = dragging ? value : duration ? value + " / " + clock(duration) : "—"
      range.setAttribute("aria-valuetext", duration ? value + " de " + clock(duration) : "Indisponível")
      lastSecond = second
      lastDuration = duration
    }
  }

  return {paint, resize, destroy() { clearTimeout(endGesture); events.abort() }}
}
