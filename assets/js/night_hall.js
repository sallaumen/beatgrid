// The Telão: the record on air in letters a dance floor reads from ten meters, its wave lit up
// to the needle, and the whole night underneath. It never says what comes next.
const el = (tag, id, parent) => parent.appendChild(Object.assign(document.createElement(tag), {id: `night-hall-${id}`}))
const two = n => String(n).padStart(2, "0")

export function mountHall(host, night, {opening, signal}) {
  const top = el("header", "top", host)
  const name = el("p", "name", top), hour = el("p", "clock", top)
  const card = el("div", "card", host)
  const title = el("p", "title", card), artist = el("p", "artist", card)
  const wave = el("canvas", "wave", host), strip = el("canvas", "night", host)
  const calm = matchMedia("(prefers-reduced-motion: reduce)")
  let open = false, shown = null, relief = null, awake = null

  function fit(canvas) {
    const {clientWidth: w, clientHeight: h} = canvas, scale = Math.min(2, devicePixelRatio || 1)
    if (canvas.width !== Math.round(w * scale) || canvas.height !== Math.round(h * scale)) {
      canvas.width = w * scale
      canvas.height = h * scale
      if (canvas === strip) relief = null
    }
    const pen = canvas.getContext("2d")
    pen.setTransform(scale, 0, 0, scale, 0, 0)
    pen.clearRect(0, 0, w, h)
    return {pen, w, h}
  }

  function write(record) {
    title.textContent = record ? record.title : night.name
    artist.textContent = record ? record.artist : opening()
    title.style.setProperty("--chars", Math.max(12, title.textContent.length))
  }

  // The record that leaves goes out to the left, the one that arrives comes from the right:
  // the way the needle runs.
  function change(record) {
    const id = record?.id ?? null
    if (shown === id) return
    const first = shown === null
    shown = id
    if (first || calm.matches || !open) return write(record)
    card.animate([{opacity: 1, translate: "0"}, {opacity: 0, translate: "-3vw"}], {duration: 260, easing: "ease-in", fill: "forwards"})
      .finished.then(leaving => {
        write(record)
        leaving.cancel()
        card.animate([{opacity: 0, translate: "3vw"}, {opacity: 1, translate: "0"}], {duration: 420, easing: "cubic-bezier(.2, 0, 0, 1)"})
      }, () => {})
  }

  function drawWave(record, into, rest) {
    const {pen, w, h} = fit(wave), mid = h / 2
    if (rest != null) {
      // The floor thanks and trades partners: the line opens and the green mark closes with it.
      const half = Math.min(1, rest / Math.max(.1, night.gap)) * w / 2
      pen.fillStyle = "#5ad1a0"
      pen.fillRect(w / 2 - half, mid - 2, half * 2, 4)
      return
    }
    if (!record?.rms) return
    const pitch = Math.max(5, w / 210), bar = pitch * .66, count = Math.floor(w / pitch)
    const slice = record.rms.length / count, peak = Math.max(...record.rms, .001), at = into / record.dur * w
    pen.fillStyle = record.color
    for (let n = 0; n < count; n++) {
      const from = Math.floor(n * slice), to = Math.max(from + 1, Math.floor((n + 1) * slice))
      const tall = Math.max(2, Math.max(...record.rms.slice(from, to)) / peak * h)
      pen.globalAlpha = n * pitch < at ? 1 : .26
      pen.fillRect(n * pitch, mid - tall / 2, bar, tall)
    }
    pen.globalAlpha = 1
    pen.fillStyle = "#eef0f5"
    pen.fillRect(at - 1.5, 0, 3, h)
  }

  // Every record of the night on one line; what has been danced is lit.
  function drawNight(now) {
    const {pen, w, h} = fit(strip), span = night.total || 1
    if (!relief) {
      relief = new Path2D()
      relief.colors = night.tracks.map(track => {
        const path = new Path2D(), from = track.at / span * w, wide = Math.max(1, track.dur / span * w - 2)
        const peak = track.rms ? Math.max(...track.rms, .001) : 1
        for (let x = 0; x < wide; x++) {
          const level = track.rms ? track.rms[Math.floor(x / wide * track.rms.length)] / peak : .04
          path.rect(from + x, h - Math.max(1, level * (h - 4)), 1, Math.max(1, level * (h - 4)))
        }
        return {path, color: track.color, from, wide}
      })
    }
    const at = now == null ? -1 : now / span * w
    for (const {path, color, from, wide} of relief.colors) {
      pen.fillStyle = color
      pen.globalAlpha = from + wide <= at ? .9 : .28
      pen.fill(path)
      if (from < at && at < from + wide) {
        pen.save()
        pen.beginPath()
        pen.rect(from, 0, at - from, h)
        pen.clip()
        pen.globalAlpha = .9
        pen.fill(path)
        pen.restore()
      }
    }
    pen.globalAlpha = 1
    if (at >= 0) { pen.fillStyle = "#eef0f5"; pen.fillRect(at - 1, 0, 2, h) }
  }

  let state = {record: null, into: 0, now: null, rest: null}
  function paint(next = state) {
    state = next
    if (!open) return
    const time = new Date(), text = `${two(time.getHours())}:${two(time.getMinutes())}`
    if (hour.textContent !== text) hour.textContent = text
    change(state.record)
    drawWave(state.record, state.into, state.rest)
    drawNight(state.now)
  }

  async function show(on) {
    if (on === open) return
    open = on
    host.hidden = !on
    if (on) {
      name.textContent = night.name
      shown = null
      write(state.record)
      shown = state.record?.id ?? null
      relief = null
      paint()
      // A party outlasts the display's own timeout.
      awake = await navigator.wakeLock?.request("screen").catch(() => null)
      if (!open) awake?.release()
      await host.requestFullscreen?.().catch(() => {})
    } else {
      awake?.release()
      if (document.fullscreenElement === host) await document.exitFullscreen()
    }
  }
  document.addEventListener("fullscreenchange", () => { if (open && !document.fullscreenElement) show(false) }, {signal})
  host.addEventListener("click", () => show(false), {signal})
  // Before the page's own keys: here Escape only leaves the Telão.
  window.addEventListener("keydown", event => {
    if (!open || event.key !== "Escape") return
    event.preventDefault()
    event.stopImmediatePropagation()
    show(false)
  }, {signal, capture: true})
  new ResizeObserver(() => paint()).observe(host)

  return {show, paint, redraw() { relief = null; paint() }, close: () => show(false)}
}
