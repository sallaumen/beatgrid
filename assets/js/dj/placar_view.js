// The Placar panel: totals, the saldo line and the lances, filtered. It reads the
// pure Placar (placar.js) and owns only its DOM; the booth hook feeds the lances.

import {saldoLine, SOURCES} from "./placar.js"

const FILTERS = {
  todos: () => true,
  bons: l => l.points > 0,
  ruins: l => l.points < 0,
  ...Object.fromEntries(SOURCES.map(source => [source, l => l.source === source])),
}

const signed = n => (n > 0 ? "+" : n < 0 ? "−" : "") + Math.abs(n)

export function mountPlacar({root, saldoBadge, toggle = null, placar, now = () => Date.now()}) {
  const q = selector => root.querySelector(selector)
  const list = q("ol"), empty = q("[data-placar-empty]")
  const template = q("template").content.firstElementChild
  const path = q("[data-placar-line]"), zero = q("[data-placar-zero]")
  const time = new Intl.DateTimeFormat("pt-BR", {hour: "2-digit", minute: "2-digit"})
  let filter = "todos"

  function paintTotals() {
    const {saldo, good, bad, minutes, perMinute} = placar.summary()
    q("[data-placar-saldo]").textContent = signed(saldo)
    q("[data-placar-saldo]").dataset.sign = String(Math.sign(saldo))
    q("[data-placar-rate]").textContent = perMinute == null ? "—" : perMinute.toLocaleString("pt-BR", {maximumFractionDigits: 2})
    q("[data-placar-good]").textContent = String(good)
    q("[data-placar-bad]").textContent = String(bad)
    q("[data-placar-minutes]").textContent = `${Math.floor(minutes)} min`
    saldoBadge.textContent = signed(saldo)
    saldoBadge.dataset.sign = String(Math.sign(saldo))
  }

  // The running saldo as a step line; the scale always shows zero and the extremes.
  function paintLine() {
    const {startedAt} = placar.summary()
    const lances = placar.lances()
    if (startedAt == null || lances.length === 0) {
      path.setAttribute("d", "")
      return
    }
    const points = saldoLine(lances, startedAt, now())
    const ys = points.map(p => p.y)
    const lo = Math.min(0, ...ys) - 1, hi = Math.max(0, ...ys) + 1
    const y = v => (100 - ((v - lo) / (hi - lo)) * 100).toFixed(1)
    path.setAttribute("d", points.map((p, i) => `${i ? "L" : "M"}${(p.x * 600).toFixed(1)} ${y(p.y)}`).join(""))
    zero.setAttribute("y1", y(0))
    zero.setAttribute("y2", y(0))
  }

  function paintList() {
    const shown = placar.lances().filter(FILTERS[filter]).slice().reverse()
    list.replaceChildren(...shown.map(lance => {
      const row = template.cloneNode(true)
      row.querySelector("time").textContent = time.format(new Date(lance.at))
      const points = row.querySelector("[data-points]")
      points.textContent = signed(lance.points)
      points.dataset.sign = String(Math.sign(lance.points))
      row.querySelector("[data-reason]").textContent = lance.reason
      row.querySelector("[data-source]").textContent = lance.source
      row.querySelector("[data-where]").textContent = lance.where
      return row
    }))
    empty.hidden = placar.lances().length > 0
  }

  function paint() {
    paintTotals()
    paintLine()
    paintList()
  }

  const aborts = new AbortController()
  for (const button of root.querySelectorAll("[data-filter]")) {
    button.addEventListener("click", () => {
      filter = button.dataset.filter
      for (const other of root.querySelectorAll("[data-filter]")) other.setAttribute("aria-pressed", String(other === button))
      paintList()
    }, {signal: aborts.signal})
  }
  // The panel opens just under its own button, so the button stays in reach to close it.
  root.addEventListener("toggle", e => {
    if (e.newState !== "open") return
    const below = toggle?.getBoundingClientRect().bottom
    if (Number.isFinite(below)) root.style.top = `${Math.round(below + 6)}px`
    paint()
  }, {signal: aborts.signal})
  q("[data-placar-clear]")?.addEventListener("click", () => {
    placar.clear()
    paint()
  }, {signal: aborts.signal})
  // The per-minute rate and the line's time axis move on while the set plays.
  const ticker = setInterval(() => {
    if (root.matches?.(":popover-open")) paint()
    else paintTotals()
  }, 15_000)
  paint()

  return {
    // A lance from the booth: added, painted, and handed back for the event log.
    add(lance) {
      const entry = placar.add(lance)
      if (entry) paint()
      return entry
    },
    start() {
      placar.start()
      paintTotals()
    },
    paint,
    destroy() {
      clearInterval(ticker)
      aborts.abort()
    },
  }
}
