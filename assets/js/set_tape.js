// The night as one tape that runs down the set's list. Each record is its own wave, as tall as
// it is long, hanging at its tempo; between two records the tape bends when the tempo carries,
// tears with an amber bar as wide as the jump, and rests on a dotted line where the floor does.
import {levelsOf, loudness, mountWaveReader} from "./wave_reader.js"

const HALF = 26 // px, the widest a wave gets on each side of its tempo
const OPEN = 120 // px over a row from which an open passage owns the space

// The tempos the tape spans, whole tens with some air, never narrower than 40 BPM.
export function tempoScale(tempos) {
  if (!tempos.length) return null
  let low = Math.floor((Math.min(...tempos) - 3) / 10) * 10
  let high = Math.ceil((Math.max(...tempos) + 3) / 10) * 10
  while (high - low < 40) { low -= 10; if (high - low < 40) high += 10 }
  const step = high - low > 80 ? 20 : 10
  const ticks = []
  for (let bpm = Math.ceil(low / step) * step; bpm <= high; bpm += step) ticks.push(bpm)
  return {low, high, ticks}
}

export function mountSetTape(scroll) {
  const audio = document.getElementById("player-audio")
  const life = new AbortController()
  const canvases = new Map()
  const reader = mountWaveReader(scroll, el => draw(el))
  let scale = null

  const tapes = () => [...scroll.querySelectorAll(".set-tape")]
  const bpmOf = el => Number(el.dataset.bpm) || null
  const plays = el => Boolean(audio?.getAttribute("src")?.startsWith(el.dataset.src))
  const place = (bpm, width) => HALF + (bpm - scale.low) / (scale.high - scale.low) * (width - 2 * HALF)

  function draw(el) {
    const canvas = canvases.get(el), {clientWidth: w, clientHeight: h} = el
    if (!canvas || !w || !h || !scale) return
    const ratio = devicePixelRatio || 1, pen = canvas.getContext("2d"), style = getComputedStyle(el)
    canvas.width = w * ratio
    canvas.height = h * ratio
    pen.scale(ratio, ratio)
    const paint = name => style.getPropertyValue(name)

    const item = el.closest("li"), row = item.querySelector("[data-set-row]")
    const top = row.offsetTop - el.offsetTop, tall = row.offsetHeight
    const clear = top < OPEN ? 0 : top
    pen.fillStyle = paint("--border-subtle")
    for (const bpm of scale.ticks) pen.fillRect(Math.round(place(bpm, w)), clear, 1, h - clear)

    const x = place(bpmOf(el) || (scale.low + scale.high) / 2, w)
    const before = item.previousElementSibling
    const from = before && !before.hidden && bpmOf(before.querySelector(".set-tape"))
    if (from && bpmOf(el) && !clear) seam(place(from, w), top)

    const levels = levelsOf(el)
    pen.fillStyle = bpmOf(el) ? style.color : paint("--text-faint")
    if (levels === null) {
      pen.fillStyle = paint("--coral")
      for (let y = 0; y < tall; y += 7) pen.fillRect(x - 1, top + y, 2, 4)
    } else if (!levels) {
      pen.globalAlpha = .35
      pen.fillRect(x - 1, top, 2, tall)
    } else {
      const heard = plays(el) ? audio.currentTime * 1000 / Number(el.dataset.ms) * tall : 0
      const slice = levels.length / tall
      for (let n = 0; n < tall; n++) {
        const half = Math.max(.5, loudness(levels, n * slice, (n + 1) * slice) * HALF)
        pen.globalAlpha = n < heard ? 1 : .62
        pen.fillRect(x - half, top + n, half * 2, 1)
      }
      if (heard) {
        pen.globalAlpha = 1
        pen.fillStyle = paint("--text-primary")
        pen.fillRect(x - HALF, top + heard, HALF * 2, 1)
      }
    }

    function seam(was, gap) {
      const kind = el.dataset.seam
      pen.lineWidth = kind === "rest" ? 1.5 : 1
      pen.setLineDash(kind === "rest" ? [2, 4] : [])
      pen.strokeStyle = kind === "rest" ? paint("--green") : style.color
      pen.beginPath()
      pen.moveTo(was, 0)
      if (kind === "jump") {
        const at = Math.round(gap / 2)
        pen.lineTo(was, at)
        pen.moveTo(x, at)
        pen.lineTo(x, gap)
        pen.stroke()
        pen.fillStyle = paint("--amber")
        pen.fillRect(Math.min(was, x), at - 1, Math.abs(x - was), 2)
      } else {
        pen.bezierCurveTo(was, gap * .6, x, gap * .4, x, gap)
        pen.stroke()
      }
      pen.setLineDash([])
    }
  }

  function ruler() {
    const ticks = scroll.querySelector(".set-tape-ticks")
    if (!ticks || !scale) return
    const width = ticks.clientWidth
    ticks.replaceChildren(...scale.ticks.map(bpm => {
      const tick = document.createElement("span")
      tick.textContent = bpm
      tick.style.left = `${place(bpm, width)}px`
      return tick
    }))
  }

  const size = new ResizeObserver(entries => {
    for (const {target} of entries) canvases.has(target) ? draw(target) : ruler()
  })

  function refresh() {
    const all = tapes()
    scale = tempoScale(all.map(bpmOf).filter(Boolean))
    for (const el of canvases.keys()) if (!el.isConnected) {
      reader.forget(el)
      size.unobserve(el)
      canvases.delete(el)
    }
    for (const el of all) {
      if (canvases.has(el)) draw(el)
      else {
        canvases.set(el, el.appendChild(document.createElement("canvas")))
        reader.watch(el)
        size.observe(el)
      }
    }
    const ticks = scroll.querySelector(".set-tape-ticks")
    if (ticks) size.observe(ticks)
    ruler()
    reader.next()
  }

  let last = null
  function follow() {
    const el = tapes().find(plays) || null
    if (last && last !== el) draw(last)
    if (el) draw(el)
    last = el
  }
  for (const type of ["timeupdate", "playing", "seeked", "emptied"]) audio?.addEventListener(type, follow, {signal: life.signal})

  // A new order glides from where each record was on screen, so the eye keeps the one that
  // moved. It starts with the next frame, once the page has brought that record into view.
  let was = null, carried = -Infinity
  const rows = () => [...scroll.querySelectorAll("li[data-track]:not([hidden])")]
  const places = () => new Map(rows().map((row, n) => [row.id, {row, n, y: row.offsetTop - scroll.scrollTop}]))
  function glide(before) {
    const now = places(), moved = [...now].some(([id, {n}]) => before.has(id) && before.get(id).n !== n)
    if (!moved || matchMedia("(prefers-reduced-motion: reduce)").matches) return
    const seen = y => y > -100 && y < scroll.clientHeight
    const jump = ([id, {n}]) => Math.abs(n - (before.get(id)?.n ?? n))
    const [carriedId] = [...now].reduce((a, b) => jump(b) > jump(a) ? b : a)
    for (const [id, {row, y}] of now) {
      const old = before.get(id)?.y
      if (old === undefined || old === y || !seen(y)) continue
      // From out of sight, only the side it came from.
      const by = seen(old) ? old - y : Math.sign(old - y) * 48
      // The one that moved passes over the others, never under them.
      const zIndex = id === carriedId ? 2 : "auto"
      row.animate([{transform: `translateY(${by}px)`, zIndex}, {transform: "none", zIndex}],
        {duration: 200, easing: "cubic-bezier(.2, 0, 0, 1)"})
    }
  }

  refresh()
  return {
    remember() { was = places() },
    // The hand already carried this record to its place: nothing left to show.
    dropped() { carried = performance.now() },
    updated() {
      const before = was
      refresh()
      if (before?.size && performance.now() - carried > 2_000) requestAnimationFrame(() => glide(before))
    },
    destroy() {
      life.abort()
      reader.destroy()
      size.disconnect()
    },
  }
}

// Digits typed over the list go to that place: "31" is one gesture, not thirty presses.
export function mountPlaceJump(scroll, go, signal) {
  let typed = "", timer = null
  const hint = () => scroll.querySelector(".set-tape-hint")
  const rest = hint()?.textContent
  function clear() {
    typed = ""
    clearTimeout(timer)
    if (hint()) hint().textContent = rest
  }
  function jump() {
    const row = scroll.querySelector(`li[data-position="${Number(typed)}"]`)
    clear()
    if (row && !row.hidden) go(row)
  }
  window.addEventListener("keydown", event => {
    const {target, key} = event
    if (event.defaultPrevented || event.isComposing || event.metaKey || event.ctrlKey || event.altKey) return
    if (target !== document.body && !scroll.contains(target)) return
    if (target.matches("input:not([type=checkbox]), select, textarea")) return
    if (/^\d$/.test(key) && typed.length < 3) {
      typed += key
      if (hint()) hint().textContent = `Ir para a faixa ${typed}`
      clearTimeout(timer)
      timer = setTimeout(jump, 600)
    } else if (typed && key === "Enter") jump()
    else if (typed && key === "Escape") clear()
    else return
    event.preventDefault()
  }, {signal, capture: true})
}
