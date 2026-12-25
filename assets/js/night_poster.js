// Keep a set together. Nine records read better as five and four than eight and one.
export function posterPages(tracks) {
  const groups = []
  let certain = true
  for (const track of tracks) {
    if (!groups.length || track.block) groups.push({name: track.block, tracks: []})
    groups.at(-1).tracks.push({track, certain})
    if (!(track.ms > 0)) certain = false
  }
  const pages = []
  for (const group of groups) {
    const count = Math.ceil(group.tracks.length / 8)
    for (let i = 0; i < count; i++) {
      const edge = k => Math.ceil(k * group.tracks.length / count)
      const rows = group.tracks.slice(edge(i), edge(i + 1))
      pages.push({name: group.name, tracks: rows.map(r => r.track), timed: rows.map(r => r.certain)})
    }
  }
  return pages
}

// This is the scheduled minute, never a claim about an actual performance.
// A wall clock alone cannot tell two days apart.
export function recordAt(pages, start, time) {
  if (!/^([01]\d|2[0-3]):[0-5]\d$/.test(time)) return undefined
  const [h, m] = time.split(":").map(Number)
  const at = (h * 3600 + m * 60 - start + 86400) % 86400
  const last = pages.at(-1)?.tracks.at(-1)
  if (!last || last.at + last.dur > at + 86400) return undefined
  // Give the minute printed beside the title precedence over a preceding
  // record that ends a few seconds into that same minute.
  let active
  for (const page of pages) {
    for (const [i, t] of page.tracks.entries()) {
      if (!page.timed[i] || !(t.ms > 0)) return active
      if (Math.floor(t.at / 60) === at / 60) return t
      if (t.at <= at && at < t.at + t.dur) active = t
    }
  }
  return active
}

export function mountPoster(book, {pages, draw, save, compact, start}) {
  const get = key => book.querySelector("[data-poster=" + key + "]")
  let page, format, canvas
  const show = (index, chosen) => {
    page = index
    const sheet = pages[page]
    const status = [sheet.name, `${page + 1} de ${pages.length}`].filter(Boolean).join(" · ")
    canvas = draw(format, sheet, status, chosen)
    canvas.setAttribute("aria-label", sheet.tracks.map(t => [t.title, t.artist].filter(Boolean).join(" · ")).join(", "))
    canvas.setAttribute("role", "img")
    get("art").replaceChildren(canvas)
    get("status").textContent = status
    get("back").disabled = !page
    get("next").disabled = page === pages.length - 1
    get("note").textContent = chosen ? [chosen.title, chosen.artist].filter(Boolean).join(" · ") : ""
  }
  const move = n => {
    if (!pages[page + n]) return
    get("when").value = ""
    show(page + n)
    if (document.activeElement === document.body || document.activeElement?.disabled)
      get(n > 0 ? "back" : "next").focus()
  }
  get("next").onclick = () => move(1)
  get("back").onclick = () => move(-1)
  get("close").onclick = () => book.close()
  get("save").onclick = () => {
    const current = canvas
    save(current, format, page + 1, ok => {
      if (current === canvas) get("note").textContent = ok ? `Download da página ${page + 1} iniciado.` : "Não foi possível gerar a imagem."
    })
  }
  get("all").onclick = () => compact(format)
  get("when").onchange = event => {
    const chosen = recordAt(pages, start(), event.target.value)
    const index = pages.findIndex(sheet => sheet.tracks.includes(chosen))
    if (index >= 0) show(index, chosen)
    else {
      show(page)
      if (event.target.value) get("note").textContent = "Sem faixa prevista nesse horário."
    }
  }
  book.onkeydown = event => {
    if (event.target === get("when") || event.altKey || event.ctrlKey || event.metaKey) return
    if (event.key !== "ArrowRight" && event.key !== "ArrowLeft") return
    event.preventDefault()
    move(event.key === "ArrowRight" ? 1 : -1)
  }
  return kind => {
    format = kind
    if (pages.length === 1 && !pages[0].name) return save(draw(format, pages[0], ""), format)
    get("when").value = ""
    show(0)
    book.showModal()
  }
}
