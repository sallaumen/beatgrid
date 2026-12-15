const names = {bass_lift: "Retorno do grave", beat_tuck: "Recorte rítmico"}
const states = {upcoming: "Previsto", active: "No ar", played: "Tocado", interrupted: "Interrompido"}
const percent = (position, duration) => Math.max(0, Math.min(100, 100 * position / duration))

function eventSlot(row, mark, formatTime) {
  const name = row.querySelector("[data-show-name]")
  const time = row.querySelector("[data-show-time]")
  const state = row.querySelector("[data-show-state]")
  let previous = null

  return (event, duration) => {
    if (!event) {
      if (!row.hidden) row.hidden = true
      if (!mark.hidden) mark.hidden = true
      previous = null
      return
    }
    if (previous && previous.kind === event.kind && previous.status === event.status &&
        previous.atMs === event.atMs && previous.endMs === event.endMs && previous.duration === duration) return

    previous = {...event, duration}
    row.hidden = false
    row.dataset.state = mark.dataset.state = event.status
    name.textContent = names[event.kind] ?? "Efeito"
    state.textContent = states[event.status]
    time.textContent = formatTime(event.atMs)
    mark.hidden = !(duration > 0)
    if (!mark.hidden) {
      mark.style.left = percent(event.atMs, duration) + "%"
      mark.style.width = (percent(event.endMs, duration) - percent(event.atMs, duration)) + "%"
    }
  }
}

// Follow the room engine's score. Seeing the playhead cross a cue never proves it played.
export function mountShowTimeline(root, engine, formatTime) {
  const button = root.querySelector("button")
  const armed = root.querySelector("[data-show-armed]")
  const clock = root.querySelector("[data-show-clock]")
  const empty = root.querySelector("[data-show-empty]")
  const axis = root.querySelector("[data-show-axis]")
  const head = root.querySelector("[data-show-head]")
  const marks = root.querySelectorAll("[data-show-mark]")
  const slots = Array.from(root.querySelectorAll("[data-show-event]"),
    (row, i) => eventSlot(row, marks[i], formatTime))
  let previousTick = null, previousDuration = null

  function paint(snap) {
    const score = snap.score
    if (!score) return
    if (button.disabled) button.disabled = false
    const selected = String(score.armed)
    if (button.getAttribute("aria-pressed") !== selected) {
      button.setAttribute("aria-pressed", selected)
      armed.textContent = score.armed ? "Armados" : "Desarmados"
    }

    const deck = snap[snap.activeDeck]
    const hasTrack = score.trackId && deck?.trackId === score.trackId
    const events = hasTrack ? score.events : []
    const duration = hasTrack ? deck.durMs : 0
    slots.forEach((slot, i) => slot(events[i], duration))
    const message = events.length ? "" : !score.armed ? "Retorno do grave e recorte rítmico nas viradas."
      : !hasTrack ? "Aguardando uma faixa no ar."
      : score.awaitingAudio ? "Sem análise de áudio disponível."
      : "Nenhum gesto de pulso previsto."
    if (empty.textContent !== message) empty.textContent = message
    if (empty.hidden !== !!events.length) empty.hidden = !!events.length

    const showAxis = hasTrack && duration > 0 && (score.armed || events.length > 0)
    if (axis.hidden !== !showAxis) axis.hidden = !showAxis
    if (clock.hidden !== !showAxis) clock.hidden = !showAxis
    if (!showAxis) {
      previousTick = null
      return
    }
    const label = snap.activeDeck.toUpperCase() + " · " + formatTime(score.positionMs)
    if (clock.textContent !== label) clock.textContent = label
    const tick = Math.floor(score.positionMs / 100)
    if (tick !== previousTick || duration !== previousDuration) {
      head.style.left = percent(score.positionMs, duration) + "%"
      previousTick = tick
      previousDuration = duration
    }
  }

  button.onclick = () => {
    engine.setShowArmed(!engine.snapshot().score.armed)
    paint(engine.snapshot())
  }
  paint(engine.snapshot())
  return {paint, destroy() { button.onclick = null }}
}

// Session entries arrive from audio callbacks, including while animation frames are suspended.
export function mountShowHistory(panel, count, formatTime) {
  const list = panel.querySelector("ol")
  const empty = panel.querySelector("[data-history-empty]")
  const template = panel.querySelector("template").content.firstElementChild
  const clock = new Intl.DateTimeFormat("pt-BR", {hour: "2-digit", minute: "2-digit", second: "2-digit"})
  let lastTransition = null

  function add(name, status, record, atMs) {
    const row = template.cloneNode(true)
    const stamp = new Date()
    const time = row.querySelector("time")
    time.dateTime = stamp.toISOString()
    time.textContent = clock.format(stamp)
    row.querySelector("[data-history-name]").textContent = name
    const state = row.querySelector("[data-history-state]")
    state.textContent = status
    row.querySelector("[data-history-record]").textContent = record
    row.querySelector("[data-history-position]").textContent = Number.isFinite(atMs) ? formatTime(atMs) : ""
    list.prepend(row)
    empty.hidden = true
    count.textContent = String(list.childElementCount)
    return state
  }

  return {
    gesture({kind, status, deck, title, atMs}) {
      add(names[kind] ?? "Efeito", states[status], title || "Deck " + deck.toUpperCase(), atMs)
    },
    transition({fromTrackId, fromTitle, toTitle, deck, mode, atMs}, name) {
      const from = fromTitle || "Deck " + (deck === "a" ? "B" : "A")
      const to = toTitle || "Deck " + deck.toUpperCase()
      const status = mode === "auto" ? "Passagem automática" : "Passagem manual"
      lastTransition = {fromTrackId, state: add(name, status, from + " → " + to, atMs)}
    },
    cancelled(trackId) {
      if (lastTransition?.fromTrackId === trackId) lastTransition.state.textContent = "Passagem cancelada"
    },
    clear() {
      list.replaceChildren()
      count.textContent = "0"
      empty.hidden = false
      lastTransition = null
    }
  }
}
