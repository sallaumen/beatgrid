// The pauta under a deck's pads: the roteiro sliding toward the needle, in two lanes
// (VOZ, BANDA). Each move is a button: tapping takes it out of the roteiro (or puts it
// back) before Auto gets there. The booth's frame loop calls paint(positionMs).

const STATE_TEXT = {
  next: n => `em ${n} ${n === 1 ? "tempo" : "tempos"}`,
  armed: () => "armado",
  on: () => "soando",
  later: () => "",
  past: () => "",
  skipped: () => "fora",
}

export function mountPauta({root, d, fx}) {
  const lanes = {voz: root.querySelector("[data-lane=voz]"), banda: root.querySelector("[data-lane=banda]")}
  const empty = root.querySelector("[data-pauta-empty]")
  const chips = new Map() // move id → button
  const aborts = new AbortController()

  function chip(item) {
    let button = chips.get(item.id)
    if (!button) {
      button = root.ownerDocument.createElement("button")
      button.type = "button"
      button.className = "booth-pauta-chip"
      button.dataset.id = item.id
      button.append(root.ownerDocument.createElement("span"), root.ownerDocument.createElement("small"))
      button.addEventListener("click", () => {
        if (button.dataset.hand === "true") return
        fx.skip(d, button.dataset.id)
      }, {signal: aborts.signal})
      chips.set(item.id, button)
      lanes[item.layer]?.append(button)
    }
    return button
  }

  function set(el, key, value) {
    if (el.dataset[key] !== value) el.dataset[key] = value
  }

  return {
    paint(positionMs) {
      const {items, playhead, on} = fx.pauta(d, positionMs)
      // Each lane draws the needle behind its moves, so a name stays readable as it crosses.
      const at = `${(playhead * 100).toFixed(2)}%`
      if (root.style.getPropertyValue("--needle") !== at) root.style.setProperty("--needle", at)
      const seen = new Set()
      for (const item of items) {
        seen.add(item.id)
        const button = chip(item)
        const band = item.layer === "banda"
        const left = Math.max(0, Math.min(1, band ? item.x0 : item.x1))
        const width = band ? Math.max(0, Math.min(1, item.x1) - left) : 0
        button.style.left = `${(left * 100).toFixed(2)}%`
        button.style.width = band ? `${(width * 100).toFixed(2)}%` : ""
        set(button, "state", item.state)
        set(button, "hand", String(Boolean(item.hand)))
        const [name, count] = button.children
        if (name.textContent !== item.name) name.textContent = item.name
        const text = STATE_TEXT[item.state](item.beatsLeft)
        if (count.textContent !== text) count.textContent = text
        const action = item.hand ? "armado à mão" : item.state === "skipped" ? "toque para voltar ao roteiro" : "toque para tirar do roteiro"
        const label = `${item.name}${item.label ? ` em “${item.label}”` : ""}${text ? `, ${text}` : ""}, ${action}`
        if (button.getAttribute("aria-label") !== label) button.setAttribute("aria-label", label)
        button.disabled = Boolean(item.hand) || item.state === "past" || item.state === "on" || item.state === "armed"
      }
      for (const [id, button] of chips) {
        if (seen.has(id)) continue
        button.remove()
        chips.delete(id)
      }
      const quiet = items.length === 0
      if (empty.hidden !== !quiet) empty.hidden = !quiet
      if (quiet) {
        const text = on ? "Nada do roteiro nos próximos 16 tempos." : "Ligue o Auto para ver o roteiro aqui."
        if (empty.textContent !== text) empty.textContent = text
      }
    },
    destroy() {
      aborts.abort()
      for (const button of chips.values()) button.remove()
      chips.clear()
    },
  }
}
