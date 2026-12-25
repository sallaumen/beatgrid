// The portrait already accounts for breathers. Use its absolute positions
// until a missing duration makes the rest of the timetable unknowable.
export function handoffs(tracks, start) {
  const rows = []
  let from, timed = true
  tracks.forEach((t, index) => {
    if (t.block && from) {
      const seconds = Math.floor(start + t.at)
      const time = [Math.floor(seconds / 3600) % 24, Math.floor(seconds / 60) % 60, seconds % 60]
        .map(n => String(n).padStart(2, "0")).join(":")
      rows.push({
        from, to: t.block, outgoing: tracks[index - 1], incoming: t, index,
        time: timed ? time : null, day: timed ? Math.floor(seconds / 86400) : null,
      })
    }
    if (t.block) from = t.block
    if (!(t.ms > 0)) timed = false
  })
  return rows
}

const timing = row => row.time ? row.time + (row.day ? " (+" + row.day + " d)" : "") : "Há faixa sem duração"
const measures = t => [t.bpm && Math.round(t.bpm) + " BPM", t.camelot, t.gone && "Indisponível"].filter(Boolean).join(" · ")
const credit = t => [t.title, t.artist, measures(t)].filter(Boolean).join(" · ")
const note = "Horários estimados pelas faixas inteiras e pelos respiros, sem descontar sobreposições."

export function handoffText(name, rows) {
  return [name, note, ...rows.map(row => [
    timing(row) + "  " + row.from + " → " + row.to,
    "Sai  " + credit(row.outgoing), "Entra  " + credit(row.incoming),
  ].join("\n"))].join("\n\n")
}

export function mountHandoffs(el, night, start, focusRec, signal) {
  const open = el.querySelector("#night-turns")
  if (!open) return
  const dialog = el.querySelector("#night-changes")
  const list = dialog.querySelector("ol")
  const status = dialog.querySelector("[role=status]")
  const hint = status.textContent
  const copy = dialog.querySelector("[data-copy-turns]")
  const on = (node, fn) => node.addEventListener("click", fn, {signal})
  const make = (tag, text, cls) => {
    const node = document.createElement(tag)
    if (text) node.textContent = text
    if (cls) node.className = cls
    return node
  }
  const side = (block, track, label) => {
    const cell = make("span", "", "turn-track")
    cell.append(make("small", label + " · " + block), make("strong", track.title),
      make("span", track.artist), make("span", measures(track), "mono"))
    if (track.gone) cell.dataset.missing = "true"
    return cell
  }
  let rows
  function select(button) {
    if (!button) return
    for (const item of list.querySelectorAll("button")) item.tabIndex = item === button ? 0 : -1
    button.focus({preventScroll: true})
    button.scrollIntoView({block: "nearest"})
  }
  list.addEventListener("keydown", event => {
    if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return
    const items = Array.from(list.querySelectorAll("button"))
    const index = items.indexOf(event.target)
    if (index < 0) return
    const target = {ArrowDown: index + 1, ArrowUp: index - 1, Home: 0, End: items.length - 1}
    if (!Object.hasOwn(target, event.key)) return
    event.preventDefault()
    select(items[target[event.key]])
  }, {signal})
  on(open, () => {
    rows = handoffs(night.tracks, start())
    list.replaceChildren(...rows.map(row => {
      const item = make("li")
      const go = make("button")
      go.type = "button"
      go.dataset.index = row.index
      const clock = make("span", row.time ? "≈ " + row.time.slice(0, 5) : "—", "mono")
      go.title = "Localizar a entrada no retrato"
      const day = row.day === 1 ? "Dia seguinte" : "+" + row.day + " dias"
      if (!row.time || row.day) clock.append(make("small", row.time ? day : "Sem duração"))
      go.append(clock, side(row.from, row.outgoing, "Sai"), side(row.to, row.incoming, "Entra"))
      item.append(go)
      return item
    }))
    status.textContent = hint
    dialog.showModal()
    list.scrollTop = 0
    select(list.querySelector("button"))
  })
  on(list, event => {
    const button = event.target.closest("button[data-index]")
    if (!button) return
    dialog.close()
    focusRec(Number(button.dataset.index))
  })
  on(copy, async () => {
    try {
      await navigator.clipboard.writeText(handoffText(night.name, rows))
      status.textContent = "Trocas copiadas."
    } catch {
      status.textContent = "O navegador não deixou copiar."
    }
  })
}
