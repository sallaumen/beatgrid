// The hardware controller. It has no trackpad, so its sampler pads pick a section and
// the browse knob and level knobs change meaning with it: rows of the Fila or of the
// Biblioteca, the FX knobs of one deck, or the transition buttons. This module owns that
// meaning, the row cursor and the outlines; what each control does to the sound belongs
// to the desk it is given.
import {libraryReady} from "./source_workspace.js"

const FX_DECK = {
  a: ["dj-filter-a", "dj-echofx-a", "dj-tom-a"],
  b: ["dj-filter-b", "dj-echofx-b", "dj-tom-b"],
}
// Sampler pads: 1 Biblioteca · 2 Fila · 3 Efeitos · 4 Transições.
const SECTIONS = [["lista", "biblioteca"], ["lista", "fila"], ["efeitos"], ["transicoes"]]
const LOOP_BEATS = [1, 2, 4, 8]

export function mountController({doc, win, engine, knobs, fireButtons, workspace, desk, push, railTab, log, notice}) {
  const byId = id => doc.getElementById(id)
  const events = new AbortController(), {signal} = events
  let focus = {section: "lista", index: 0, deck: "a"}
  let rail = railTab, requestedRail = null, cursor = null, pendingBrowse = null

  // ── the row cursor ──
  function rows() {
    const library = rail === "biblioteca"
    const list = byId(library ? "dj-lib-list" : "dj-queue-list")
    // The old rows can still be mounted while a new search is debouncing.
    if (!list || (library && list.dataset.query !== byId("dj-lib-query")?.value)) return []
    return Array.from(list.querySelectorAll("[data-dj-entry]"))
  }

  function outlineRows(list) {
    for (const row of list) row.style.outline = row.dataset.trackId === cursor ? "1px solid #ffb020" : ""
  }

  function clearCursor() {
    pendingBrowse = null
    cursor = null
    for (const row of doc.querySelectorAll("[data-dj-entry]")) row.style.outline = ""
  }

  function moveCursor(delta) {
    if (rail === "biblioteca" && !libraryReady(doc)) return clearCursor()
    const list = rows()
    if (!list.length) return
    const index = list.findIndex(row => row.dataset.trackId === cursor)
    const next = Math.min(Math.max(index + delta, 0), list.length - 1)
    const row = list[next]
    if (index === next && rail === "biblioteca") {
      const resume = () => {
        if (pendingBrowse !== resume) return
        pendingBrowse = null
        if (row.isConnected && row.dataset.trackId === cursor) moveCursor(delta)
      }
      if (row.parentElement.requestLibraryPage?.(delta > 0, resume)) {
        pendingBrowse = resume
        return
      }
    }
    pendingBrowse = null
    cursor = row.dataset.trackId
    outlineRows(list)
    row.scrollIntoView({block: "nearest"})
  }

  // A track found only by its lyrics loads parked on the verse its row shows;
  // one found by its title loads at the start, as the DJ asked for the song.
  function load(deck) {
    const library = rail === "biblioteca"
    if (library && !libraryReady(doc)) {
      return notice("Aguarde a biblioteca atualizar e escolha a faixa antes do LOAD.")
    }
    const row = rows().find(row => row.dataset.trackId === cursor)
    if (!row || pendingBrowse || (library && !row.getClientRects().length)) {
      return notice("Gire o browse para escolher uma faixa antes do LOAD.")
    }
    push("load_deck", {deck, track_id: row.dataset.trackId, at_ms: row.dataset.lyricMs})
  }

  function selectRail(tab) {
    if (tab !== rail) clearCursor()
    rail = tab
    requestedRail = tab
    push("rail_tab", {tab})
  }

  // ── the section in focus ──
  function ring() {
    if (focus.section === "efeitos") return FX_DECK[focus.deck].map(byId)
    return focus.section === "transicoes" ? fireButtons : []
  }

  // The knob inputs are invisible: the outline goes around the dial that wraps them.
  const outlined = el => el.closest("[data-knob]") || el

  function clearOutline() {
    for (const el of ring()) Object.assign(outlined(el).style, {outline: "", outlineOffset: ""})
  }

  function outline() {
    const list = ring(), whole = focus.section === "efeitos"
    list.forEach((el, i) => {
      const on = whole || i === focus.index
      Object.assign(outlined(el).style, {outline: on ? "2px solid #ffb020" : "", outlineOffset: on ? "2px" : ""})
    })
    const first = list[whole ? 0 : focus.index]
    if (first) outlined(first).scrollIntoView({block: "nearest"})
  }

  // On a short desktop the sources and tools sit in a collapsed shelf. Reveal it before
  // controller navigation, without taking the keyboard focus from the DJ.
  function reveal(section) {
    if (section !== "lista") workspace.showDesk()
    if (section === "efeitos") return
    const toggle = byId("dj-workspace-expand")
    if (!toggle?.getClientRects().length) return
    toggle.setAttribute("aria-expanded", "true")
    if (section === "transicoes") byId("dj-details-trans").open = true
  }

  function setSection([section, tab]) {
    reveal(section)
    clearOutline()
    knobs.letGo()
    if (section !== "lista") clearCursor()
    focus = {section, index: 0, deck: focus.deck}
    if (tab) selectRail(tab)
    if (section === "transicoes") byId("dj-details-trans").open = true
    outline()
    const how = section === "efeitos"
      ? `deck ${focus.deck.toUpperCase()} — browse troca A↔B, os knobs de level viram Filtro/Eco/Tom`
      : "browse navega, cue level ajusta"
    const label = {lista: tab === "biblioteca" ? "Biblioteca" : "Fila do set", efeitos: "Efeitos", transicoes: "Transições"}[section]
    log(`foco: ${label} — ${how}`)
  }

  function browse(delta) {
    if (delta === 0) return
    reveal(focus.section)
    if (focus.section === "lista") return moveCursor(delta)
    if (focus.section === "efeitos") {
      const deck = delta < 0 ? "a" : "b"
      if (deck === focus.deck) return
      clearOutline()
      knobs.letGo()
      focus.deck = deck
      outline()
      return log(`Efeitos → deck ${deck.toUpperCase()}`)
    }
    if (!fireButtons.length) return
    focus.index = Math.min(Math.max(focus.index + Math.sign(delta), 0), fireButtons.length - 1)
    outline()
  }

  // Pressing browse acts on the focus: swap Fila and Biblioteca, zero the FX, or fire.
  function press() {
    if (focus.section === "lista") {
      reveal("lista")
      return selectRail(rail === "fila" ? "biblioteca" : "fila")
    }
    if (focus.section === "transicoes") {
      const button = fireButtons[focus.index]
      if (button && !button.disabled) return button.click()
      return log("transição indisponível — nada no ar ou deck vazio")
    }
    for (const id of FX_DECK[focus.deck]) knobs.zero(id)
    log(`Efeitos do deck ${focus.deck.toUpperCase()} zerados`)
  }

  // Volume left the level knobs (the mix is on the crossfader): they are inert outside
  // Efeitos, where they become the focused deck's Filtro and Eco.
  function level(deck, value) {
    if (focus.section !== "efeitos") return
    const [filter, echo] = FX_DECK[focus.deck]
    turn(deck === "a" ? filter : echo, value)
  }

  function turn(id, value) {
    if (knobs.turn(id, value) === "away") notice("Leve o botão da controladora até a posição da tela para assumir.")
  }

  function cueLevel(value) {
    if (focus.section === "lista") engine.setCueLevel(value * 1.2)
    else if (focus.section === "transicoes") desk.length(1.5 + value * (20 - 1.5))
    else turn(FX_DECK[focus.deck][2], value)
  }

  const held = {
    cue: a => engine.cueButton(a.deck, a.pressed),
    jog_touch: a => engine.jogTouch(a.deck, a.pressed, a.inputTime),
  }
  const pressed = {
    play: a => engine.playPause(a.deck),
    sync: a => desk.sync(a.deck),
    pfl: a => engine.togglePfl(a.deck),
    hotcue: a => {
      const ms = byId(`dj-pad-${a.deck}-${a.index}`)?.dataset.ms
      if (ms) engine.cueTo(a.deck, Number(ms))
    },
    autoloop: a => engine.beatLoop(a.deck, LOOP_BEATS[a.index - 1]),
    focus: a => SECTIONS[a.index - 1] && setSection(SECTIONS[a.index - 1]),
    browse_press: press,
    load_a: () => load("a"),
    load_b: () => load("b"),
  }
  const turned = {
    pitch: a => desk.pitch(a.deck, a.value, 1 / 126),
    level: a => level(a.deck, a.value),
    crossfader: a => engine.setCrossfader(a.value, 1 / 127),
    master_gain: a => engine.setMasterLevel(a.value * 1.2),
    cue_gain: a => cueLevel(a.value),
    jog_turn: a => engine.jogTurn(a.deck, a.delta, a.inputTime),
    browse: a => browse(a.delta),
  }

  win.addEventListener("dj:midi", ({detail: action}) => {
    if (action.pressed) pressed[action.type]?.(action)
    const run = held[action.type] ?? turned[action.type]
    run?.(action)
  }, {signal})

  // The controller connected, maybe mid-session: its headphone LEDs follow the real state.
  win.addEventListener("dj:pfl-sync", () => {
    win.dispatchEvent(new CustomEvent("dj:pfl-led", {detail: engine.pflState()}))
  }, {signal})

  return {
    // LiveView patched the page: a rail the DJ just asked for wins over a late patch.
    patched(tab) {
      if (requestedRail === tab) requestedRail = null
      if (!requestedRail && tab !== rail) {
        rail = tab
        clearCursor()
      }
      const list = rows()
      if (!list.some(row => row.dataset.trackId === cursor)) cursor = null
      outlineRows(list)
    },
    destroy() { events.abort() }
  }
}
