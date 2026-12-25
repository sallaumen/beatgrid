import {comparePlan, forgetNight, readNights} from "./night_log.js"

const clock = new Intl.DateTimeFormat("pt-BR", {hour: "2-digit", minute: "2-digit", second: "2-digit"})
const date = new Intl.DateTimeFormat("pt-BR", {day: "2-digit", month: "2-digit", year: "numeric"})
const label = night => [date.format(night.at), clock.format(night.at), night.name].join(" · ")

function orderLabel(row, i, hasQueue) {
  if (row.again) return "Voltou"
  if (!hasQueue) return ""
  if (!row.position) return "Fora da fila"
  return row.position === i + 1 ? row.position + "ª" : row.position + "ª → " + (i + 1) + "ª"
}

function line(tag, text) {
  const node = document.createElement(tag)
  node.textContent = text
  return node
}

function entry(at, title, subtitle, order) {
  const row = document.createElement("li")
  if (at != null) row.append(line("time", clock.format(at)))
  const name = line("b", title)
  if (subtitle) name.append(line("small", subtitle))
  row.append(name)
  if (order) row.append(line("span", order))
  return row
}

export function mountAfterParty(el, signal) {
  const $ = name => el.querySelector("#night-after" + (name ? "-" + name : ""))
  const dialog = $(), picker = $("select"), note = $("note")
  let nights, current, summary

  const columns = dialog.querySelector(".after-columns")
  const panes = [columns, ...columns.querySelectorAll("section")]
  function overflow(event) {
    if (!dialog.open) return
    const hint = $("hint")
    if (!event || event.type !== "scroll") hint.hidden = true
    const scrolling = panes.filter(pane => pane.scrollHeight > pane.clientHeight + 1)
    hint.hidden = !scrolling.length
    const below = scrolling.some(pane => pane.scrollHeight - pane.clientHeight > pane.scrollTop + 1)
    const text = below ? "Role para ver o restante ↓" : "Role para voltar ↑"
    if (hint.textContent !== text) hint.textContent = text
  }

  function render() {
    current = nights[picker.selectedIndex]
    picker.hidden = $("report").hidden = !current
    $("empty").hidden = Boolean(current)
    note.textContent = ""
    if (!current) return

    const {rows, missing} = comparePlan(current)
    const count = rows.length === 1 ? "1 entrada na pista" : rows.length + " entradas na pista"
    const limit = current.partial ? "Registro parcial. Limite de 360 entradas ou passagens." : ""
    const order = current.plan ? "Fila inicial → pista" : "Sem fila para comparar"
    summary = [label(current), count + " · " + order]
    if (limit) summary.push(limit)
    // The native picker can truncate a long name on a phone.
    $("count").replaceChildren(line("b", current.name), count)
    $("order").textContent = order
    $("limit").textContent = limit
    const changes = rows.filter((row, i) => row.position !== i + 1).length
    const unseen = current.partial ? 0 : missing.length
    $("diff").hidden = !current.plan || changes + unseen === 0
    $("diff").setAttribute("aria-pressed", "false")
    $("jump").hidden = !unseen
    $("jump").textContent = unseen + " da fila sem registro ↓"
    $("plays").replaceChildren(...rows.map((row, i) => {
      const position = orderLabel(row, i, current.plan)
      summary.push([clock.format(row.at), row.title, row.artist, position].filter(Boolean).join(" · "))
      const item = entry(row.at, row.title, row.artist, position)
      if (row.position === i + 1) item.className = "same-order"
      return item
    }))
    $("missing").hidden = !missing.length || Boolean(current.partial)
    if (!$("missing").hidden) {
      summary.push("", "Na fila inicial, sem registro na pista")
      $("missing").querySelector("ol").replaceChildren(...missing.map(row => {
        summary.push([row.position + "ª", row.title, row.artist].filter(Boolean).join(" · "))
        return entry(null, row.title, row.artist, row.position + "ª")
      }))
    }
    for (const [id, title] of [["review", "Para rever"], ["repeat", "Para repetir"]]) {
      const scores = current.scores.filter(s => id === "review" ? s.points < 0 : s.points > 0)
      if (scores.length) summary.push("", title)
      $(id).replaceChildren(...scores.map(s => {
        summary.push([clock.format(s.at), s.where, s.reason].join(" · "))
        return entry(s.at, s.where, s.reason)
      }))
      if (!scores.length) $(id).append(line("li", id === "review" ? "Nenhuma passagem perdeu pontos." : "Nenhuma passagem ganhou pontos."))
    }
    for (const pane of panes) pane.scrollTop = 0
    overflow()
  }

  function load() {
    nights = readNights()
    picker.replaceChildren(...nights.map(n => line("option", label(n))))
    render()
  }

  $("open").addEventListener("click", () => {
    load()
    dialog.showModal()
    overflow()
  }, {signal})
  for (const pane of panes) pane.addEventListener("scroll", overflow, {signal})
  window.addEventListener("resize", overflow, {signal})
  $("jump").addEventListener("click", () => {
    $("missing").focus({preventScroll: true})
    $("missing").scrollIntoView({block: "start"})
  }, {signal})
  picker.addEventListener("change", render, {signal})
  $("diff").addEventListener("click", () => {
    const active = $("diff").getAttribute("aria-pressed") === "true"
    $("diff").setAttribute("aria-pressed", String(!active))
    overflow()
  }, {signal})
  $("copy").addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(summary.join("\n"))
      note.textContent = "Resumo copiado."
    } catch { note.textContent = "O navegador não deixou copiar." }
  }, {signal})
  $("forget").addEventListener("click", () => {
    if (!confirm("Apagar o registro de " + label(current) + " deste navegador? As músicas e o set ficam intactos.")) return
    if (!forgetNight(current.key)) {
      note.textContent = "O navegador não deixou apagar o registro."
      return
    }
    load()
    if (current) picker.focus()
    else dialog.querySelector("form button").focus()
  }, {signal})
}
