// The server scores gaps in the shortened order. Keep the original row numbers
// in the list, even when a filter hides a neighbour or the block has holes.
export function destinations(order, ids, readings, hidden = new Set()) {
  const selected = new Set(ids)
  const origin = order.find(id => selected.has(id))
  const rest = order.filter(id => !selected.has(id))
  const scores = new Map(readings.map(score => [score.position, score]))
  const start = order.indexOf(origin)
  return Array.from({length: rest.length + 1}, (_, i) => {
    const position = i + 1
    if (i === start) return {position, origin: true, anchor: origin, after: false, reason: "Saiu daqui"}
    return {
      position, anchor: rest[i] || rest.at(-1), after: i === rest.length,
      ...(i ? scores.get(position) : {reason: "Abre a noite", detail: "Quem abre é escolha sua, sem nota."}),
    }
  }).filter(gap => gap.origin || !hidden.has(gap.anchor))
}

export function nextPlace(gaps, position, key, single = false) {
  const current = gaps.find(gap => gap.position === position)
  if (key === "Home") return gaps[0]
  if (key === "End") return gaps.at(-1)
  if (key === "m") return gaps.find(gap => gap.best) || current
  const up = key === "ArrowUp"
  return (up ? [...gaps].reverse() : gaps).find(gap =>
    (up ? gap.position < position : gap.position > position) && (single || gap.origin || gap.fit)
  ) || current
}

function node(tag, text, className) {
  const el = document.createElement(tag)
  el.textContent = text
  if (className) el.className = className
  return el
}

const rowFor = id => document.getElementById("set-track-" + id)
const control = id => document.getElementById("set-position-" + id)
const buttonFor = gap => document.querySelector('.set-place [data-place="' + gap.position + '"]')
const label = gap => [gap.reason, gap.detail].filter(Boolean).join(" · ")

