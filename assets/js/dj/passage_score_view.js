const readingStates = {good: "Em ordem", watch: "Atenção", poor: "Rever", unknown: "Sem leitura"}
const listeningMessage = "Medindo a passagem."

function nextPractice(result) {
  const cause = result.metrics.find(metric => metric.id === result.focus)
  if (!cause || cause.state === "good") return ""
  if (cause.id === "headroom" && cause.state !== "unknown") return "No próximo ensaio, abaixe os faders dos canais e confira o pico da troca."
  if (result.descriptive) return ""
  switch (cause.finding) {
    case "phase": return "No fone, alinhe a primeira batida da entrada com a batida da saída."
    case "tempo": return "No fone, aproxime os andamentos e repita o mesmo trecho."
    case "missing_pulse": return "Experimente uma mistura mais curta para ouvir onde a batida se perde."
    case "louder_entry":
    case "quieter_entry": return "Compare os níveis dos decks no fone antes de repetir a entrada."
    case "dip":
    case "swell": return "Experimente outra duração de mistura e escute o meio da passagem."
    case "gap":
    case "quiet_section": return "Experimente antecipar a entrada e escute o intervalo entre as faixas."
    case "silent_exit":
    case "silent_entry":
    case "silent_tail":
    case "silent_ends": return "Confira no fone se há sinal nos dois trechos escolhidos."
    default: return ""
  }
}

export function renderPassageDifferences(table, comparison) {
  table.hidden = !comparison
  if (!comparison) return
  const headers = table.tHead.rows[0].cells
  comparison.names.forEach((name, i) => { headers[i + 1].textContent = name })
  const template = table.querySelector("template").content.firstElementChild
  const rows = comparison.rows.map(({first, second}) => {
    const row = template.cloneNode(true)
    row.cells[0].textContent = first.label
    for (const [i, metric] of [first, second].entries()) {
      const cell = row.cells[i + 1]
      cell.querySelector("[data-value]").textContent = metric.value
      const state = cell.querySelector("[data-state]")
      state.dataset.state = metric.state
      state.textContent = readingStates[metric.state]
    }
    return row
  })
  table.tBodies[0].replaceChildren(...rows)
}

// Renders only transport events. Audio frames never update the live region.
export function mountPassageScore(root, glance) {
  const part = name => root.querySelector(`[data-score-${name}]`)
  const panel = part("panel"), total = part("total"), number = part("number")
  const scale = part("scale"), summary = part("summary"), metrics = part("metrics")
  const announce = part("announce"), template = part("template")
  const pair = part("pair"), referencePanel = part("reference")
  const ruler = part("ruler"), delta = part("delta"), practice = part("practice")
  let previous = null, disposed = false

  function reading(metric) {
    const row = template.content.firstElementChild.cloneNode(true)
    const state = row.querySelector("[data-reading-state]")
    row.querySelector("[data-reading-label]").textContent = metric.label
    row.querySelector("[data-reading-value]").textContent = metric.value
    state.dataset.state = metric.state
    state.textContent = readingStates[metric.state] ?? readingStates.unknown
    return row
  }

  function listening() {
    if (disposed) return
    previous = null
    panel.hidden = false
    total.hidden = metrics.hidden = ruler.hidden = delta.hidden = practice.hidden = true
    if (pair) pair.hidden = true
    if (referencePanel) referencePanel.hidden = true
    summary.textContent = listeningMessage
    if (announce.textContent !== listeningMessage) announce.textContent = listeningMessage
  }

  function show(result, {restored = false, announcement, reference, effect} = {}) {
    if (disposed || previous === result) return
    previous = result
    const scored = Number.isFinite(result.score)
    if (scored && !restored) {
      const digits = Array.from(String(result.score), digit => {
        const span = root.ownerDocument.createElement("span")
        span.dataset.scoreDigit = ""
        span.textContent = digit
        return span
      })
      number.replaceChildren(...digits)
    } else {
      number.textContent = scored ? String(result.score) : "Sem nota"
    }

    panel.hidden = false
    total.hidden = result.descriptive === true
    scale.hidden = !scored
    summary.textContent = result.summary
    metrics.replaceChildren(...result.metrics.map(reading))
    metrics.hidden = result.metrics.length === 0
    if (pair) {
      pair.textContent = reference?.pair ?? ""
      pair.hidden = !pair.textContent
    }
    const hearing = reference?.hearing
    const baseline = hearing ? hearing.score : reference?.previousScore
    const comparable = scored && Number.isFinite(baseline) && !reference.differentWindow
    ruler.hidden = !scored
    if (scored) part("mark").style.left = result.score + "%"
    const benchmark = part("benchmark")
    benchmark.hidden = delta.hidden = !comparable
    let difference = ""
    if (comparable) {
      benchmark.style.left = baseline + "%"
      const change = result.score - baseline
      const unit = Math.abs(change) === 1 ? " ponto" : " pontos"
      const source = hearing ? " do ensaio no fone" : " da tentativa anterior"
      difference = (change === 0 ? "Mesma nota" :
        Math.abs(change) + unit + (change > 0 ? " acima" : " abaixo")) + source + " (" + baseline + "/100)"
    }
    delta.textContent = difference
    const exercise = nextPractice(result)
    practice.textContent = exercise
    practice.hidden = !exercise
    const label = hearing ? "No fone · " + (hearing.score == null ? "sem nota" : hearing.score + "/100") : ""
    const differentExcerpt = hearing && reference.differentWindow ? label + " · trecho diferente" : null
    if (referencePanel) {
      referencePanel.open = false
      referencePanel.hidden = !hearing
      part("reference-label").textContent = differentExcerpt ?? label
      part("reference-metrics").replaceChildren(...(hearing?.metrics ?? []).map(reading))
    }
    const grade = scored ? `${result.score} de 100` : "Sem nota"
    part("readable").textContent = grade
    if (glance) {
      glance.hidden = false
      glance.dataset.compact = result.descriptive ? (effect ?? "Efeito") : scored ? result.score + "/100" : grade
      glance.textContent = result.descriptive ? (effect ?? "Efeito") + " · " + result.summary :
        "Última · " + (scored ? result.score + "/100" : grade)
      glance.title = [reference?.pair, result.summary].filter(Boolean).join(" · ")
    }
    announce.textContent = announcement ?? (restored ? "" : [part("title").textContent, reference?.pair, result.descriptive ? null : grade, difference, result.summary, differentExcerpt].filter(Boolean).join(". "))
  }

  function clear() {
    panel.hidden = true
    previous = null
    if (glance) glance.hidden = true
    if (announce.textContent) announce.textContent = ""
  }

  return {listening, show, clear, destroy() { clear(); disposed = true }}
}
