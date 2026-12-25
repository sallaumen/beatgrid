// All times are absolute milliseconds, including when the player is serving a short cut.
const STEP = 250
const clamp = (n, lo, hi) => Math.max(lo, Math.min(hi, n))

// Integrate each level over its quarter second. The two edges of a bar may be
// inside samples, especially at the one-minute zoom on a wide screen.
export function recordingTrace(levels) {
  const duration = levels.length * STEP
  const sums = new Float64Array(levels.length + 1)
  let maximum = 0
  levels.forEach((level, i) => {
    sums[i + 1] = sums[i] + level
    maximum = Math.max(maximum, level)
  })
  function area(ms) {
    const x = ms / STEP, i = Math.floor(x)
    return sums[i] + (x - i) * (levels[i] || 0)
  }
  function mean(a, b) {
    const left = Math.max(0, a), right = Math.min(duration, b)
    return right > left ? (area(right) - area(left)) * STEP / (right - left) : 0
  }
  // Calibrate over the entire recording once per scale, independent of panning.
  let per, peak
  return {duration, mean, peak(width) {
    if (width <= STEP) return maximum
    if (width === per) return peak
    per = width
    peak = 0
    for (let at = 0; at < duration; at += width) peak = Math.max(peak, mean(at, at + width))
    return peak
  }}
}

export function waveView(duration, width, at, fraction = .35) {
  const span = Math.min(duration, width)
  return {from: clamp(at - span * fraction, 0, duration - span), span}
}

export function segmentAt(segments, ms) {
  return segments.find(segment => segment.start <= ms && ms < segment.end)
}

// Up, Down, Home, End and Enter still belong to the page until the wave has the focus.
export const restingKey = key => /^([ sv0+=-]|arrow(left|right))$/i.test(key)

export function waveCommand(event, at, segments, duration) {
  const {key, target} = event
  if (event.defaultPrevented || event.isComposing || event.ctrlKey || event.metaKey || event.altKey ||
      target?.isContentEditable || ["INPUT", "TEXTAREA", "SELECT"].includes(target?.tagName)) return null
  if (event.repeat && !key.startsWith("Arrow")) return null
  // The review list navigates its visible rows, which may omit named segments.
  if ((key === "ArrowUp" || key === "ArrowDown") && target?.matches?.("[data-seg]")) return null
  const seek = ms => ({seek: clamp(ms, 0, duration - 1)})
  const step = event.shiftKey ? 1000 : 15_000
  switch (key.toLowerCase()) {
    case "arrowright": return seek(at + step)
    case "arrowleft": return seek(at - step)
    case "arrowup": {
      const current = segmentAt(segments, at)
      const previous = segments.findLast(s => s.start < (current?.start ?? at))
      return previous ? seek(previous.start) : null
    }
    case "arrowdown": {
      const next = segments.find(s => s.start > at && s.start < duration)
      return next ? seek(next.start) : null
    }
    case "home": return seek(0)
    case "end": return seek(duration - 1)
    case "v": {
      const gaps = segments.filter(s => s.state === "untitled" && s.start < duration)
      const next = gaps.find(s => s.start > at) || gaps[0]
      return next ? {seek: next.start, untitled: true} : null
    }
    case "s": return {split: Math.round(at)}
    case " ": return {toggle: true}
    case "enter": return {edit: true}
    case "+": case "=": return {zoom: 1}
    case "-": return {zoom: -1}
    case "0": return {zoom: 0}
    default: return null
  }
}

function clock(ms) {
  const pad = n => String(n).padStart(2, "0")
  const seconds = Math.floor(ms / 1000)
  const hours = Math.floor(seconds / 3600)
  return (hours ? hours + ":" : "") + pad(Math.floor(seconds / 60) % 60) + ":" + pad(seconds % 60)
}

function readMarkers(root) {
  return Array.from(root.querySelectorAll("[data-segment-marker]"), (marker, i) => {
    const {startMs, endMs, title, artist, via, state} = marker.dataset
    return {marker, index: i + 1, title, artist, via: via === "true", state, start: Number(startMs), end: Number(endMs)}
  }).filter(s => s.end > s.start).sort((a, b) => a.start - b.start)
}

const zooms = [3_600_000, 1_200_000, 300_000, 60_000]
const untitled = s => s.state === "untitled"

