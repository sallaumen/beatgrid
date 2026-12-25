// The recordings themselves in the library's rows, all on one ruler: three minutes are as wide
// on every row and the same loudness is as tall, so a short, a long, a quiet and a loud record
// tell themselves apart before any of them plays.
export const RULER_MS = 300_000

const BAR = 3 // px, two of them drawn
const LOUD = 210 // a level only the most compressed masters pass
const LABELS = 44 // px of height from which the marks carry their names
const READERS = 2 // each reading decodes a whole recording on the server
const NAMES = {intro: "Entrada", outro: "Saída", vocal: "Voz"}

const read = new Map() // levels already on this page, by address; null when there is no sound

const clock = ms => `${Math.floor(ms / 60_000)}:${String(Math.floor(ms / 1000) % 60).padStart(2, "0")}`

// The height (0..1) of each bar, up to where the recording or the ruler ends.
export function silhouette(levels, ms, width) {
  const end = Math.floor(Math.min(1, ms / RULER_MS) * width / BAR)
  const slice = n => n * BAR * RULER_MS / (ms * width) * levels.length
  return Array.from({length: end}, (_, n) => {
    const from = Math.min(levels.length - 1, Math.floor(slice(n)))
    const to = Math.max(from + 1, Math.floor(slice(n + 1)))
    return Math.min(1, Math.max(...levels.subarray(from, to)) / LOUD) ** .6
  })
}

