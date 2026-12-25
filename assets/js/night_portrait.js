import {mountAfterParty} from "./night_after.js"
import {mountPoster, posterPages} from "./night_poster.js"
import {followOnAir} from "./dj/on_air.js"
import {mountHandoffs} from "./night_handoffs.js"
import {mountHall} from "./night_hall.js"

// The whole night of one set as a single landscape: every record's real waveform on one
// time scale, folded into lines that end on a respiro. The same drawing makes the poster.
const INK = '#eef0f5', INK2 = '#c4c7d0', MUTED = '#9498a6', FAINT = '#7d818c', BASE = '#0b0c10', GREEN = '#5ad1a0', CORAL = '#ff5d6c', GOLD = '#f5c518'
const SANS = '"Space Grotesk",system-ui,sans-serif', MONO = '"IBM Plex Mono",monospace'
// Below this line height the key and tempo over each disc would eat the relief.
const SHORT = 105
const clamp = (v, a, b) => Math.max(a, Math.min(b, v))
const esc = s => String(s ?? '').replace(/[&<>"]/g, c => `&#${c.charCodeAt(0)};`)
const pad2 = n => String(n).padStart(2, '0')
const mss = s => `${Math.floor(s / 60)}:${pad2(Math.floor(s % 60))}`

export const trackList = (night, clock) => [night.name, ...night.tracks.flatMap(t => [
  ...(t.block ? ['', t.block] : []), [clock(t.at), t.title, t.artist && `· ${t.artist}`].filter(Boolean).join(' ')])].join('\n')

// Move only unstarted work. The two readers keep their current requests.
export function prioritizeWaves(waiting, index) {
  const rank = t => Math.min(3, Math.abs(t.i - index))
  waiting.sort((a, b) => rank(a) - rank(b) || (rank(a) < 3 ? a.i - b.i : 0))
}

export function tipTop(rect, height, viewport) {
  const above = rect.top - height - 12
  const below = rect.bottom + 12
  if (above >= 8) return above
  return clamp(below, 8, Math.max(8, viewport - height - 8))
}

function mountPortrait(el) {
const $ = id => el.querySelector('#night-' + id)
const life = new AbortController()
const on = (target, event, fn) => target.addEventListener(event, fn, {signal: life.signal})
mountAfterParty(el, life.signal)
if (el.id === "night-empty") return {destroy: () => life.abort(), nowPlaying() {}}
const calm = matchMedia('(prefers-reduced-motion:reduce)')
// ---------- the night: real durations and silences, in seconds from the first beat ----------
const night = JSON.parse(el.dataset.night)
night.total = 0
night.tracks.forEach((t, i) => {
  // A record without a known length still needs a place on the line.
  Object.assign(t, {i, dur: Math.max(t.ms, 1000) / 1000, gap: t.breather ? night.gap : 0, at: night.total,
    color: night.folders[t.folder]?.[1] ?? MUTED, rms: null})
  night.total += t.dur + t.gap
})
// A group's sets follow one another, and each one opens a line of its own.
const sets = night.tracks.filter(t => t.block).length
night.tracks.forEach((t, i) => { t.turn = Boolean(night.tracks[i + 1]?.block) })
let loudest = .001
const tempos = night.tracks.map(t => t.bpm).filter(Boolean)
const slow = Math.min(...tempos), fast = Math.max(...tempos, slow + 20)
const summit = Math.max(...night.tracks.map(t => t.energy ?? 0), .001)
const level = (t, s) => t.rms ? t.rms[clamp(Math.floor(s / t.dur * t.rms.length), 0, t.rms.length - 1)] : 0
// The far range is the recording's own loudness, smoothed over ~8 s and scaled so its summit is the energy.
function smooth(t) {
  if (t.energy == null) return
  let a = t.rms
  const r = Math.max(3, Math.round(6 / t.dur * a.length))
  for (let pass = 0; pass < 3; pass++) {
    const sum = [0]; a.forEach(v => sum.push(sum.at(-1) + v))
    a = a.map((_, i) => (sum[Math.min(a.length, i + r + 1)] - sum[Math.max(0, i - r)]) / (2 * r + 1))
  }
  const top = Math.max(...a, .001)
  t.range = a.map(v => v / top)
}

let start = 22 * 3600
const clock = (s, sec) => { const v = (start + s) % 86400; return `${pad2(Math.floor(v / 3600))}:${pad2(Math.floor(v / 60) % 60)}${sec ? ':' + pad2(Math.floor(v % 60)) : ''}` }
const span = s => { const m = Math.round(s / 60); return m < 60 ? `${m} min` : `${Math.floor(m / 60)} h ${pad2(m % 60)} min` }

// ---------- the fold: one time scale, lines that end on a respiro whenever the set has one ----------
// A fixed poster has no scroll. When the sets outnumber its readable lines,
// keep each set together and share a line between neighbouring sets.
function wholeSets(count) {
  const rows = Array.from({length: count}, () => [])
  let block = -1
  for (const t of night.tracks) {
    if (t.block) block++
    rows[Math.floor(block * count / sets)].push(t)
  }
  return rows
}
function fold(n) {
  if (n <= sets) return wholeSets(n)
  const T = night.tracks, N = T.length, ideal = night.total / n
  const cost = Array.from({ length: n + 1 }, () => Array(N + 1).fill(Infinity)), from = cost.map(r => r.slice())
  cost[0][0] = 0
  const end = i => i === N ? night.total : T[i].at
  // Where the set of the line's last record begins: no line reaches back past it.
  const opens = [0]; T.forEach((t, i) => opens.push(t.block ? i : opens.at(-1)))
  for (let l = 1; l <= n; l++) for (let e = l; e <= N; e++) for (let b = Math.max(l - 1, opens[e]); b < e; b++) {
    if (cost[l - 1][b] === Infinity) continue
    const cut = e === N || T[e - 1].turn || T[e - 1].gap ? 0 : (ideal * .6) ** 2
    const c = cost[l - 1][b] + (end(e) - T[b].at - ideal) ** 2 + cut
    if (c < cost[l][e]) { cost[l][e] = c; from[l][e] = b }
  }
  const lines = []
  for (let l = n, e = N; l > 0; l--) { const b = from[l][e]; lines.unshift(T.slice(b, e)); e = b }
  return lines
}
function layout(W, H, { left, right, labels, pad = 0, aspect = .85, tall = 560, breath = 12 }) {
  const N = night.tracks.length
  const width = r => r.at(-1).at + r.at(-1).dur - r[0].at
  // Fold until a mean recording has the wanted proportion, preferring folds whose lines come out even.
  let n = 1, best = Infinity, rows = []
  const limit = labels ? N : Math.max(1, Math.floor(H / 40))
  if (labels && W < 560) {
    // Narrow screens keep one full title and clock per line.
    rows = night.tracks.map(t => [t])
    n = N
  } else for (let k = Math.min(limit, Math.max(1, sets)); k <= Math.min(limit, Math.max(16, sets), N); k++) {
    const f = fold(k), even = night.total / k / Math.max(...f.map(width))
    const off = Math.abs(Math.log((W - left - right) / (N / k) / Math.min(tall, H / k) / aspect)) + 4 * (1 - even)
    if (off < best) { best = off; n = k; rows = f }
  }
  // Only the interactive stage grows. Its backing canvases stay viewport-sized.
  if (labels) H = Math.max(H, n * (labels + pad + (W > 1800 ? 100 : 54)))
  const lineH = Math.min(tall, H / n), top = (H - lineH * n) / 2
  const body = lineH - labels - pad, sea = Math.round(body * .18), sky = Math.max(labels && lineH >= SHORT ? 28 : 13, Math.round(body * .2)), relief = body - sea - sky
  const spaceAfter = (t, r) => t.gap || (t.turn && t !== r.at(-1))
  const gaps = r => r.filter(t => spaceAfter(t, r)).length
  const most = Math.max(1, ...rows.map(gaps))
  breath = Math.min(breath, (W - left - right) / (2 * most))
  const k = Math.min(...rows.map(r => (W - left - right - gaps(r) * breath) / r.reduce((s, t) => s + t.dur, 0)))
  const out = { W, H, k, sea, relief, sky, labels, pad, lineH, left, breath, lines: [], recs: [] }
  rows.forEach((r, l) => {
    const y = Math.round(top + l * lineH), hz = y + sky + relief
    let x = left
    const line = { y, hz, recs: [] }
    for (const t of r) {
      const rec = { t, x, w: t.dur * k, line, gapW: spaceAfter(t, r) ? breath : 0 }
      x += rec.w + rec.gapW
      line.recs.push(rec); out.recs.push(rec)
    }
    line.end = x
    out.lines.push(line)
  })
  return out
}
const discY = (L, rec) => {
  const lo = L.sky - 4, hi = Math.min(lo, L.lineH > 280 ? 38 : 25)
  return rec.line.y + lo - (rec.t.bpm - slow) / (fast - slow) * Math.max(0, lo - hi)
}

// ---------- the drawing, shared by the screen and the poster ----------
function drawLand(c, L, { px = 1, step = 1, bar = 1, discText = true } = {}) {
  const hair = 1 / px, snap = v => Math.round(v * px) / px
  for (const line of L.lines) {
    // Horizon: edge to edge, open at every respiro.
    c.fillStyle = 'rgba(238,240,245,.38)'
    let x = 0
    for (const r of line.recs) if (r.gapW) { c.fillRect(x, line.hz, r.x + r.w - x, 1); x = r.x + r.w + r.gapW }
    c.fillRect(x, line.hz, L.W - x, 1)
  }
  for (const r of L.recs) {
    const { t, x, w, line } = r, hz = line.hz
    const at = (a, v) => a[clamp(Math.floor(v / w * a.length), 0, a.length - 1)]
    const h = v => at(t.range, v) * t.energy / summit * L.relief
    if (t.range && !t.gone) {
      // Far range: strata every 0.05 of energy, or 0.10 when the line is short.
      const unit = L.relief / summit, alt = unit * (unit * .05 >= 5 ? .05 : unit * .1 >= 4 ? .1 : .2)
      c.fillStyle = t.color; c.globalAlpha = .38
      for (let a = alt; alt > 0 && a < t.energy * unit; a += alt) for (let v = 0, open = -1; v <= w; v++) {
        const up = v < w - 1 && h(v) > a
        if (up && open < 0) open = v
        if (!up && open >= 0) { c.fillRect(x + open, snap(hz - a), v - open, hair); open = -1 }
      }
      c.globalAlpha = 1
    }
    const near = L.relief * .42, n = t.rms?.length
    if (n && !t.gone) for (let v = 0; v < w - 1; v += step) {
      const a = Math.floor(v / w * n), b = Math.max(a + 1, Math.floor((v + step) / w * n))
      let hi = 0, sum = 0
      for (let i = a; i < b && i < n; i++) { hi = Math.max(hi, t.rms[i]); sum += t.rms[i] }
      const peak = hi / loudest * near, mean = sum / (b - a) / loudest * near, X = snap(x + v)
      c.fillStyle = BASE; c.fillRect(X, hz - peak - 1, step, peak + 1)
      c.fillStyle = t.color
      c.globalAlpha = .5; c.fillRect(X, hz - peak, bar, peak - mean)
      c.globalAlpha = .92; c.fillRect(X, hz - mean, bar, mean)
      c.globalAlpha = .4; c.fillRect(X, hz + 1, bar, Math.min(L.sea, mean * .8))
    }
    c.globalAlpha = 1
    const ridge = (top, s) => { c.beginPath(); for (let v = 0; v <= w; v += s) c.lineTo(x + v, hz - top(v)); c.stroke() }
    c.lineJoin = 'round'
    if (t.gone) {
      c.strokeStyle = CORAL; c.lineWidth = 1.2; c.setLineDash([2, 3])
      if (n) ridge(v => at(t.rms, v) / loudest * near, 2)
      if (t.range) { c.setLineDash([5, 4]); ridge(h, 1) }
      c.setLineDash([])
    } else if (t.range) {
      c.strokeStyle = BASE; c.lineWidth = 3.5; ridge(h, 1)
      c.strokeStyle = t.color; c.lineWidth = 1.3; ridge(h, 1)
    }
  }
  // Water: the reflection is cut by bands that widen with depth.
  c.fillStyle = BASE
  for (const line of L.lines) for (let d = 3, g = 1; d < L.sea + 2; d += g + 2.4, g += .28) c.fillRect(L.left, line.hz + d, line.end - L.left, g)
  // The respiro: the horizon opens and one green stroke marks the silence.
  c.fillStyle = GREEN
  for (const r of L.recs) if (r.t.gap) c.fillRect(snap(r.x + r.w + r.gapW / 2 - .75), r.line.hz - L.relief * .3, L.lineH > 280 ? 2 : 1.5, L.relief * .3 + L.sea)
  drawSky(c, L, discText, snap)
}
function drawSky(c, L, discText, snap) {
  const R = clamp(L.lineH * .027, 3.6, 9.5), tag = L.lineH > 280 ? 11 : 9.5
  c.lineWidth = 1
  // Joins: a line from disc to disc; the respiro lets go of it.
  c.strokeStyle = 'rgba(238,240,245,.32)'
  for (const line of L.lines) line.recs.forEach((r, i) => {
    const nx = line.recs[i + 1]
    if (!nx || r.gapW || !r.t.bpm || !nx.t.bpm) return
    const ax = r.x + r.w / 2, ay = discY(L, r), bx = nx.x + nx.w / 2, by = discY(L, nx), d = Math.hypot(bx - ax, by - ay), g = (R + 4) / d
    c.beginPath(); c.moveTo(ax + (bx - ax) * g, ay + (by - ay) * g); c.lineTo(bx - (bx - ax) * g, by - (by - ay) * g); c.stroke()
  })
  for (const r of L.recs) {
    const { t } = r
    if (!t.bpm) continue
    const x = r.x + r.w / 2, y = discY(L, r), m = /^(\d+)([AB])$/.exec(t.camelot ?? '')
    c.beginPath(); c.arc(x, y, R, 0, 7)
    c.fillStyle = m?.[2] === 'B' ? INK2 : BASE; c.fill()
    c.strokeStyle = INK2; c.lineWidth = 1.2; c.stroke()
    if (m) {
      const a = m[1] / 12 * Math.PI * 2 - Math.PI / 2
      c.strokeStyle = m[2] === 'B' ? BASE : INK2; c.lineWidth = R > 6 ? 2 : 1.5
      c.beginPath(); c.moveTo(x, y); c.lineTo(x + Math.cos(a) * R, y + Math.sin(a) * R); c.stroke()
    }
    let label = 0
    if (discText && r.w > 62) {
      c.font = `500 ${tag}px ${MONO}`; c.textAlign = 'left'
      const key = t.camelot ?? '', bpm = String(Math.round(t.bpm)), kw = c.measureText(key + ' ').width
      label = kw + c.measureText(bpm).width
      const lx = snap(x - label / 2), ly = snap(y - R - 5)
      c.strokeStyle = BASE; c.lineWidth = 4; c.lineJoin = 'round'
      c.strokeText(key, lx, ly); c.strokeText(bpm, lx + kw, ly)
      c.fillStyle = INK2; c.fillText(key, lx, ly)
      c.fillStyle = FAINT; c.fillText(bpm, lx + kw, ly)
    }
    if (t.gold) star(c, x + (label ? label / 2 + tag * .9 : R + 7), label ? y - R - 5 - tag * .34 : y, tag * .52)
  }
}
function star(c, x, y, r) {
  c.fillStyle = GOLD; c.beginPath()
  for (let i = 0; i < 10; i++) { const a = i * Math.PI / 5 - Math.PI / 2, q = i % 2 ? r * .42 : r; c.lineTo(x + Math.cos(a) * q, y + Math.sin(a) * q) }
  c.fill()
}

// ---------- the screen ----------
const land = $('land'), live = $('live'), stage = $('stage'), recs = $('recs')
let L, px, c2, cL, buttons = []
function fit(canvas, height) {
  canvas.width = L.W * px
  canvas.height = height * px
  return canvas.getContext('2d')
}
function paintStage() {
  const y = stage.scrollTop, bottom = y + stage.clientHeight
  const lines = L.lines.filter(line => line.y < bottom && line.y + L.lineH > y)
  for (const c of [c2, cL]) c.setTransform(px, 0, 0, px, 0, -y * px)
  c2.clearRect(0, y, L.W, stage.clientHeight)
  drawLand(c2, {...L, lines, recs: lines.flatMap(line => line.recs)}, {px, discText: L.lineH >= SHORT})
  drawLive(true)
}
function render() {
  const W = stage.clientWidth, H = stage.clientHeight
  if (!W || !H) return
  const wide = W > 2200, big = H / W < .6 && H > 1000
  const labels = big ? 44 : 36, second = big ? 18 : 15
  const place = labels => layout(W, H, { left: (wide ? 112 : 76) + (sets ? 74 : 0), right: wide ? 88 : 52, labels, pad: big ? 14 : 6, breath: wide ? 32 : 14 })
  L = place(labels)
  // A name that does not fit under its record takes a second line where the lines are tall enough.
  const pen = land.getContext('2d')
  pen.font = `500 ${big ? 13 : 11}px ${SANS}`
  const wrap = W >= 560 && L.lineH >= SHORT + second && L.recs.some(r => pen.measureText(r.t.title).width > r.w - 7)
  if (wrap) L = place(labels + second)
  recs.dataset.wrap = wrap
  // shortcut: 9 MP ceiling keeps the backing store sane on a 2x ultrawide; raise it if the drawing looks soft there.
  px = Math.min(devicePixelRatio || 1, Math.sqrt(9e6 / (W * H)))
  if (px > .98 && px < 1) px = 1
  recs.style.height = L.H + 'px'
  stage.style.setProperty('--night-window', H + 'px')
  c2 = fit(land, H); cL = fit(live, H)
  stage.style.setProperty('--labels', L.labels + L.pad + 'px'); stage.style.setProperty('--pad', L.pad + 'px')
  stage.style.setProperty('--fs', big ? '13px' : '11px'); stage.style.setProperty('--fs2', big ? '11px' : '10px')
  L.recs.forEach((r, i) => Object.assign(buttons[i].style, { left: r.x + 'px', top: r.line.y + 'px', width: Math.max(r.w - 1, 8) + 'px', height: L.lineH - 2 + 'px' }))
  stage.querySelectorAll('.edge').forEach(e => e.remove())
  L.lines.forEach(line => edge(24, line.hz, clock(line.recs[0].t.at)))
  // Where each set of a group begins.
  L.recs.forEach(r => { if (r.t.block) edge(24, r.line.hz + 7, r.t.block, 'turn') })
  const last = L.lines.at(-1); edge(last.end + 10, last.hz, clock(night.total), 'end')
  paintStage()
}
function edge(x, y, text, cls = '') { const e = document.createElement('span'); e.className = `edge mono ${cls}`; e.textContent = text; e.style.left = x + 'px'; e.style.top = y + 'px'; e.title = text; stage.append(e) }

function build() {
  const n = night.tracks.length, gone = night.tracks.filter(t => t.gone), breaths = night.tracks.filter(t => t.gap).length
  $('name').textContent = night.name; $('name').title = night.name
  $('stats').innerHTML = [`${n} ${n === 1 ? 'gravação' : 'gravações'}`, span(night.total), breaths && `${breaths} ${breaths === 1 ? 'respiro' : 'respiros'}`].filter(Boolean).join(' · ') +
    (gone.length ? ` · <button type="button" id="night-gone">${gone.length} ${gone.length === 1 ? 'não toca' : 'não tocam'}</button>` : '')
  if (gone.length) $('gone').onclick = () => focusRec(gone[0].i)
  $('gapkey').textContent = `corte: respiro de ${String(night.gap).replace('.', ',')} s, fora de escala`
  $('folders').innerHTML = [...new Set(night.tracks.map(t => t.folder))].map(f => `<li><span class="dot" style="--c:${night.folders[f]?.[1] ?? MUTED}"></span>${esc(night.folders[f]?.[0] ?? 'Sem pasta')}</li>`).join('')
  recs.innerHTML = night.tracks.map(t => `<li><button type="button" class="rec${t.gone ? ' gone' : ''}" data-i="${t.i}" tabindex="${t.i ? -1 : 0}"><i></i><span><b>${esc(t.title)}</b><small></small></span></button></li>`).join('')
  buttons = [...recs.querySelectorAll('button')]
  relabel()
}
function relabel() {
  night.tracks.forEach((t, i) => {
    buttons[i].querySelector('small').innerHTML = `<em class="mono">${clock(t.at)}</em> ${t.gone ? '<em>não toca</em>' : esc(t.artist)}`
    buttons[i].setAttribute('aria-label', [`${i + 1}. ${t.title}, ${t.artist}`, clock(t.at), t.bpm && `${Math.round(t.bpm)} BPM`, t.camelot && `tom ${t.camelot}`, t.gold && 'Selo Ouro', t.gone && 'não toca'].filter(Boolean).join(', '))
  })
}

// ---------- playback: the app's own player, read where it is ----------
let now = null, playing = false, shown = '', drawnLine = null, current = null, frame = 0
const audio = () => document.getElementById('player-audio')
const indexAt = s => { let i = night.tracks.length - 1; while (i > 0 && night.tracks[i].at > s) i--; return i }
const xAt = s => { const r = L.recs[indexAt(s)]; return r.x + Math.min(s - r.t.at, r.t.dur) * L.k }
function playFrom(i, offset = 0) {
  const t = night.tracks[i]
  if (booth()) return follows()
  if (t.gone) return toast(`“${t.title}” não tem arquivo que toque. Conserte em Recuperação de arquivos.`, CORAL)
  audio()?.dispatchEvent(new CustomEvent('beatgrid:play', {detail: {src: '/audio/' + t.id, id: t.id, set_id: t.set, at_ms: Math.round(clamp(offset, 0, Math.max(0, t.dur - 1)) * 1000)}}))
}
function toggle() {
  if (booth()) return follows()
  if (current != null) return audio()?.dispatchEvent(new CustomEvent('beatgrid:toggle'))
  const first = night.tracks.find(t => !t.gone)
  first ? playFrom(first.i) : toast('Nenhuma gravação daqui toca. Conserte em Recuperação de arquivos.', CORAL)
}
// The booth, playing in another window of this browser, tells its needle twice a second.
let far = null
const booth = () => far && performance.now() - far.told < 3_000 ? far : null
const follows = () => toast('A cabine está tocando. Esta tela só acompanha.', MUTED)
// Where the record on is, in seconds, and whether it moves.
function needle() {
  const air = booth(), a = audio()
  if (air) return {at: air.rest == null ? air.at + (performance.now() - air.told) / 1000 : Infinity, on: true}
  return {at: a?.currentTime || 0, on: !!a && !a.paused}
}
const stopFollowing = followOnAir(message => {
  const had = booth()
  far = message && {...message, told: performance.now()}
  if (message) {
    // The same recording can sit in more than one set of a group: stay near where the night is.
    const seats = night.tracks.filter(t => t.id === message.track)
    current = seats.length ? seats.reduce((a, b) => Math.abs(b.i - (current ?? 0)) < Math.abs(a.i - (current ?? 0)) ? b : a).i : null
  }
  if (Boolean(had) !== Boolean(far)) {
    $('play').hidden = Boolean(far)
    $('reading').textContent = far ? 'Acompanhando a cabine' : ''
  }
  sync()
})
// A record asked for on the spot belongs to no night: the Telão still says its name.
const guests = new Map()
function guest({track, title, artist, ms}) {
  if (!title) return guests.get(track) || null
  if (!guests.has(track)) {
    const record = {id: track, title, artist, dur: Math.max(ms || 0, 1000) / 1000, color: INK2, rms: null}
    guests.set(track, record)
    fetch(`/audio/${track}/waveform`, {signal: life.signal})
      .then(async answer => { if (answer.ok) record.rms = Array.from(new Uint8Array(await answer.arrayBuffer()), v => v / 255) }, () => {})
  }
  return guests.get(track)
}
function paintHall() {
  const air = booth(), record = current != null ? night.tracks[current] : air ? guest(air) : null
  hall.paint({record, now, into: Math.min(needle().at, record?.dur ?? 0), rest: air?.rest ?? null})
}

// The server says which record is on; the media element says where and whether it moves.
function nowPlaying({track_id, set_id}) {
  if (booth()) return
  const i = night.tracks.findIndex(t => t.id === track_id && t.set === set_id)
  current = i < 0 ? null : i
  sync()
}
function sync() {
  const {at, on: moves} = needle(), on = moves && (current != null || Boolean(booth()))
  if (on !== playing) setPlaying(on)
  now = current == null ? null : night.tracks[current].at + Math.min(at, night.tracks[current].dur)
  if (L) drawLive(true)
  paintHall()
  cancelAnimationFrame(frame)
  if (playing) frame = requestAnimationFrame(tick)
}
function tick() {
  if (!playing) return
  // The booth closed without a word.
  if (far && !booth()) { far = null; $('play').hidden = false; $('reading').textContent = ''; current = null; return sync() }
  now = current == null ? null : night.tracks[current].at + Math.min(needle().at, night.tracks[current].dur)
  if (L) drawLive()
  paintHall()
  frame = requestAnimationFrame(tick)
}
function setPlaying(on) {
  playing = on
  $('play').innerHTML = on ? '<svg width="12" height="12" fill="currentColor" aria-hidden="true"><path d="M2 1h3v10H2zM7 1h3v10H7z"/></svg>Pausar' : '<svg width="12" height="12" fill="currentColor" aria-hidden="true"><path d="M2.5 1l8 5-8 5z"/></svg>Tocar'
}
function drawLive(all) {
  const c = cL, i = now == null ? -1 : indexAt(now), line = i < 0 ? null : L.recs[i].line
  if (all || line !== drawnLine) {
    c.clearRect(0, 0, L.W, L.H); drawnLine = line
    if (line) L.lines.slice(L.lines.indexOf(line) + 1).forEach(l => dim(c, l, 0))
  }
  readout(i)
  if (!line) return
  const t = night.tracks[i], x = xAt(now), into = now - t.at, height = L.sky + L.relief + L.sea
  c.clearRect(0, line.y - 1, L.W, L.lineH + 1)
  dim(c, line, x)
  const lv = into < t.dur ? level(t, into) / loudest : 0
  if (!calm.matches) ripples(c, line, x, t, into)
  c.fillStyle = INK
  c.fillRect(x - .75, line.y + 9, 1.5, height - 9)
  c.fillRect(x - 2.5, line.hz - lv * L.relief * .42, 5, lv * L.relief * .42)
  // The clock rides on the now line.
  c.font = `600 10px ${MONO}`
  const text = clock(now, true), tw = c.measureText(text).width + 12, tx = clamp(x - tw / 2, 2, L.W - tw - 2)
  c.fillStyle = '#6c5ce7'; c.beginPath(); c.roundRect(tx, line.y, tw, 17, 5); c.fill()
  c.fillStyle = '#fff'; c.textAlign = 'left'; c.fillText(text, tx + 6, line.y + 12)
}
const dim = (c, line, x) => { c.fillStyle = 'rgba(11,12,16,.6)'; c.fillRect(x, line.y, L.W - x, L.sky + L.relief + L.sea + 2) }
// Rings on the water: loudness just heard, travelling out from now at 60 px/s.
function ripples(c, line, x, t, into) {
  const reach = clamp(L.lineH * .6, 60, 260), g = c.createLinearGradient(x - reach, 0, x + reach, 0)
  g.addColorStop(0, 'rgba(238,240,245,0)'); g.addColorStop(.5, 'rgba(238,240,245,.6)'); g.addColorStop(1, 'rgba(238,240,245,0)')
  c.strokeStyle = g; c.lineWidth = 1
  const rows = clamp(Math.round(L.sea / 7), 2, 7)
  for (let r = 0; r < rows; r++) {
    const y = line.hz + 4 + r * (L.sea - 5) / rows, wide = reach * (1 - r / rows * .55)
    c.beginPath()
    for (let d = -wide; d <= wide; d += 3) {
      const past = into - Math.abs(d) / 60, a = past < 0 || past > t.dur ? 0 : level(t, past) / loudest
      c.lineTo(x + d, y + Math.sin(Math.abs(d) * .16 - now * 9.6 + r * .9) * a * L.sea * .09 * (1 - Math.abs(d) / wide))
    }
    c.stroke()
  }
}
let lit = -1
function readout(i = now == null ? -1 : indexAt(now)) {
  if (i !== lit) { buttons[lit]?.classList.remove('on'); buttons[i]?.classList.add('on'); lit = i }
  let html = ''
  if (i >= 0) {
    const t = night.tracks[i]
    html = `<b>${esc(t.title)}</b><span><span class="mono">${mss(now - t.at)} / ${mss(t.dur)}</span> · ${esc(t.artist)}</span>`
  }
  if (html !== shown) { $('now').innerHTML = html; shown = html }
}

// ---------- pointer and keyboard ----------
let cursor = 0
const tip = $('tip')
function showTip(i, s, x, y, keyboard) {
  const t = night.tracks[i], f = night.folders[t.folder], fact = (u, v) => `<span><u>${u}</u> <span class="mono">${v}</span></span>`
  buttons[i].style.setProperty('--at', s / t.dur * 100 + '%')
  tip.innerHTML = `<h2>${esc(t.title)}</h2><p>${esc(t.artist)}</p>
    <div class="facts"><span class="mono" style="color:var(--color-ink)">${clock(t.at + s, true)}</span><span class="mono">${mss(s)} / ${mss(t.dur)}</span><span><span class="dot" style="--c:${t.color}"></span>${esc(f?.[0] ?? 'Sem pasta')}</span></div>
    <div class="facts">${[t.camelot && fact('tom', t.camelot), t.bpm && fact('BPM', Math.round(t.bpm)), fact('energia', t.energy == null ? 'sem leitura' : t.energy.toFixed(2).replace('.', ',')), t.lufs != null && fact('LUFS', String(t.lufs).replace('-', '−')), t.gold && '<span style="color:var(--color-gold)">★ Selo Ouro</span>'].filter(Boolean).join('')}</div>
    <div class="act">${t.gone ? '<span class="bad">Este arquivo não toca. Conserte em Recuperação de arquivos.</span>' : keyboard ? '<kbd>enter</kbd> toca daqui · <kbd>shift</kbd> + <kbd>←</kbd> <kbd>→</kbd> anda 10 s' : 'Clique para tocar deste ponto'}</div>`
  const w = tip.offsetWidth, h = tip.offsetHeight
  tip.style.left = clamp(x + 16 + w > innerWidth - 8 ? x - w - 16 : x + 16, 8, innerWidth - w - 8) + 'px'
  const top = keyboard ? tipTop(buttons[i].getBoundingClientRect(), h, innerHeight) : clamp(y - h - 14, 8, innerHeight - h - 8)
  tip.style.top = top + 'px'
  tip.classList.add('show')
}
const hideTip = () => tip.classList.remove('show')
const offsetIn = (b, x) => { const r = b.getBoundingClientRect(), t = night.tracks[b.dataset.i]; return clamp((x - r.left) / r.width, 0, 1) * t.dur }
recs.addEventListener('pointermove', e => { const b = e.target.closest('.rec'); b ? showTip(+b.dataset.i, offsetIn(b, e.clientX), e.clientX, e.clientY) : hideTip() })
recs.addEventListener('pointerleave', hideTip)
recs.addEventListener('click', e => { const b = e.target.closest('.rec'); if (b) playFrom(+b.dataset.i, e.detail ? offsetIn(b, e.clientX) : cursor) })
recs.addEventListener('focusin', e => { if (!e.target.matches(':focus-visible')) return; cursor = 0; tipAtCursor(e.target) })
recs.addEventListener('focusout', hideTip)
function tipAtCursor(b) {
  const i = +b.dataset.i, r = b.getBoundingClientRect()
  showTip(i, cursor, r.left + cursor / night.tracks[i].dur * r.width, r.top + L.sky, true)
}
on(stage, 'scroll', () => {
  if (!L) return
  paintStage()
  const b = document.activeElement
  if (b?.matches('.rec:focus-visible') && tip.classList.contains('show')) {
    const r = b.getBoundingClientRect(), box = stage.getBoundingClientRect()
    if (r.bottom > box.top && r.top < box.bottom) return tipAtCursor(b)
  }
  hideTip()
})
function focusRec(i) {
  i = clamp(i, 0, buttons.length - 1)
  buttons.forEach((b, j) => { b.tabIndex = j === i ? 0 : -1 })
  cursor = 0
  prioritizeWaves(waiting, i)
  buttons[i].focus({focusVisible: true, preventScroll: true})
  buttons[i].scrollIntoView({block: 'nearest', inline: 'nearest'})
  tipAtCursor(buttons[i])
}
on(window, 'keydown', e => {
  if (e.defaultPrevented || e.metaKey || e.ctrlKey || e.altKey) return
  // The rail, the player and the buttons keep their own keys.
  if (e.target !== document.body && e.target.id !== 'workspace-content' && !e.target.closest('.rec')) return
  const here = document.activeElement.closest?.('.rec'), i = here ? +here.dataset.i : null
  if (e.key === ' ') { e.preventDefault(); return toggle() }
  if (e.key === 'Escape') return hideTip()
  const by = { ArrowLeft: -1, ArrowRight: 1 }[e.key], up = { ArrowUp: -1, ArrowDown: 1 }[e.key]
  if (by && e.shiftKey && here) { e.preventDefault(); cursor = clamp(cursor + by * 10, 0, night.tracks[i].dur - 1); return tipAtCursor(here) }
  let to = null
  if (i == null && (by || up)) to = now == null ? 0 : indexAt(now)
  else if (by) to = i + by
  else if (up) {
    const r = L.recs[i], line = L.lines[L.lines.indexOf(r.line) + up]; if (!line) return
    const mid = r.x + r.w / 2
    to = line.recs.reduce((a, b) => Math.abs(b.x + b.w / 2 - mid) < Math.abs(a.x + a.w / 2 - mid) ? b : a).t.i
  } else if (e.key === 'Home') to = 0
  else if (e.key === 'End') to = buttons.length - 1
  if (to != null) { e.preventDefault(); focusRec(to) }
})
$('play').onclick = toggle
$('start').oninput = e => { const [h, m] = e.target.value.split(':').map(Number); if (Number.isNaN(m) || m === undefined) return; start = h * 3600 + m * 60; relabel(); render() }
let toastTimer
function toast(text, color = GREEN) { const t = $('toast'); t.style.setProperty('--c', color); t.textContent = text; t.classList.add('show'); clearTimeout(toastTimer); toastTimer = setTimeout(() => t.classList.remove('show'), 4500) }

// ---------- the poster ----------
function clip(c, text, max) { if (c.measureText(text).width <= max) return text; let a = 0, b = text.length; while (a < b) { const m = (a + b + 1) >> 1; c.measureText(text.slice(0, m).trimEnd() + '…').width <= max ? a = m : b = m - 1 } return text.slice(0, a).trimEnd() + '…' }
// 4:5 for the feed, 9:16 for the stories. The tall one keeps what the phone draws over it, the
// top 14% and the bottom 13%, free of names. Nobody zooms a story, so its type is larger.
const FORMATS = {
  feed: {H: 1350, top: 0, foot: 0, list: 740, rows: [46, 25, 19.5], hour: 15},
  story: {H: 1920, top: 214, foot: 194, list: 900, rows: [58, 34, 26], hour: 19},
}
function poster(format = 'feed') {
  const {H, top: head, foot, list: room, rows, hour} = FORMATS[format]
  const W = 1080, M = 56, can = document.createElement('canvas'), c = can.getContext('2d')
  can.width = W; can.height = H; c.fillStyle = BASE; c.fillRect(0, 0, W, H); c.textBaseline = 'alphabetic'
  // Name: as large as two lines allow.
  let size = 64, words = night.name.split(' '), lines
  for (; size >= 30; size -= 2) {
    c.font = `600 ${size}px ${SANS}`; lines = ['']
    for (const w of words) { const s = (lines.at(-1) + ' ' + w).trim(); c.measureText(s).width <= W - 2 * M || !lines.at(-1) ? lines[lines.length - 1] = s : lines.push(w) }
    if (lines.length <= (size > 52 ? 1 : 2)) break
  }
  let y = head + M + size * .74; c.fillStyle = INK
  for (const l of lines.slice(0, 2)) { c.fillText(clip(c, l, W - 2 * M), M, y); y += size * 1.12 }
  y += 14 - size * .42
  const T = night.tracks, breaths = T.filter(t => t.gap).length
  c.font = `500 20px ${MONO}`; c.fillStyle = MUTED
  c.fillText([`${clock(0)} às ${clock(night.total)}`, `${T.length} ${T.length === 1 ? 'música' : 'músicas'}`, breaths && `${breaths} ${breaths === 1 ? 'respiro' : 'respiros'}`].filter(Boolean).join('  ·  '), M, y)
  // List: columns break on a respiro, rows keep the pause between blocks.
  const cols = T.length <= 14 ? 1 : T.length <= 64 ? 2 : 3, columns = [[]], REST = .42, HEAD = 1.35
  const high = t => 1 + (t.gap || t.turn ? REST : 0) + (t.block ? HEAD : 0)
  const units = T.reduce((s, t) => s + high(t), 0); let u = 0
  for (const t of T) { columns.at(-1).push(t); u += high(t); if (columns.length < cols && u >= units / cols * columns.length - 1.6 && (t.gap || u >= units / cols * columns.length + 1)) columns.push([]) }
  const tallest = Math.max(...columns.map(l => l.reduce((s, t, i) => s + high(t) - ((t.gap || t.turn) && i === l.length - 1 ? REST : 0), 0)))
  const row = Math.min(rows[cols - 1], room / tallest), listTop = H - foot - M - tallest * row + row * .3
  const top = y + 26, L = layout(W, listTop - top - 34, { left: M + 34, right: M - 20, labels: 0, pad: 8, breath: 10, tall: format === 'story' ? 620 : 460, aspect: .5 })
  c.save(); c.translate(0, top); drawLand(c, L, { discText: false })
  c.font = `500 ${hour}px ${MONO}`; c.textAlign = 'left'
  for (const line of L.lines) { c.fillStyle = INK2; c.fillText(clock(line.recs[0].t.at), 24, line.hz - 9) }
  c.restore()
  const gutter = cols === 3 ? 26 : 44, cw = (W - 2 * M - gutter * (cols - 1)) / cols, fs = row * (cols === 1 ? .56 : .66)
  columns.forEach((list, k) => {
    let x = M + k * (cw + gutter), yy = listTop + row * .7
    for (const t of list) {
      if (t.block) { c.font = `600 ${fs * .95}px ${SANS}`; c.fillStyle = INK2; c.fillText(clip(c, t.block, cw), x, yy); yy += row * HEAD }
      c.font = `500 ${fs * .84}px ${MONO}`; c.fillStyle = FAINT; const time = clock(t.at); c.fillText(time, x, yy)
      const tx = x + c.measureText('00:00 ').width + 4, room = cw - (tx - x)
      c.font = `600 ${fs}px ${SANS}`; c.fillStyle = INK
      const title = clip(c, t.title, room * (c.measureText(t.title).width > room * .72 ? .66 : 1)); c.fillText(title, tx, yy)
      const ax = tx + c.measureText(title).width + fs * .5
      c.font = `400 ${fs * .9}px ${SANS}`; c.fillStyle = MUTED
      if (x + cw - ax > fs * 3) c.fillText(clip(c, t.artist ?? '', x + cw - ax), ax, yy)
      yy += row * (1 + (t.gap || t.turn ? REST : 0))
    }
  })
  return can
}
// Typeset the record and performer on separate baselines. The landscape
// remains the whole night, with the current page picked out at full strength.
function sheet(format, page, status, chosen) {
  const {H, top, foot} = FORMATS[format]
  const W = 1080, M = 56
  const can = document.createElement('canvas'), c = can.getContext('2d')
  can.width = W
  can.height = H
  c.fillStyle = BASE
  c.fillRect(0, 0, W, H)
  function line(text, x, y, font, width = W - M - x) {
    c.fillStyle = INK
    c.font = font
    c.fillText(clip(c, text, width), x, y)
  }
  line(night.name, M, top + 94, `600 56px ${SANS}`)
  const tracks = page.tracks
  const range = `${tracks[0].i + 1}–${tracks.at(-1).i + 1} de ${night.tracks.length} músicas`
  line(status || range, M, top + 150, `500 34px ${SANS}`)
  const bonus = chosen ? 54 : 0
  const step = Math.min(155, (H - foot - top - 480) / tracks.length)
  const rowTop = H - foot - M - step * tracks.length - bonus
  const land = layout(W, rowTop - top - 225, {left: M, right: M, labels: 0, pad: 6, breath: 10, tall: 420})
  c.save()
  c.translate(0, top + 180)
  drawLand(c, land, {discText: false})
  c.fillStyle = BASE
  c.globalAlpha = .7
  for (const r of land.recs) {
    if (r.t.i < tracks[0].i || r.t.i > tracks.at(-1).i)
      c.fillRect(r.x, r.line.y, r.w, land.lineH)
  }
  c.restore()
  let y = rowTop
  tracks.forEach((track, i) => {
    const marked = track === chosen
    c.fillStyle = INK
    c.globalAlpha = marked ? .1 : .2
    c.fillRect(M, y, W - 2 * M, marked ? step + bonus : 1)
    c.globalAlpha = 1
    const baseline = y + (marked ? 65 : 45)
    if (marked) {
      c.fillStyle = GOLD
      c.fillRect(M - 18, baseline - 33, 10, 32)
    }
    line(page.timed[i] ? clock(track.at) : '—', M, baseline, `600 ${marked ? 46 : 36}px ${MONO}`)
    const x = M + (marked ? 168 : 150)
    line(track.title, x, baseline, `600 ${marked ? 48 : 40}px ${SANS}`)
    line(track.artist || '', x, baseline + (marked ? 52 : 41), `400 ${marked ? 40 : 34}px ${SANS}`)
    y += step + (marked ? bonus : 0)
  })
  return can
}
function save(canvas, format, page, done) {
  canvas.toBlob(blob => {
    if (!blob) {
      done?.(false)
      return toast('Não foi possível gerar a imagem.', CORAL)
    }
    const a = document.createElement('a'), slug = night.name.normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '')
    a.href = URL.createObjectURL(blob)
    a.download = `${slug || 'set'}${format === 'story' ? '-story' : ''}${page ? '-' + pad2(page) : ''}.png`
    a.click()
    setTimeout(() => URL.revokeObjectURL(a.href), 10_000)
    done?.(true)
    toast(`Download de ${a.download} iniciado.`)
  })
}
const book = mountPoster($('book'), {
  pages: posterPages(night.tracks), draw: sheet, save, start: () => start,
  compact: format => save(poster(format), format),
})
$('save').onclick = () => book('feed')
$('story').onclick = () => book('story')
// The answer to "que música era aquela?", ready to paste in a message.
$('copy').onclick = () => navigator.clipboard.writeText(trackList(night, clock)).then(
  () => toast('Lista copiada.'), () => toast('O navegador não deixou copiar a lista.', CORAL))
$('full').onclick = () => document.fullscreenElement ? document.exitFullscreen() : el.requestFullscreen()
if (!el.requestFullscreen) $('full').hidden = true
if (sets > 1) mountHandoffs(el, night, () => start, focusRec, life.signal)
const hall = mountHall($('hall'), night, {signal: life.signal,
  opening: () => `${clock(0)} · ${night.tracks.length} ${night.tracks.length === 1 ? 'música' : 'músicas'}`})
$('hall-open').onclick = () => { paintHall(); hall.show(true) }

// ---------- the waves, two at a time so a playing set keeps the disk ----------
let waiting = night.tracks.filter(t => !t.gone), read = 0, redraw
const total = waiting.length
function progress() {
  const left = total - read
  $('save').disabled = $('story').disabled = left > 0
  $('reading').textContent = left > 0 ? `Lendo as ondas: ${read} de ${total}` : ''
}
async function pull() {
  for (let t; (t = waiting.shift());) {
    try {
      const answer = await fetch(`/audio/${t.id}/waveform?v=${t.version}`, {signal: life.signal})
      if (answer.ok) {
        t.rms = Array.from(new Uint8Array(await answer.arrayBuffer()), v => v / 255)
        loudest = Math.max(loudest, ...t.rms)
        smooth(t)
      }
    } catch (error) {
      if (life.signal.aborted) return
      // Leaving the page fails the read under way; the pause keeps the rest from starting and failing too.
      await new Promise(resolve => setTimeout(resolve, 500))
    }
    read++
    progress()
    // The landscape rises as it is read; the last wave draws at once.
    redraw ||= setTimeout(() => { redraw = null; render(); hall.redraw() }, read === total ? 0 : 250)
  }
}

for (const event of ['play', 'pause', 'seeked', 'emptied']) if (audio()) on(audio(), event, sync)
on(document, 'fullscreenchange', () => { $('full').title = $('full').ariaLabel = document.fullscreenElement ? 'Sair da tela cheia' : 'Tela cheia' })
build(); setPlaying(false); progress(); nowPlaying(night.playing)
let wait
const watch = new ResizeObserver(() => { clearTimeout(wait); wait = setTimeout(render, 80) })
document.fonts.ready.then(() => { if (life.signal.aborted) return; render(); watch.observe(stage); pull(); pull() })
return {nowPlaying, destroy() { hall.close(); stopFollowing(); life.abort(); watch.disconnect(); cancelAnimationFrame(frame); clearTimeout(wait); clearTimeout(redraw); clearTimeout(toastTimer) }}
}

export default {
  mounted() {
    this.portrait = mountPortrait(this.el)
    this.handleEvent("night:now", now => this.portrait.nowPlaying(now))
  },
  destroyed() { this.portrait.destroy() }
}