export function mountSetCarry(hook, signal) {
  const root = hook.el
  const bar = root.querySelector("#set-carry-bar")
  const status = bar.querySelector('[role="status"]')
  const map = document.getElementById("set-carry-map")
  const setId = () => root.closest("#set-workspace").dataset.selectedSet
  const rows = () => [...root.querySelectorAll("li[data-track]")]
  const connected = () => hook.liveSocket.isConnected()
  let hand, wait, notice, pending

  function announce(text) {
    clearTimeout(notice)
    status.textContent = text
    bar.hidden = false
    if (!hand) notice = setTimeout(() => { bar.hidden = true }, 4000)
  }

  function clear() {
    clearTimeout(wait)
    hand = null
    delete root.dataset.carry
    bar.hidden = true
    map.replaceChildren()
    for (const row of root.querySelectorAll("[data-held]")) delete row.dataset.held
    for (const slot of root.querySelectorAll(".set-place")) slot.replaceChildren()
    hook.tape.carry(null)
  }

  function cancel(focus = true) {
    const id = hand.track
    clear()
    if (focus) hook.focusControl(control(id))
  }

  function drop({anchor, after, origin}) {
    if (origin) return cancel()
    if (!connected()) return offline()
    const {track, set_id, order, ids, dragging} = hand
    if (dragging) hook.tape.dropped()
    clear()
    pending = track
    hook.pushEvent("drop", {set_id, track, order, ids, anchor, after}, () => {
      if (pending !== track) return
      pending = null
      if (set_id !== setId() || dragging) return
      hook.focusControl(control(track))
      // Where it landed is the answer: show it with the records it now sits between.
      rowFor(track)?.scrollIntoView({block: "center", inline: "nearest"})
    })
  }

  function aim(gap, center = true) {
    if (!gap) return
    const old = hand.aim
    if (old) {
      for (const el of [buttonFor(old), map.querySelector("[data-aim]")]) el?.removeAttribute("data-aim")
    }
    hand.aim = gap
    const button = buttonFor(gap)
    if (!button) return
    const direction = old && !hand.dragging ? Math.sign(gap.position - old.position) : 0
    button.dataset.aim = String(direction)
    map.querySelector('[data-place="' + gap.position + '"]').dataset.aim = ""
    if (center) button.scrollIntoView({block: "center", inline: "nearest"})
    if (!hand.dragging) hook.tape.aim(button)
    announce("Posição " + gap.position + " de " + hand.total + ". " + label(gap))
  }

  function render(near) {
    root.dataset.carry = hand.dragging ? "drag" : "keys"
    const {ids, title, order, places} = hand
    const start = order.indexOf(ids[0]) + 1
    for (const id of ids) rowFor(id).dataset.held = ""
    const hidden = new Set(rows().filter(row => row.hidden).map(row => row.dataset.track))
    hand.gaps = destinations(order, ids, places, hidden)
    hand.total = order.length - ids.length + 1
    const marks = []
    for (const gap of hand.gaps) {
      const slot = gap.after ? root.querySelector("#set-place-end") : rowFor(gap.anchor).querySelector(".set-place")
      const button = node("button", "")
      button.type = "button"
      button.tabIndex = -1
      button.setAttribute("aria-label", (gap.origin ? "Devolver" : "Soltar") + " na posição " + gap.position + ". " + label(gap))
      const mark = node("span", "")
      mark.title = gap.position + " · " + label(gap)
      for (const el of [button, mark]) {
        el.dataset.place = gap.position
        el.dataset.fit = gap.fit || ""
        if (gap.best) el.dataset.best = ""
      }
      const text = node("span", "", "set-place-copy")
      const name = node("strong", title)
      const tempo = hand.bpm && Math.round(hand.bpm)
      name.prepend(node("em", "Da " + start + " → " + gap.position + " · "))
      text.append(name, node("span", gap.reason || ""), node("small", gap.detail || ""))
      if (tempo) name.append(node("em", " · " + tempo + " BPM", "set-place-mobile"))
      if (gap.enters === "jump" || gap.leaves === "jump") text.dataset.jump = ""
      button.append(node("i", ""), node("b", String(gap.position)), text)
      if (tempo) {
        const facts = node("span", tempo + " BPM", "set-place-tempo")
        facts.append(node("span", "Enter confirma · Esc devolve"))
        button.append(facts)
      }
      slot.replaceChildren(button)
      marks.push(mark)
    }
    map.replaceChildren(...marks)
    bar.querySelector("strong").textContent = title
    bar.querySelector("[data-summary]").textContent = hand.summary
    hook.tape.carry(hand)
    aim(hand.gaps.find(g => near && g.anchor === near.anchor && g.after === near.after) ||
      hand.gaps.find(g => g.origin), !hand.dragging)
  }

  function measure(track, dragging, near) {
    const items = rows()
    if (items.length < 2 || pending) return
    if (!connected()) return announce("Sem conexão. Tente quando voltar.")
    clearTimeout(wait)
    const source = rowFor(track)
    const order = items.map(row => row.dataset.track)
    const request = {track, set_id: setId()}
    const current = hand = {...request, order, dragging, near, steps: []}
    source.dataset.held = ""
    wait = setTimeout(() => announce("Medindo os lugares…"), 300)
    hook.pushEvent("places", request, data => {
      if (hand !== current) return
      clearTimeout(wait)
      if (!data?.places || !data.ids.every(id => rowFor(id))) {
        clear()
        return announce("O set mudou. Escolha a faixa de novo.")
      }
      Object.assign(hand, data)
      render(hand.near)
      for (const step of current.steps) if (hand === current) step()
    })
  }

  function offline() {
    if (!hand) return
    if (hand.dragging) return cancel(false)
    hand.steps = []
    announce("Sem conexão. Ela continua na " + rowFor(hand.track).dataset.position + ".")
  }

  function keys(event) {
    const {target, altKey} = event
    const key = event.key.toLowerCase() === "m" ? "m" : event.key
    if (event.defaultPrevented || event.isComposing || event.metaKey || event.ctrlKey ||
        target.matches("input:not([type=checkbox]),select,textarea,[contenteditable=true]")) return
    if (!hand) {
      const row = target.closest("li[data-track]")
      if (key !== "m" || altKey || !row || !root.contains(row) || event.repeat) return
      event.preventDefault()
      measure(row.dataset.track, false)
      return
    }
    if (hand.dragging) return
    if (key === "Tab") return cancel()
    if (!["Escape", "Enter", "m", "Home", "End", "ArrowUp", "ArrowDown", "Delete", " "].includes(key)) return
    event.preventDefault()
    event.stopPropagation()
    if (key === "Escape") return cancel()
    if (key === "Delete" || key === " ") return
    const step = () => key === "Enter" ? drop(hand.aim) : aim(nextPlace(hand.gaps, hand.aim.position, key, altKey))
    if (hand.aim) step()
    else if (!event.repeat && hand.steps.length < 8) hand.steps.push(step)
  }

  window.addEventListener("keydown", keys, {signal, capture: true})
  window.addEventListener("click", event => {
    const from = event.target.closest("[data-take]")
    if (from && root.contains(from)) {
      if (hand) cancel(false)
      const id = from.closest("li[data-track]").dataset.track
      control(id).focus({preventScroll: true})
      return measure(id, false)
    }
    if (!hand) return
    const slot = event.target.closest("[data-place]")
    if (slot && hand.gaps) {
      const gap = hand.gaps.find(g => g.position === Number(slot.dataset.place))
      if (gap) return map.contains(slot) ? aim(gap) : drop(gap)
    }
    cancel(bar.contains(event.target))
  }, {signal, capture: true})

  // Only start a preview after mountOrderDrag has accepted a real drag.
  root.addEventListener("dragstart", event => {
    if (!event.target.hasAttribute("data-drag-source")) return
    if (hand) cancel(false)
    measure(event.target.closest("li[data-track]").dataset.track, true)
  }, {signal})
  root.addEventListener("dragend", () => { if (hand?.dragging) cancel(false) }, {signal})
  signal.addEventListener("abort", () => { clearTimeout(wait); clearTimeout(notice) }, {once: true})

  return {
    jump(position) {
      if (!hand) return false
      const go = () => aim(hand.gaps.find(gap => gap.position === position))
      if (hand.gaps) go()
      else hand.steps.push(go)
      return true
    },
    locate(spot) {
      if (hand?.dragging) {
        hand.near = spot
        const gap = hand.gaps?.find(g => g.anchor === spot.anchor && !g.after)
        const next = spot.after && gap ? hand.gaps.find(g => g.position === gap.position + 1) : gap
        if (next && hand.aim !== next) aim(next, false)
      }
      return spot
    },
    commit(spot) {
      if (hand?.dragging) drop(spot)
    },
    offline,
    updated(force = false) {
      if (!hand) return
      const {set_id, track, dragging, aim: near, order} = hand
      const items = rows()
      if (setId() !== set_id || !rowFor(track) || items.length < 2) {
        clear()
        if (setId() === set_id && !rowFor(track)) announce("Essa faixa saiu do set em outra tela.")
      } else if (force || order.length !== items.length || items.some((row, i) => row.dataset.track !== order[i])) {
        clear()
        measure(track, dragging, near)
      } else if (near) {
        root.dataset.carry = dragging ? "drag" : "keys"
        for (const id of hand.ids) rowFor(id).dataset.held = ""
      }
    },
  }
}
