// "?" shows the booth's keys: each one drawn on the control it moves, and a bar with what no
// control can say. The booth keeps playing and every key keeps working while they show.

const LIST = [
  ["T", "dispara a próxima"], ["W", "adia 1 s"], ["X", "cancela"],
  ["N", "pula o próximo efeito"], [", .", "linha da letra, deck parado"],
  ["0", "zera o filtro em foco"], ["?", "fecha"],
]
// Drawn on their controls, so only a screen reader hears them from the list.
const DRAWN = [
  ["A", "Auto"], ["E S R P U G", "efeitos no deck no ar"], ["Shift", "o mesmo, no outro deck"],
  ["← →", "crossfader"], ["/", "busca faixas"],
]

// What each key moves right now. `onAir` is the deck the plain effect letters go to.
export function keyMarks(onAir) {
  const other = onAir === "a" ? "b" : "a"
  const throws = [onAir, other].flatMap(d => ["eco", "salao", "radio", "plateia", "subida", "pingpong"]
    .map((kind, n) => [`#dj-throw-${d}-${kind}`, (d === onAir ? "" : "⇧") + "ESRPUG"[n]]))
  return [
    ...throws, [".dj-passage-next", "T W X"], ['[data-dj-auto]', "A"],
    [`#dj-pauta-${onAir} .booth-pauta-head`, "N"], [`#dj-pauta-${other} .booth-pauta-head`, "⇧N"],
    ["#dj-xfader", "← →", "below"], ["#dj-source-focus", "/"],
  ]
}

export function mountBoothKeys(doc, onAir) {
  const layer = doc.getElementById("dj-keys")
  const toggle = doc.getElementById("dj-keys-toggle")
  if (!layer) return {toggle() {}, destroy() {}}
  const events = new AbortController()
  let timer = null

  const cap = (text, className) => Object.assign(doc.createElement("kbd"), {textContent: text, className})
  const marks = doc.createElement("div")
  const bar = doc.createElement("ul")
  bar.className = "dj-keys-bar"
  for (const [keys, label] of [...LIST, ...DRAWN]) {
    const item = doc.createElement("li")
    if (DRAWN.some(([drawn]) => drawn === keys)) item.className = "sr-only"
    item.append(...keys.split(" ").map(key => cap(key, "dj-keycap")), ` ${label}`)
    bar.append(item)
  }
  marks.setAttribute("aria-hidden", "true")
  layer.replaceChildren(marks, bar)

  function paint() {
    if (doc.querySelector("dialog[open]")) return show(false)
    const {innerWidth: width, innerHeight: height} = doc.defaultView
    marks.replaceChildren(...keyMarks(onAir()).flatMap(([selector, keys, below]) => {
      const el = doc.querySelector(selector)
      const box = el?.getBoundingClientRect()
      if (!box?.width || box.top < 0 || box.top > height - 8 || !el.checkVisibility?.({visibilityProperty: true})) return []
      const mark = cap(keys, "dj-keycap dj-keymark")
      // The crossfader's own ends are where its thumb rests.
      mark.style.left = (below ? box.x + box.width / 2 : Math.min(box.right, width - 4)) + "px"
      mark.style.top = (below ? box.bottom : Math.max(box.top, 8)) + "px"
      return [mark]
    }))
  }
  function show(open) {
    clearInterval(timer)
    layer.hidden = !open
    toggle?.setAttribute("aria-pressed", String(open))
    // Decks swap, pads change page and the window moves: follow them while the keys show.
    if (open) { timer = setInterval(paint, 250); paint() }
  }

  doc.getElementById("dj-booth").addEventListener("click", event => {
    if (event.target.closest("#dj-keys-toggle")) show(layer.hidden)
  }, {signal: events.signal})
  doc.addEventListener("keydown", event => {
    if (event.key !== "Escape" || layer.hidden) return
    event.preventDefault()
    event.stopPropagation()
    show(false)
  }, {signal: events.signal, capture: true})
  return {
    toggle: () => show(layer.hidden),
    destroy() { events.abort(); clearInterval(timer) },
  }
}