export function mountRecordingWave(root, {seek, split, position, toggle}) {
  const win = root.ownerDocument.defaultView
  const page = win.document
  const study = root.closest("[data-mix-study]") || root
  const find = selector => root.querySelector(selector)
  const canvas = find("[data-recording-wave]")
  const timeline = root
  const life = new AbortController()
  const on = (el, key, fn, opts) => el?.addEventListener(key, fn, {...opts, signal: life.signal})
  const reduced = win.matchMedia("(prefers-reduced-motion: reduce)")
  const readonly = () => timeline.dataset.readonly === "true"
  let segments, rows, selected, duration, trace, source, request, at = 0
  let shown, goal, animation, moved = false

  function draw() {
    const {from, span} = shown
    const cursor = find("[data-timeline-cursor]")
    if (cursor) cursor.style.left = at / duration * 100 + "%"
    const viewport = find("[data-wave-window]")
    if (viewport) {
      viewport.hidden = span >= duration
      viewport.style.left = from / duration * 100 + "%"
      viewport.style.width = span / duration * 100 + "%"
    }
    drawWave(canvas, trace, segments, shown, at, moved)
  }

  function view(target, animate = false) {
    goal = target
    win.cancelAnimationFrame(animation)
    for (const button of root.querySelectorAll("[data-wave-zoom]")) {
      const width = Number(button.dataset.waveZoom)
      button.hidden = width >= duration
      button.setAttribute("aria-pressed", String((width || duration) === goal.span))
    }
    if (!animate || reduced.matches || !shown) {
      shown = target
      return draw()
    }
    const initial = shown, started = win.performance.now()
    const step = now => {
      const progress = clamp((now - started) / 200, 0, 1)
      const ease = 1 - (1 - progress) ** 3
      const span = initial.span * (target.span / initial.span) ** ease
      const from = initial.from + (target.from - initial.from) * ease
      shown = progress === 1 ? target : waveView(duration, span, from, 0)
      draw()
      if (progress < 1) animation = win.requestAnimationFrame(step)
    }
    animation = win.requestAnimationFrame(step)
  }

  function zoom(direction, anchor = at, fraction = .35) {
    const widths = [duration, ...zooms.filter(ms => ms < duration)]
    const i = direction ? clamp(widths.indexOf(goal.span) + direction, 0, widths.length - 1) : 0
    view(waveView(duration, widths[i], anchor, fraction), true)
  }

  function text(selector, value) {
    const el = find(selector)
    if (el && el.textContent !== value) el.textContent = value
  }

  function paint(ms = position()) {
    const previous = at
    at = clamp(Math.round(ms) || 0, 0, duration - 1)
    moved ||= at > 0
    const current = segmentAt(segments, at)
    const title = current ? current.title || "Faixa " + current.index + " sem título" : ""
    const detail = current ? [clock(current.start) + "–" + clock(current.end), current.artist, clock(at - current.start) + " de " + clock(current.end - current.start)] : []
    text("[data-wave-clock]", clock(at))
    text("[data-wave-title]", title)
    text("[data-wave-detail]", detail.filter(Boolean).join(" · "))
    const name = find("[data-wave-title]")
    if (name) {
      name.title = title
      name.dataset.state = current?.state || ""
    }
    canvas.setAttribute("aria-valuemax", String(duration / 1000))
    canvas.setAttribute("aria-valuenow", String(at / 1000))
    canvas.setAttribute("aria-valuetext", title ? clock(at) + ", " + title : clock(at))
    const row = current && rows.get(current.start)
    if (selected !== row) {
      selected?.classList.toggle("seg-playing", false)
      selected = row
      selected?.classList.toggle("seg-playing", true)
      const pane = study.querySelector("#mix-track-scroll")
      if (row && pane && pane.scrollHeight > pane.clientHeight && win.getComputedStyle(pane).overflowY === "auto") {
        // Only move the list itself. A phone's document must stay on the wave.
        const r = row.getBoundingClientRect(), box = pane.getBoundingClientRect()
        if (r.top < box.top) pane.scrollTop += r.top - box.top
        else if (r.bottom > box.bottom) pane.scrollTop += r.bottom - box.bottom
      }
    }
    const edge = goal.from + goal.span * .94
    if (goal.span < duration && (at < goal.from || (at > edge && previous <= edge) || at >= goal.from + goal.span)) {
      view(waveView(duration, goal.span, at))
    } else draw()
  }

  function jump(ms, empty = false) {
    const target = clamp(Math.round(ms), 0, duration - 1)
    if (empty) view(waveView(duration, Math.min(goal.span, 1_200_000), target), true)
    if (!readonly()) seek(target)
    paint(target)
    const pane = study.querySelector("#mix-track-scroll")
    if (selected && pane && win.getComputedStyle(pane).overflowY === "auto") {
      pane.scrollTop += selected.getBoundingClientRect().top - pane.getBoundingClientRect().top - 36
    }
  }

  function key(event) {
    const row = event.target.matches?.("[data-seg]")
    // The page opens with nothing focused: the keys it names go to the wave, which keeps them.
    const resting = event.currentTarget === page
    if (resting ? event.target !== page.body || !restingKey(event.key) || page.querySelector("dialog[open]")
      : event.target !== canvas && !row) return
    const cmd = waveCommand(event, at, segments, duration)
    if (!cmd) return
    event.preventDefault()
    if (resting) canvas.focus({preventScroll: true})
    if (cmd.edit) {
      const current = row ? event.target : selected
      const field = current?.querySelector("[data-seg-name]") || current?.querySelector("summary")
      field?.focus()
    } else if (cmd.zoom != null) zoom(cmd.zoom)
    else if (cmd.toggle) { if (!readonly()) toggle() }
    else if (cmd.split != null) { if (!readonly()) split(cmd.split) }
    else {
      jump(cmd.seek, cmd.untitled)
      if (row && cmd.untitled) {
        (selected || canvas).focus({preventScroll: true})
      }
    }
  }
  on(study, "keydown", key, {capture: true})
  on(page, "keydown", key)
  on(root, "click", event => {
    const button = event.target.closest("[data-wave-zoom], [data-wave-untitled]")
    if (!button || button.disabled) return
    if (button.hasAttribute("data-wave-zoom")) {
      view(waveView(duration, Number(button.dataset.waveZoom) || duration, at), true)
    } else {
      const cmd = waveCommand({key: "v"}, at, segments, duration)
      if (cmd) jump(cmd.seek, true)
    }
    canvas.focus({preventScroll: true})
  })

  function fraction(event, el) {
    const {left, width} = el.getBoundingClientRect()
    return clamp((event.clientX - left) / width, 0, 1)
  }

  on(canvas, "click", event => {
    canvas.focus({preventScroll: true})
    jump(shown.from + fraction(event, canvas) * shown.span)
  })
  let lastPinch = -Infinity
  on(canvas, "wheel", event => {
    if (event.metaKey || event.ctrlKey) {
      event.preventDefault()
      if (event.timeStamp - lastPinch < 200) return
      lastPinch = event.timeStamp
      const x = fraction(event, canvas)
      zoom(event.deltaY < 0 ? 1 : -1, shown.from + x * shown.span, x)
    } else if (goal.span < duration) {
      event.preventDefault()
      const delta = (event.deltaX + event.deltaY) * goal.span / 900
      view(waveView(duration, goal.span, goal.from + delta, 0))
    }
  }, {passive: false})

  const viewport = find("[data-wave-window]"), map = find("[data-segment-map]")
  let grab
  on(viewport, "pointerdown", event => {
    if (!event.isPrimary || event.button !== 0) return
    viewport.setPointerCapture(event.pointerId)
    grab = fraction(event, map) * duration - shown.from
  })
  on(viewport, "pointermove", event => {
    if (viewport.hasPointerCapture(event.pointerId)) {
      view(waveView(duration, goal.span, fraction(event, map) * duration - grab, 0))
    }
  })

  async function load(url) {
    request?.abort()
    const controller = request = new AbortController()
    trace = null
    source = url
    if (!url) return
    try {
      const response = await win.fetch(url, {signal: controller.signal})
      const levels = response.ok && new Uint8Array(await response.arrayBuffer())
      if (controller.signal.aborted) return
      if (!levels.length) throw new Error("Empty recording waveform")
      trace = recordingTrace(levels)
      update()
    } catch {
      if (!controller.signal.aborted) root.dispatchEvent(new CustomEvent("recording-wave-error"))
    }
  }

  function update() {
    if (timeline.dataset.waveUrl !== source) load(timeline.dataset.waveUrl)
    segments = readMarkers(root)
    const width = goal?.span < duration ? goal.span : null
    duration = Number(timeline.dataset.durationMs) || trace?.duration || segments.at(-1)?.end || 1
    for (const {marker, start, end} of segments) {
      marker.style.left = Math.min(start / duration, 1) * 100 + "%"
      marker.style.width = Math.max(0, Math.min(end, duration) - start) / duration * 100 + "%"
    }
    const empty = find("[data-wave-untitled]")
    if (empty) {
      const n = segments.filter(untitled).length
      empty.hidden = !segments.length
      empty.disabled = !n
      text("[data-wave-untitled]", n ? n + " sem título" : "Todas com título")
    }
    rows = new Map(Array.from(study.querySelectorAll("[data-seg]"), row => [Number(row.dataset.startMs), row]))
    view(waveView(duration, width || duration, goal?.from || 0, 0))
    paint(readonly() ? at : position())
    selected?.classList.toggle("seg-playing", true)
  }

  const size = new win.ResizeObserver(draw)
  size.observe(canvas)
  update()
  return {update, paint, reload: () => load(timeline.dataset.waveUrl), destroy() {
    life.abort()
    request?.abort()
    win.cancelAnimationFrame(animation)
    size.disconnect()
  }}
}

