// One clock and one projection of the actual queue. This view never owns
// playback. A session can keep crossing the map even when LiveView is away.
import {fmt, paintText} from "./paint.js"
import {levelsOf, loudness, mountWaveReader} from "../wave_reader.js"
import {minutesPast, nightEnd, nextPosition, packLines, passageIn, suggestedDeadline, widthOf} from "./night_clock.js"

const two = n => String(n).padStart(2, "0")
const clock = ms => {
  const date = new Date(ms)
  return two(date.getHours()) + ":" + two(date.getMinutes())
}
const signed = value => (value > 0 ? "+" : "−") + Math.round(Math.abs(value))
const node = (tag, cls, text = "") => {
  const el = document.createElement(tag)
  el.className = cls
  el.textContent = text
  return el
}
const button = (name, label) => {
  const el = node("button", "", label)
  el.type = "button"
  el.dataset.do = name
  return el
}

function read(row) {
  const d = row.dataset
  return {
    id: d.trackId, title: d.title, artist: d.artist, number: Number(d.position), key: d.key,
    bpm: Number(d.bpm), ms: Number(d.ms), inMs: Number(d.inMs), restMs: Number(d.restMs),
    blocked: d.blocked === "true", rest: d.breather === "true", jump: Number(d.jump) || null,
    levels: d.levels, relation: d.relation,
  }
}

function waveform(canvas) {
  const levels = levelsOf(canvas)
  const w = canvas.clientWidth, h = canvas.clientHeight
  if (!levels?.length || !w || !h) return
  const ratio = devicePixelRatio || 1
  canvas.width = w * ratio
  canvas.height = h * ratio
  const pen = canvas.getContext("2d")
  pen.scale(ratio, ratio)
  pen.fillStyle = getComputedStyle(canvas).getPropertyValue("--primary")
  for (let x = 0; x < w; x += 3) {
    const bar = Math.max(1, loudness(levels, x * levels.length / w, (x + 3) * levels.length / w) * h)
    pen.fillRect(x, (h - bar) / 2, 2, bar)
  }
}

function measure(label) {
  const el = node("div", "night-measure")
  const name = node("span", "", label), value = node("strong", "")
  el.append(name, value)
  return {el, update(text, title = label) { paintText(name, title); paintText(value, text) }}
}

function tune(r) {
  const el = button("pick", "")
  el.className = "night-tune"
  el.dataset.key = r.id
  el.setAttribute("aria-label", r.number + ". " + r.title + (r.artist ? ", " + r.artist : ""))
  const name = node("span", "night-name")
  name.append(node("b", "", r.number + " "), document.createTextNode(r.title))
  const wave = node("canvas", "")
  wave.setAttribute("aria-hidden", "true")
  if (r.levels) wave.dataset.levels = r.levels
  const facts = r.blocked ? "arquivo ausente" : !r.ms ? "sem duração" :
    [r.bpm ? Math.round(r.bpm) : "—", r.key].filter(Boolean).join(" ")
  const meta = node("span", "night-data", facts)
  if (r.jump) meta.append(node("b", "", signed(r.jump)))
  if (!r.ms) el.dataset.estimate = ""
  if (r.blocked) el.dataset.blocked = ""
  if (r.rest) el.dataset.rest = ""
  if (r.jump) el.dataset.jump = ""
  const sound = node("span", "night-sound")
  sound.append(wave)
  el.append(name, sound, meta)
  return {el, wave}
}

const storage = id => "beatgrid:night-end:" + id
const keys = ["j", "k", "Enter", "Delete", "Backspace", "Escape"]
const offline = "Sem conexão. Tente quando voltar."

