// The DJ can inspect an arrangement without moving either transport.
import {clock} from "./one_click_fx.js"
import {differences} from "./fx_score.js"
import {FX_NAMES} from "./fx_traits.js"

const seconds = new Intl.NumberFormat("pt-BR", {maximumFractionDigits: 1})
const stamp = ms => clock(ms) + "," + Math.floor(ms % 1000 / 100)
const names = kinds => kinds?.length ? kinds.map(k => FX_NAMES[k]).join(" + ") : "Seco"

export function mountScore(root, {make, on, compare, visible, focusProfile}) {
  if (!root || !compare) return
  let preferred = null, other, profiles, previous, spans = [], index = 0
  const header = make("div", {class: "fx-score-head"})
  const title = make("strong"), note = make("span"), output = make("output")
  const button = (label, text, click) => {
    const el = make("button", {type: "button", "aria-label": label, title: label}, text)
    on(el, "click", click)
    return el
  }
  const decks = ["a", "b"].map(d => button("Comparar no deck " + d.toUpperCase(), d.toUpperCase(), () => {
    preferred = d
    refresh()
  }))
  const back = button("Diferença anterior", "←", () => select(index - 1))
  const next = button("Próxima diferença", "→", () => select(index + 1))
  header.append(...decks, title, note, back, output, next)
  root.append(header)

  const rows = ["left", "right"].map(side => {
    const row = make("div", {class: "fx-score-row"})
    const label = make("strong")
    const track = button("Localizar diferença", "", event => {
      if (!event.detail) return select(index + 1)
      const rect = track.getBoundingClientRect()
      const at = (event.clientX - rect.left) / rect.width * previous.durationMs
      const distance = s => Math.max(0, s.at - at, at - s.until)
      select(spans.reduce((best, span, i) => distance(span) < distance(spans[best]) ? i : best, 0))
    })
    track.className = "fx-score-track"
    on(track, "keydown", event => {
      const pos = {ArrowLeft: index - 1, ArrowRight: index + 1, Home: 0, End: spans.length - 1}[event.key]
      if (!Number.isInteger(pos) || event.altKey || event.metaKey || event.ctrlKey) return
      event.preventDefault()
      select(pos)
    })
    const cursor = make("i"), effect = make("span"), total = make("span")
    row.append(label, track, effect, total)
    root.append(row)
    return {row, label, track, cursor, effect, total, side}
  })

  function select(i) {
    if (!spans.length) return
    index = (i + spans.length) % spans.length
    const span = spans[index]
    output.textContent = stamp(span.at) + " – " + stamp(span.until) + " · " + (index + 1) + "/" + spans.length
    const announcement = [output.textContent]
    for (const {side, cursor, label, effect} of rows) {
      cursor.style.left = span.at / previous.durationMs * 100 + "%"
      cursor.style.width = (span.until - span.at) / previous.durationMs * 100 + "%"
      effect.textContent = effect.title = names(span[side])
      announcement.push(label.textContent + " · " + effect.textContent)
    }
    output.setAttribute("aria-label", announcement.join(". "))
  }

  let frame = null
  function cancel() {
    if (frame !== null) root.ownerDocument.defaultView.cancelAnimationFrame(frame)
    frame = null
  }
  function refresh(advance = false) {
    if (!other || !visible()) return cancel()
    const view = compare(preferred, other, advance)
    if (view?.measuring && frame === null) {
      frame = root.ownerDocument.defaultView.requestAnimationFrame(() => {
        frame = null
        if (root.isConnected) refresh(true)
      })
    }
    if (!view?.measuring) cancel()
    // A handover can remove the focused difference without a pointer event.
    // Remember it before disabling controls sends keyboard focus to the page.
    const focused = root.ownerDocument.activeElement
    if (!view) {
      if (root.contains(focused)) focusProfile()
      root.hidden = true
      preferred = previous = null
      return
    }
    const {d, available, durationMs, scores, missingTempo} = view
    const sameLoad = previous?.d === d && previous.load === view.load
    view.pair = profiles.map(p => p.id).join()
    if (sameLoad && previous.pair === view.pair && previous.title === view.title && previous.scores === scores &&
        previous.measuring === view.measuring && previous.missingTempo === missingTempo && previous.available.join() === available.join()) return
    if (!available.includes(preferred)) preferred = null
    root.hidden = false
    decks.forEach((el, i) => {
      const id = i ? "b" : "a"
      el.disabled = !available.includes(id)
      el.setAttribute("aria-pressed", String(d === id))
    })
    title.textContent = title.title = view.title || "Deck " + d.toUpperCase()
    const partial = scores?.some(s => s.partial)
    note.textContent = partial ? "Simulação parcial · faixa inteira" : "Simulação · faixa inteira"
    note.title = "Mesmo sorteio desde o início, sem considerar pulos ou lances já usados." +
      (partial ? " Algumas camadas ainda não têm áudio analisado." : "")
    const anchor = sameLoad ? spans[index]?.at ?? previous.anchor : null
    view.anchor = anchor
    previous = view
    spans = scores ? differences(scores[0].moves, scores[1].moves) : []
    back.hidden = next.hidden = !spans.length
    rows.forEach(({row, label, track, cursor, effect, total}, i) => {
      row.hidden = !scores && !view.measuring
      row.dataset.style = profiles[i].id
      label.textContent = profiles[i].label
      track.disabled = !spans.length
      track.setAttribute("aria-label", "Localizar diferença em " + profiles[i].label)
      track.title = "Voz acima, banda abaixo. Clique para localizar a diferença mais próxima sem mover o disco."
      if (!scores) {
        track.replaceChildren()
        effect.textContent = effect.title = total.textContent = ""
        return
      }
      const {moves, coveredMs} = scores[i]
      total.textContent = moves.length + (moves.length === 1 ? " lance" : " lances") + " · " + seconds.format(coveredMs / 1000) + " s"
      total.title = "Tempo previsto com efeito. Inclui caudas, exclui a captura silenciosa e conta sobreposições uma vez."
      const blocks = moves.map(({layer, fromMs, tailMs}) => {
        const block = make("b", {"data-layer": layer})
        block.style.left = fromMs / durationMs * 100 + "%"
        block.style.width = (tailMs - fromMs) / durationMs * 100 + "%"
        return block
      })
      const ticks = []
      const stride = Math.max(1, Math.ceil(durationMs / 600000)) * 30000
      for (let t = stride; t < durationMs; t += stride) {
        const mark = make("span")
        mark.style.left = t / durationMs * 100 + "%"
        ticks.push(mark)
      }
      track.replaceChildren(...ticks, ...blocks, cursor)
      cursor.hidden = !spans.length
      effect.textContent = effect.title = moves.length ? "Igual" : "Seco"
    })
    if ((focused?.disabled || focused?.hidden) && root.contains(focused)) {
      decks[d === "a" ? 0 : 1].focus()
    }
    if (!spans.length) {
      output.removeAttribute("aria-label")
      output.textContent = scores ? (scores[0].moves.length ? "Mesmos efeitos e tempos" : "Sem lances previstos") :
        missingTempo ? "Sem BPM" : view.measuring ? "Medindo a faixa…" : "Carregando faixa…"
      return
    }
    const first = spans.findIndex(s => s.until > (anchor ?? view.at))
    select(Math.max(0, first))
  }

  return {
    refresh, cancel,
    show(settings, pair) {
      other = settings
      profiles = pair
      refresh()
    },
  }
}