function drawWave(canvas, trace, segments, {from, span}, at, moved) {
  const {clientWidth: w, clientHeight: h} = canvas
  if (!w || !h) return
  const win = canvas.ownerDocument.defaultView
  const dpr = win.devicePixelRatio || 1
  const pen = canvas.getContext("2d")
  if (canvas.width !== Math.round(w * dpr)) canvas.width = Math.round(w * dpr)
  if (canvas.height !== Math.round(h * dpr)) canvas.height = Math.round(h * dpr)
  pen.setTransform(dpr, 0, 0, dpr, 0, 0)
  pen.clearRect(0, 0, w, h)
  const css = win.getComputedStyle(canvas)
  const color = name => css.getPropertyValue("--color-" + name).trim()
  const ink = color("ink"), secondary = color("ink-secondary"), amber = color("amber"), muted = color("ink-muted")
  const mono = css.getPropertyValue("--font-mono"), sans = css.getPropertyValue("--font-sans")
  const x = ms => (ms - from) / span * w
  const here = segmentAt(segments, at)
  const barHeight = Math.max(1, h - 40)
  for (const s of segments) {
    if (s.end <= from || s.start >= from + span) continue
    const left = Math.max(0, x(s.start)), width = Math.min(w, x(s.end)) - left
    pen.fillStyle = untitled(s) ? amber : ink
    pen.globalAlpha = untitled(s) ? (s === here ? .13 : .07) : (s === here ? .05 : 0)
    pen.fillRect(left, 0, width, h - 16)
    pen.globalAlpha = .2
    pen.fillRect(x(s.start), 0, 1, h - 16)
    pen.globalAlpha = 1
    if (width < 21) continue
    pen.save()
    pen.beginPath()
    pen.rect(left, 0, width, 22)
    pen.clip()
    pen.fillStyle = untitled(s) ? amber : muted
    pen.font = "600 10px " + mono
    const number = String(s.index)
    pen.fillText(number, left + 4, 14)
    if (width >= 64) {
      const inset = 9 + pen.measureText(number).width
      const parts = [untitled(s) ? "Sem título" : s.title]
      if (untitled(s) && width >= 150) parts.push(clock(s.end - s.start))
      if (width >= 190 && s.artist) parts.push(s.artist)
      if (width >= 300 && s.via) parts.push("via AudD")
      pen.fillStyle = untitled(s) ? amber : ink
      pen.font = "600 11px " + sans
      pen.fillText(ellipsize(pen, parts.join(" · "), width - inset - 4), left + inset, 14)
    }
    pen.restore()
  }

  if (trace) {
    const bars = Math.max(1, Math.floor(w / 3)), per = span / bars
    const peak = Math.max(1, trace.peak(per))
    let i = 0
    for (let n = 0; n < bars; n++) {
      const start = from + n * per, center = start + per / 2
      if (start >= trace.duration) break
      while (i < segments.length && segments[i].end <= center) i++
      const s = segments[i]
      const height = Math.max(1, Math.min(1, trace.mean(start, start + per) / peak) ** .8 * barHeight)
      pen.globalAlpha = moved && start > at ? .42 : 1
      pen.fillStyle = s && s.start <= center && untitled(s) ? amber : secondary
      pen.fillRect(n * w / bars, 22 + (barHeight - height) / 2, 2, height)
    }
    pen.globalAlpha = 1
  }
  pen.fillStyle = ink
  pen.fillRect(x(at) - 1, 0, 2, h - 16)
  pen.fillStyle = muted
  pen.font = "400 10px " + mono
  const ticks = [10, 30, 60, 300, 600, 1200, 1800, 3600, 7200, 14400]
  const step = (ticks.find(s => s * 1000 / span * w >= 76) || ticks.at(-1)) * 1000
  for (let t = Math.ceil(from / step) * step; t < from + span; t += step) {
    pen.textAlign = t === 0 ? "left" : "center"
    if (t === 0 || (x(t) > 26 && x(t) < w - 26)) pen.fillText(clock(t), x(t), h - 3)
  }
  pen.textAlign = "left"
}

function ellipsize(pen, name, width) {
  const fits = text => pen.measureText(text).width <= width
  if (fits(name)) return name
  const letters = Array.from(name)
  let a = 0, b = letters.length
  while (a < b) {
    const split = Math.ceil((a + b) / 2)
    if (fits(letters.slice(0, split).join("") + "…")) a = split
    else b = split - 1
  }
  return letters.slice(0, a).join("") + "…"
}