export function mountNight({booth, engine, session, push, connected, wide, openSources, showDesk}) {
  const doc = booth.ownerDocument
  const root = booth.querySelector("#dj-night")
  const queue = () => booth.querySelector("#dj-queue-list")
  const raw = () => [...(queue()?.querySelectorAll("li[data-dj-entry]") || [])]
  const life = new AbortController(), {signal} = life
  const strip = node("div", "night-readings"), score = node("div", "night-score")
  const [now, change, rest, risk, end, balance] = ["No ar", "Passagem em", "Respiro", "Risco", "Acaba às", "Combinado"].map(measure)
  const label = node("label", "night-deadline", "Combinado")
  const time = node("input", "")
  time.type = "time"
  time.dataset.empty = ""
  label.append(time)
  strip.append(now.el, change.el, rest.el, risk.el, end.el, label, balance.el)
  const lens = node("div", "night-lens")
  const who = node("div", "night-who"), title = node("strong", ""), detail = node("div", "")
  who.append(title, detail)
  const when = node("div", "night-when"), forecast = node("p", ""), entry = node("p", "")
  when.append(forecast, entry)
  const feedback = node("span", "night-feedback")
  feedback.setAttribute("role", "status")
  const next = button("next", "Tocar em seguida ↵"), remove = button("remove", "Tirar ⌫")
  const locate = button("locate", "Ver em Faixas"), undo = button("undo", "")
  lens.append(who, when, feedback, undo, next, remove, locate)
  const empty = node("p", "night-empty")
  rest.el.classList.add("night-rest")
  const guidance = node("span", "night-guide", "J K · escolher")
  lens.insertBefore(guidance, feedback)
  root.replaceChildren(strip, score, lens, empty)
  const reader = mountWaveReader(score, canvas => {
    for (const cell of cells.values()) {
      if (cell.wave.dataset.levels === canvas.dataset.levels) waveform(cell.wave)
    }
  })
  const cells = new Map()
  let records = [], lines = [], selected = null, set, previous, tick, pointer, leader, choice
  let active = false, busy = false, dirty = false, online, began, revision, timer

  function notice(text) {
    clearTimeout(timer)
    paintText(feedback, text)
    timer = setTimeout(() => paintText(feedback, ""), 4500)
  }

  function sync() {
    if (!active) return
    const list = queue(), id = list?.dataset.setId
    const data = raw().map(read)
    const signature = JSON.stringify([id, data])
    if (signature === revision) return
    revision = signature
    if (id !== set) {
      selected = previous = pointer = null
      set = id
      began = Date.now()
      try { time.value = localStorage.getItem(storage(set)) || "" } catch { time.value = "" }
      score.scrollTop = 0
    }
    const before = records.map(r => r.id)
    records = data
    const order = records.map(r => r.id)
    if (!order.includes(selected)) selected = null
    if (previous && previous.order !== order.join()) previous = null
    const old = new Map()
    if (before.length && before.join() !== order.join() && !matchMedia("(prefers-reduced-motion: reduce)").matches) {
      for (const [key, cell] of cells) old.set(key, cell.el.getBoundingClientRect())
    }
    for (const cell of cells.values()) reader.forget(cell.wave)
    cells.clear()
    for (const r of records) cells.set(r.id, tune(r))
    cells.get(selected)?.el.setAttribute("data-selected", "")
    empty.hidden = !!records.length
    empty.textContent = !set ? "Escolha um set ou grupo para ver a noite." : wide.matches ? "Fila vazia. Abra Faixas e use + para pôr músicas." :
      "Fila vazia. Volte à cabine e use + na Biblioteca."
    strip.hidden = score.hidden = lens.hidden = !records.length
    layout()
    if (old.size) {
      for (const [key, cell] of cells) {
        const from = old.get(key)
        if (!from) continue
        const to = cell.el.getBoundingClientRect()
        const x = from.left - to.left, y = from.top - to.top
        if (x || y) cell.el.animate([{transform: "translate(" + x + "px," + y + "px)"}, {transform: "none"}],
          {duration: 200, easing: "cubic-bezier(.2,.8,.2,1)"})
      }
    }
  }

  function layout() {
    if (!active || !records.length || !score.clientWidth) return
    const width = score.clientWidth - 62
    // A phone reads the night as a list, one song a row; its width no longer means time.
    const {lines: groups, pxPerMs} = wide.matches ? packLines(records, width, score.clientHeight) :
      {lines: records.map(r => [r]), pxPerMs: Infinity}
    const focused = doc.activeElement.closest?.(".night-tune")?.dataset.key
    lines = groups.map(group => {
      const el = node("div", "night-line")
      const hour = node("time", "")
      el.append(hour)
      for (const r of group) {
        const cell = cells.get(r.id)
        cell.el.style.width = Math.min(width, widthOf(r, pxPerMs)) + "px"
        el.append(cell.el)
      }
      return {el, hour, group}
    })
    score.replaceChildren(...lines.map(line => line.el))
    dirty = true
    paint()
    if (focused) cells.get(focused)?.el.focus({preventScroll: true})
    const first = Math.max(0, records.findIndex(r => r.id === pointer))
    for (const r of records.slice(first).concat(records.slice(0, first))) {
      const wave = cells.get(r.id).wave
      if (r.levels && !r.blocked) {
        if (levelsOf(wave)) waveform(wave)
        else reader.watch(wave)
      }
    }
  }

  function paint() {
    if (!active || !records.length) return
    const snap = engine.snapshot(), deck = engine.sessionDeck()
    const id = snap.breather?.fromTrackId || (deck && snap[deck].trackId)
    const live = records.findIndex(r => r.id === id)
    const outside = !!id && live < 0
    const future = records.findIndex(r => !session.played.has(r.id))
    const at = live >= 0 ? live : future < 0 ? records.length : future
    const track = records[at]
    const elapsed = live < 0 ? 0 : snap.breather ? track.ms : Math.max(0, snap[deck].posMs - track.inMs)
    const t = Date.now()
    const plan = nightEnd(t, records, at, elapsed)
    const {starts, endMs, nextRest, nextRisk} = plan
    const after = session.next?.track?.id
    const nextRecord = records.find(r => r.id === after) || records.slice(live < 0 ? at : at + 1).find(r => !r.blocked)
    const on = live >= 0
    now.update(outside ? "Fora da fila" : track?.title || "Fim do set",
      (on ? "No ar" : "A seguir") + (track ? " · " + track.number + " de " + records.length : ""))
    const fire = on && deck && !snap.breather && snap.auto && engine.firePointMs()
    const left = on && (fire ? fire - snap[deck].posMs : track.ms - elapsed)
    change.update(...(on && deck ? passageIn(engine.decks[deck], left) : [on ? fmt(left) : "—"]))
    rest.update(nextRest < 0 ? "—" : fmt(starts[nextRest] - records[nextRest].restMs - t),
      nextRest < 0 ? "Respiro" : "Respiro após a " + nextRest)
    const warning = records[nextRisk]
    risk.update(warning ? warning.blocked ? "sem arquivo" : signed(warning.jump) + " BPM" : "nenhum",
      warning ? warning.blocked ? "A " + warning.number + " não toca" : "Risco na " + warning.number + " em " + fmt(starts[nextRisk] - t) : "Risco")
    risk.el.toggleAttribute("data-warning", !!warning)
    const repeat = booth.querySelector('#dj-set-loop[aria-pressed=true]')
    time.toggleAttribute("data-empty", !time.value)
    const limit = !repeat && suggestedDeadline(session.starts.values().next().value ?? began, time.value)
    end.update(clock(endMs), (repeat ? "Recomeça " : "Acaba ") + (plan.approximate ? "perto de" : "às"))
    balance.el.hidden = !limit || !!repeat
    const delta = minutesPast(endMs, limit)
    balance.update(delta ? Math.abs(delta) + " min" : "na hora", delta > 0 ? "Passa" : delta < 0 ? "Sobram" : "Fecha")
    balance.el.toggleAttribute("data-warning", delta > 0)
    if (dirty || pointer !== id || leader !== nextRecord?.id) {
      const moved = pointer !== id
      pointer = id
      leader = nextRecord?.id
      for (const line of lines) {
        line.el.toggleAttribute("data-past", line.group.at(-1).number <= at)
        line.el.toggleAttribute("data-current", line.group.some(r => r.id === id))
      }
      for (const r of records) {
        const {el, wave} = cells.get(r.id)
        el.dataset.state = r.id === id ? "air" : r.id === leader ? "next" : session.played.has(r.id) ? "played" : "waiting"
        if (levelsOf(wave)) waveform(wave)
      }
      if ((dirty || moved) && on && !selected) {
        const line = cells.get(id).el.parentElement
        score.scrollTop = Math.max(0, line.offsetTop - line.offsetHeight)
      }
      dirty = false
    }
    if (on) cells.get(id).el.style.setProperty("--heard", Math.min(100, elapsed / (track.ms || 180000) * 100) + "%")
    for (const line of lines) {
      const r = line.group[0]
      paintText(line.hour, clock(session.starts.get(r.id) || starts[r.number - 1]))
    }
    for (const r of records) {
      const start = session.starts.get(r.id) || starts[r.number - 1], el = cells.get(r.id).el
      const beyond = !!limit && start >= limit
      if (el.hasAttribute("data-after") !== beyond) el.toggleAttribute("data-after", beyond)
      if (limit && start <= limit && limit < start + (r.ms || 180000)) {
        el.dataset.limit = time.value
        el.style.setProperty("--limit", (limit - start) / (r.ms || 180000) * 100 + "%")
      } else if (el.hasAttribute("data-limit")) delete el.dataset.limit
    }
    choice = records.find(r => r.id === selected) || nextRecord || track || records.at(-1)
    const current = score.querySelector("[data-inspected]")
    const inspected = cells.get(choice.id).el
    if (current !== inspected) {
      current?.removeAttribute("data-inspected")
      inspected.setAttribute("data-inspected", "")
    }
    inspect(choice, starts[choice.number - 1], t)
    if (!online && connected()) refresh()
    online = connected()
  }

  function inspect(r, start, t) {
    const whenPlayed = session.starts.get(r.id)
    paintText(title, r.number + "  " + r.title)
    paintText(detail, [r.artist, r.bpm && Math.round(r.bpm) + " BPM", r.key, r.ms && fmt(r.ms)].filter(Boolean).join(" · "))
    paintText(forecast, r.id === pointer ? "No ar" : whenPlayed ? "Tocou às " + clock(whenPlayed) :
      r.blocked ? "Não toca" : "Toca às " + clock(start) + " · daqui a " + Math.max(0, Math.round((start - t) / 60000)) + " min")
    const how = r.blocked ? "Arquivo ausente. A cabine pula esta." : r.rest ? "Entra depois de um respiro" :
      r.jump ? "Entra com " + signed(r.jump) + " BPM" : r.number === 1 ? "Abre a noite" : "Sem salto"
    const key = {neighbor: "tom vizinho", same: "mesmo tom", far: "fora do tom"}[r.relation]
    paintText(entry, key && !r.blocked ? how + " · " + key : how)
    entry.toggleAttribute("data-warning", !!r.jump || r.blocked)
    next.hidden = r.blocked || r.id === leader || r.id === pointer || !!whenPlayed
    remove.hidden = r.id === pointer
    undo.hidden = !previous || previous.id !== r.id || r.id === pointer
    if (!undo.hidden) paintText(undo, "Voltar para a " + previous.number)
  }

  function refresh() {
    if (active && connected()) push("night_read", {set_id: set}).catch(() => { online = false })
  }

  function pick(r) {
    if (!r) return
    cells.get(selected)?.el.removeAttribute("data-selected")
    selected = r.id
    const cell = cells.get(selected).el
    cell.setAttribute("data-selected", "")
    cell.focus({preventScroll: true})
    cell.scrollIntoView({block: "nearest", inline: "nearest"})
    paint()
  }

  async function act(name) {
    if (!choice || busy) return
    const r = choice
    if (name === "locate") {
      openSources()
      doc.getElementById("dj-queue-track-" + r.id)?.querySelector(".dj-source-identity a")?.focus()
      return
    }
    if (!connected()) return notice(offline)
    if ((name === "next" && next.hidden) || (name === "remove" && remove.hidden) || (name === "undo" && undo.hidden)) return
    const command = name === "remove" ? "queue_remove" : "night_move"
    const args = {set_id: set, track_id: r.id}
    if (command === "night_move") {
      const anchor = pointer || session.lastPlayedId
      const target = name === "undo" ? previous.number : nextPosition(records, r.id, anchor)
      if (!target) return
      Object.assign(args, {to: String(target), anchor, order: records.map(row => row.id)})
    }
    busy = true
    try {
      await push(command, args)
      if (!active || queue()?.dataset.setId !== args.set_id) return
      sync()
      const newRow = records.find(item => item.id === r.id)
      if (name === "remove" && !newRow) {
        notice("A " + r.number + " saiu da fila.")
        selected = null
        root.focus({preventScroll: true})
      } else if (newRow && newRow.number !== r.number) {
        if (name === "next") previous = {id: r.id, number: r.number, order: records.map(row => row.id).join()}
        notice("Era a " + r.number + ", agora é a " + newRow.number + ".")
        pick(newRow)
      } else notice("A fila mudou. Confira a ordem.")
    } catch { notice(offline) }
    finally { busy = false }
  }

  function key(event) {
    const {target, key} = event
    if (target.matches?.("input, select, textarea") || event.shiftKey) return false
    if (target !== doc.body && target !== root && !target.closest?.(".night-tune")) return false
    if (!keys.includes(key)) return false
    event.preventDefault()
    if (key === "Escape") {
      if (selected) {
        cells.get(selected)?.el.removeAttribute("data-selected")
        selected = null
        root.focus({preventScroll: true})
        paint()
      } else { showDesk(); booth.querySelector("#dj-mix-focus").focus() }
    } else if (records.length && (key === "j" || key === "k")) {
      const i = records.indexOf(choice) + (key === "j" ? 1 : -1)
      pick(records[Math.max(0, Math.min(records.length - 1, i))])
    } else if (!event.repeat && selected && (!target.dataset.key || target.dataset.key === selected)) act(key === "Enter" ? "next" : "remove")
    return true
  }

  score.addEventListener("focusin", e => {
    const id = e.target.dataset.key
    if (id && id !== selected) pick(records.find(r => r.id === id))
  }, {signal})
  root.addEventListener("click", e => {
    const button = e.target.closest("button")
    if (button?.dataset.do === "pick") pick(records.find(r => r.id === button.dataset.key))
    else if (button) act(button.dataset.do)
  }, {signal})
  time.addEventListener("change", () => {
    try { localStorage.setItem(storage(set), time.value) } catch {}
    paint()
  }, {signal})
  const resize = new ResizeObserver(layout)
  const updates = new MutationObserver(sync)
  function close() {
    if (!active) return
    active = false
    clearInterval(tick)
    updates.disconnect()
    resize.disconnect()
    for (const cell of cells.values()) reader.forget(cell.wave)
    if (connected()) push("night_read", {open: false}).catch(() => {})
  }
  return {
    open() {
      active = true
      revision = selected = null
      online = connected()
      root.focus({preventScroll: true})
      sync()
      updates.observe(booth.querySelector("#dj-workspace-dock"), {subtree: true, childList: true, attributes: true,
        attributeFilter: ["data-night-ready", "data-title", "data-ms", "data-bpm", "data-key", "data-blocked"]})
      resize.observe(score)
      refresh()
      tick = setInterval(paint, 1000)
    },
    key, close, refresh,
    destroy() { active = false; clearInterval(tick); clearTimeout(timer); updates.disconnect(); resize.disconnect(); life.abort(); reader.destroy() },
  }
}
