// Pads, MIDI and the compact strip all follow the engine's accepted loop.
// Only the next pad length is local to the strip, never a second running loop.
const PADS = [0.5, 1, 2, 4, 8]

export function loopLength(loop) {
  const beats = loop.beats ?? loop.resizedBeats
  if (beats != null) {
    const short = beats === 0.5 ? "½" : beats === 0.25 ? "¼" : beats.toLocaleString("pt-BR")
    return {short, label: beats === 0.5 ? "meio tempo" : `${short} ${beats === 1 ? "tempo" : "tempos"}`}
  }
  const ms = Math.round(loop.endMs - loop.startMs)
  const short = ms < 1000 ? `${ms} ms` : `${(ms / 1000).toLocaleString("pt-BR", {maximumFractionDigits: 2})} s`
  return {short, label: short}
}

export function mountLoopControls({doc, engine, d, notice}) {
  const aborts = new AbortController()
  const find = id => doc.getElementById(`dj-${id}-${d}`)
  const deck = engine.decks[d], group = find("loopstrip"), toggle = find("quickloop")
  const half = find("loophalf"), double = find("loopdouble")
  const name = d.toUpperCase()
  let selected = 4
  const listen = (button, run) => button.addEventListener("click", run, {signal: aborts.signal})
  const pads = PADS.map(beats => {
    const button = doc.getElementById(`dj-loop-${d}-${beats}`)
    listen(button, () => engine.beatLoop(d, beats))
    return {beats, button}
  })

  function sync() {
    const loop = deck.loop
    const beats = loop.beats ?? loop.resizedBeats
    if (loop.on && PADS.includes(beats)) selected = beats
    for (const pad of pads) pad.button.setAttribute("aria-pressed", String(loop.on && loop.beats === pad.beats))
    const {short, label} = loopLength(loop.on ? loop : {beats: selected})
    const action = loop.on ? "Sair do" : "Iniciar"
    toggle.setAttribute("aria-pressed", String(loop.on))
    toggle.setAttribute("aria-label", `${action} loop de ${label} no deck ${name}`)
    toggle.title = toggle.getAttribute("aria-label")
    toggle.querySelector("[data-loop-action-label]").textContent = loop.on ? "Sair" : "Loop"
    toggle.querySelector("[data-loop-length]").textContent = short
    half.disabled = loop.on ? loop.endMs - loop.startMs <= 30 : selected === PADS[0]
    double.disabled = !loop.on && selected === PADS.at(-1)
    if (!loop.on) toggle.style.removeProperty("--loop-phase")
  }

  function resize(action) {
    const loop = deck.loop
    if (!loop.on) {
      selected *= action === "half" ? 0.5 : 2
      sync()
      return
    }
    engine.loopControl(d, action)
    if (deck.loop.endMs === loop.endMs && action === "double") {
      notice(`Não cabe o dobro do loop até o fim da faixa no deck ${name}.`)
    }
  }

  listen(toggle, () => deck.loop.on ? engine.loopControl(d, "toggle") : engine.beatLoop(d, selected))
  listen(half, () => resize("half"))
  listen(double, () => resize("double"))
  for (const action of ["half", "double", "reloop"]) {
    listen(doc.getElementById(`dj-loopctl-${d}-${action}`), () => {
      if (action !== "reloop" && deck.loop.on) resize(action)
      else engine.loopControl(d, action)
    })
  }
  sync()
  return {
    sync,
    loaded(ready) {
      group.disabled = !ready
      find("loops").disabled = !ready
      sync()
    },
    paint(positionMs) {
      const {on, startMs, endMs} = deck.loop
      if (!on || endMs <= startMs) return
      const phase = Math.max(0, Math.min(1, (positionMs - startMs) / (endMs - startMs)))
      toggle.style.setProperty("--loop-phase", phase.toFixed(3))
    },
    destroy: () => aborts.abort(),
  }
}
