// A request waits for a deliberate gesture. Never preload into the booth,
// steal focus, or offer the library player while the booth owns the sound.
import {controlKeepsKey} from "./dj/booth_keyboard.js"
import {pageContext} from "./find.js"
import {boothSounding} from "./keep_playing.js"
import {mountTrackWave} from "./track_wave.js"

export function arrivalKey(event, visible, blocked) {
  if (!visible || blocked || event.defaultPrevented || event.repeat || event.isComposing ||
      event.ctrlKey || event.metaKey || event.altKey || event.shiftKey || controlKeepsKey(event.target, event.key)) return null
  return {c: "next", l: "set", f: "listen"}[event.key.toLowerCase()] || null
}

const byId = id => document.getElementById(id)
const trip = () => byId("dj-trip")?.open
const visible = node => Boolean(node?.getClientRects().length)
const booth = () => byId("dj-booth")
const keyForRecovery = "beatgrid:arrival-since"

const receiptKey = "beatgrid:arrival-receipt"
const openKey = "beatgrid:arrival-open"

// Only an acknowledged edit can bring Undo back. Never replay a command.
function readReceipt(since) {
  try {
    const saved = JSON.parse(sessionStorage.getItem(receiptKey))
    if (saved?.since === since && saved?.done?.undo?.set === byId("dj-console")?.dataset.setId &&
        saved?.done?.undo && Array.isArray(saved.done.undo.order) && Array.isArray(saved.done.undo.before) &&
        Date.now() - since < 120000) return saved
  } catch {}
  return null
}

function message(text, tag = "p") {
  const el = document.createElement(tag)
  el.textContent = text
  return el
}

function action(name, label) {
  const button = message(label, "button")
  button.type = "button"
  button.dataset.action = name
  return button
}