export function mountLibraryWaves(table, pane) {
  const audio = document.getElementById("player-audio")
  const cells = new Map() // element → {canvas, hover}
  const near = new Set()
  const life = new AbortController()
  let reading = 0

  const current = () => audio?.getAttribute("src")
  const plays = el => Boolean(current()?.startsWith(el.dataset.src))

  function draw(el) {
    const cell = cells.get(el), {clientWidth: w, clientHeight: h} = el
    if (!cell || !w || !h) return
    const {canvas, hover} = cell, scale = devicePixelRatio || 1, pen = canvas.getContext("2d")
    canvas.width = w * scale
    canvas.height = h * scale
    pen.scale(scale, scale)
    const color = getComputedStyle(el).color, ink = getComputedStyle(pane).color
    const ms = Number(el.dataset.ms), marks = JSON.parse(el.dataset.marks)
    const x = at => at / RULER_MS * w, end = Math.min(w, x(ms))
    const open = h > LABELS, top = open ? 16 : 0
    const levels = read.get(el.dataset.levels)

    pen.fillStyle = color
    // No sound to show: the length alone, broken.
    if (levels === null) for (let at = 0; at < end; at += 7) pen.fillRect(at, h - 1, 4, 1)
    if (levels === undefined) { pen.globalAlpha = .35; pen.fillRect(0, h - 1, end, 1) }
    if (levels) {
      const at = type => marks.find(mark => mark.type === type)?.ms
      const starts = x(at("intro") ?? 0), stops = x(at("outro") ?? ms)
      const heard = plays(el) ? x(audio.currentTime * 1000) : 0
      silhouette(levels, ms, w).forEach((level, n) => {
        const left = n * BAR, tall = Math.max(1, level * (h - top))
        pen.globalAlpha = left < heard ? 1 : left < starts - 1 || left > stops ? .32 : .62
        pen.fillRect(left, h - tall, 2, tall)
      })
      if (heard) line(heard, 1)
    }
    pen.globalAlpha = 1
    if (ms) for (const mark of marks) {
      if (mark.ms > RULER_MS) continue
      if (open) line(x(mark.ms), .5)
      else { pen.fillStyle = ink; pen.fillRect(Math.round(x(mark.ms)), h - 5, 1, 5) }
    }
    if (open) names(marks.filter(mark => mark.ms <= RULER_MS && (NAMES[mark.type] || mark.label)))
    if (hover !== null && levels) { line(hover, .8); tag(hover, clock(hover / w * RULER_MS)) }

    function line(at, alpha) {
      pen.globalAlpha = alpha
      pen.fillStyle = ink
      pen.fillRect(Math.round(at), 0, 1, h)
    }
    // A name gives way to the one before it rather than write over it.
    function names(list) {
      let free = 0
      pen.font = "600 10px 'Space Grotesk', system-ui, sans-serif"
      pen.textBaseline = "top"
      pen.globalAlpha = 1
      pen.fillStyle = ink
      for (const mark of [...list].sort((a, b) => a.ms - b.ms)) {
        const text = `${mark.label || NAMES[mark.type]} ${clock(mark.ms)}`, wide = pen.measureText(text).width
        const left = Math.min(x(mark.ms) + 4, w - wide)
        if (left < free) continue
        pen.fillText(text, left, 1)
        free = left + wide + 8
      }
    }
    function tag(at, text) {
      pen.font = "600 10px 'IBM Plex Mono', monospace"
      pen.textBaseline = "top"
      const wide = pen.measureText(text).width + 8, left = at + wide + 2 > w ? at - wide - 1 : at + 2
      pen.globalAlpha = 1
      pen.fillStyle = "#0b0c10"
      pen.fillRect(left, 0, wide, 14)
      pen.fillStyle = ink
      pen.fillText(text, left + 4, 2)
    }
  }

  async function next() {
    if (reading >= READERS) return
    const el = [...near].find(cell => read.get(cell.dataset.levels) === undefined && !cells.get(cell)?.reading)
    if (!el) return
    const address = el.dataset.levels, cell = cells.get(el)
    reading++
    cell.reading = true
    next()
    try {
      const answer = await fetch(address, {signal: life.signal})
      read.set(address, answer.ok ? new Uint8Array(await answer.arrayBuffer()) : null)
      draw(el)
      if (answer.ok) el.classList.add("lib-wave-in")
    } catch { near.delete(el) } finally {
      reading--
      cell.reading = false
      if (!life.signal.aborted) next()
    }
  }

  const sight = new IntersectionObserver(entries => {
    for (const {target, isIntersecting} of entries) isIntersecting ? near.add(target) : near.delete(target)
    next()
  }, {root: pane, rootMargin: "200px"})
  const size = new ResizeObserver(entries => entries.forEach(({target}) => draw(target)))

  function refresh() {
    for (const el of cells.keys()) if (!el.isConnected) {
      sight.unobserve(el)
      size.unobserve(el)
      near.delete(el)
      cells.delete(el)
    }
    for (const el of table.querySelectorAll(".lib-wave")) {
      if (!cells.has(el)) {
        cells.set(el, {canvas: el.appendChild(document.createElement("canvas")), hover: null})
        sight.observe(el)
        size.observe(el)
      } else draw(el)
    }
    next()
  }

  const on = (target, type, run, capture = false) => target.addEventListener(type, run, {capture, signal: life.signal})
  const cellAt = event => event.target.closest?.(".lib-wave")
  const hover = (el, at) => {
    const cell = cells.get(el)
    if (cell && cell.hover !== at) { cell.hover = at; draw(el) }
  }
  on(table, "pointermove", event => {
    const el = cellAt(event)
    if (el) hover(el, Math.min(event.offsetX, Number(el.dataset.ms) / RULER_MS * el.clientWidth))
  })
  on(table, "pointerout", event => { const el = cellAt(event); if (el) hover(el, null) })
  on(table, "click", event => {
    const el = cellAt(event)
    if (!el || !read.get(el.dataset.levels)) return
    const at = event.offsetX / el.clientWidth * RULER_MS
    if (at < Number(el.dataset.ms)) play(el, at)
  })

  function play(el, at) {
    const {src} = el.dataset
    audio.dispatchEvent(new CustomEvent("beatgrid:play", {detail: {src, id: src.split("/").pop(), at_ms: Math.round(at)}}))
  }

  // A reading cut by the page's own exit shows as an error in WebKit: end it first.
  on(window, "beforeunload", () => life.abort())

  let last = null
  function follow() {
    const el = [...cells.keys()].find(plays) || null
    if (last && last !== el) draw(last)
    if (el) draw(el)
    last = el
  }
  for (const type of ["timeupdate", "playing", "seeked", "emptied"]) if (audio) on(audio, type, follow)

  refresh()
  return {
    refresh,
    // Arrows walk inside the record that plays, from its own row.
    skip(id, seconds) {
      const el = document.getElementById(`library-wave-${id}`)
      if (!el || !plays(el)) return false
      audio.currentTime = Math.max(0, Math.min((audio.duration || 0) - 1, audio.currentTime + seconds))
      return true
    },
    destroy() {
      life.abort()
      sight.disconnect()
      size.disconnect()
    },
  }
}