export default {
  mounted() {
    this.life = new AbortController()
    const on = (target, type, fn) => target.addEventListener(type, fn, {signal: this.life.signal})
    on(window, "phx:page-loading-stop", () => this.context())
    on(this.el, "click", e => {
      const button = e.target.closest("button[data-action]")
      if (button) this.act(button.dataset.action)
    })
    on(window, "keydown", event => {
      const card = this.el.querySelector(".arrival-card")
      const blocked = document.querySelector('dialog[open]:not(#dj-trip), [role="dialog"][aria-modal=true]:not([hidden]):not(#dj-trip)')
      const key = arrivalKey(event, visible(card) || (trip() && !!card), visible(blocked))
      if (!key || (trip() && key !== "next")) return
      const name = key === "listen" ? (booth() ? "pfl" : "preview") : key
      const button = card.querySelector('[data-action="' + name + '"]')
      if (!button && name === "next" && this.waiting && trip()) {
        event.preventDefault()
        this.tripMessage("“" + this.el.dataset.title + "” não toca.")
        this.giveWay()
      }
      if (!visible(button) && !(trip() && name === "next" && button && !this.done && this.context().queue)) return
      event.preventDefault()
      this.act(name)
    })
    on(window, "pagehide", () => this.remember())
    this.updated()
    this.recover()
  },

  context() {
    const page = pageContext(document, location)
    const mode = page.queue ? "queue" : booth() ? "booth" : "library"
    this.el.dataset.mode = mode
    if (this.done && this.done.undo.set !== byId("dj-console")?.dataset.setId) this.reset()
    return page
  },

  updated() {
    this.context()
    const {waiting, title} = this.el.dataset
    if (this.job !== this.el.dataset.job) {
      this.reset()
      this.job = this.el.dataset.job
      if (this.job) this.tripMessage("Chegou “" + title + "”." + (this.playable() ? " C toca em seguida." : ""))
    } else if (waiting && waiting !== this.waiting && trip()) {
      // This screen shows no card, only its last message. While that names the card, or its
      // receipt runs, C still means it. Later, C has to mean the song announced now.
      if (this.done || this.pending || this.named(title)) {
        this.tripMessage("Chegou “" + waiting + "”. " +
          (this.playable() && !this.done && !this.pending ? "C ainda toca “" + title + "”." : "Espera depois de “" + title + "”."))
      } else this.pushEvent("newest", {job: this.job})
    }
    this.waiting = waiting
    if (this.job && this.restoring) {
      const {job, track, done} = this.restoring
      this.restoring = null
      if (this.job === job && this.el.dataset.track === track && byId("dj-console")?.dataset.setId === done.undo.set) {
        this.done = done
        this.confirm()
        this.expireLater()
      }
    }
    if (this.done) this.el.dataset.done = ""
    const canvas = byId("arrival-wave")
    if (this.canvas !== canvas) {
      this.wave?.destroy()
      this.canvas = canvas
      this.wave = canvas && mountTrackWave(canvas)
    }
    this.wave?.show(this.el.dataset.wave)
    clearInterval(this.clock)
    const time = this.el.querySelector("time")
    if (time) {
      const tick = () => {
        const seconds = Math.max(0, Math.floor((Date.now() - Number(time.dataset.startedAt)) / 1000))
        time.textContent = Math.floor(seconds / 60) + ":" + String(seconds % 60).padStart(2, "0")
      }
      tick()
      this.clock = setInterval(tick, 1000)
    }
  },

  remember() {
    // What the last drop took and the server has not given back yet still stands.
    if (this.recovering) return
    this.since ||= Date.now()
    const {job, jobs, track} = this.el.dataset
    // Every request nobody answered comes back. The answered one needs its receipt.
    const open = (jobs || "").split(" ").filter(id => id && !(this.done && id === job))
    try {
      sessionStorage.setItem(keyForRecovery, String(this.since))
      sessionStorage.setItem(openKey, open.join(" "))
      if (this.done && !this.pending) {
        sessionStorage.setItem(receiptKey, JSON.stringify({since: this.since, job, track, done: this.done}))
      } else sessionStorage.removeItem(receiptKey)
    } catch {}
  },

  recover() {
    let since = this.since, open = ""
    try {
      open = sessionStorage.getItem(openKey) || ""
      since ||= Number(sessionStorage.getItem(keyForRecovery))
    } catch {}
    if (!since) return
    const saved = readReceipt(since)
    if (!this.done && !this.pending) this.restoring = saved
    this.recovering = true
    this.pushEvent("recover", {since, jobs: [saved?.job, ...open.split(" ")].map(Number).filter(Boolean)}, () => {
      this.recovering = false
      this.since = null
      try { for (const key of [keyForRecovery, openKey, receiptKey]) sessionStorage.removeItem(key) } catch {}
    })
  },

  disconnected() {
    clearTimeout(this.expiry)
    this.remember()
  },

  reconnected() {
    this.recover()
    this.updated()
    if (this.done && !this.pending) {
      this.confirm()
      this.expireLater()
    }
  },

  expireLater() {
    clearTimeout(this.expiry)
    const {job} = this.el.dataset
    if (!this.liveSocket.isConnected()) return
    this.expiry = setTimeout(() => {
      if (this.el.dataset.job === job && this.liveSocket.isConnected()) this.pushEvent("dismiss", {job})
    }, 8000)
  },

  // Modo viagem hides the button that dismisses a card. One that C cannot answer
  // must not keep the request behind it out of reach.
  giveWay() {
    if (trip() && this.waiting && !this.done) this.expireLater()
  },

  playable() { return this.context().queue && this.el.dataset.wave },

  named(title) {
    const toast = byId("trip-toast")
    return toast?.dataset.show === "true" && toast.textContent.includes("“" + title + "”")
  },

  tripMessage(text) {
    if (!trip()) return
    const toast = byId("trip-toast")
    if (!toast) return
    toast.textContent = text
    toast.dataset.show = "true"
    clearTimeout(this.toast)
    this.toast = setTimeout(() => {
      if (toast.textContent === text) toast.dataset.show = "false"
    }, 4000)
  },

  act(name) {
    const {job, track} = this.el.dataset
    if (!job || this.pending) return
    if (!this.liveSocket.isConnected()) return this.report("Sem conexão. Tente quando ela voltar.")
    const page = this.context()
    if (name === "set") {
      document.dispatchEvent(new CustomEvent("beatgrid:pick-set", {detail: {track}}))
    } else if (name === "preview" && !booth()) {
      byId("player-audio")?.dispatchEvent(new CustomEvent("beatgrid:play", {detail: {src: "/audio/" + track, id: track, preview: true}}))
    } else if (name === "pfl" && this.done) {
      this.listen()
    } else if (page.queue && ((name === "next" && !this.done) || (name === "undo" && this.done))) {
      clearTimeout(this.expiry)
      this.pending = job
      const answer = result => {
        if (this.pending !== job || this.el.dataset.job !== job) return
        this.pending = null
        if (result.error) {
          this.report(result.error)
          return this.giveWay()
        }
        if (result.restored) {
          this.reset()
          return this.report("Ordem restaurada.")
        }
        this.done = result
        this.confirm()
        this.expireLater()
      }
      const detail = {track, at: "next", quiet: true, undo: this.done?.undo, answer}
      booth().dispatchEvent(new CustomEvent("beatgrid:queue", {detail}))
    }
  },

  report(text) {
    const panel = byId("arrival-confirmation")
    // A failed command leaves the last confirmed seat and its controls intact.
    const status = this.done && panel?.querySelector("p")
    if (status) {
      status.textContent = text
      this.expireLater()
    } else {
      panel?.replaceChildren(message(text))
    }
    this.tripMessage(text)
  },

  confirm() {
    this.watch?.disconnect()
    this.el.dataset.done = ""
    const panel = byId("arrival-confirmation")
    // With the floor empty the queue arms nothing: the song waits at its number.
    const {position} = this.done
    const text = boothSounding() ? "É a próxima. Nº " + position + " da fila." : "Entrou na fila, no nº " + position + ". Nada toca agora."
    this.tripMessage("“" + this.el.dataset.title + "”. " + text)
    const phones = action("pfl", "")
    panel.replaceChildren(message(text), action("undo", "Desfazer"), phones)
    const row = byId("dj-queue-track-" + this.done.id)
    if (!row) { phones.hidden = true; return }
    const update = () => {
      const deck = this.deck()
      phones.hidden = !deck
      if (deck) phones.textContent = "F  Fone no deck " + deck.toUpperCase()
    }
    this.watch = new MutationObserver(update)
    this.watch.observe(row, {childList: true, subtree: true, attributes: true, attributeFilter: ["data-loaded-deck", "aria-current"]})
    update()
  },

  deck() {
    const row = byId("dj-queue-track-" + this.done.id)
    if (!row || row.matches("[aria-current=step]")) return
    return row.querySelector("[data-loaded-deck]")?.dataset.loadedDeck
  },

  listen() {
    const deck = this.deck()
    const button = deck && byId("dj-pfl-" + deck)
    if (!button || button.disabled) return
    if (button.getAttribute("aria-pressed") !== "true") button.click()
    if (button.getAttribute("aria-pressed") === "true") {
      byId("arrival-confirmation").querySelector("p").textContent = "Fone ligado no deck " + deck.toUpperCase() + ". Segure CUE para ouvir."
    }
  },

  reset() {
    this.pending = this.done = null
    clearTimeout(this.expiry)
    this.watch?.disconnect()
    delete this.el.dataset.done
    this.el.querySelector("#arrival-confirmation")?.replaceChildren()
  },

  destroyed() {
    this.reset()
    clearInterval(this.clock)
    clearTimeout(this.toast)
    this.wave?.destroy()
    this.life.abort()
  },
}
