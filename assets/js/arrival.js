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
const keptKey = "beatgrid:arrival-kept"
const offerMs = 8000

// Only an acknowledged edit can bring Undo back. Never replay a command.
function validReceipt({since, receipt}) {
  const undo = receipt?.done?.undo
  return undo && undo.set === byId("dj-console")?.dataset.setId && Array.isArray(undo.order) &&
    Array.isArray(undo.before) && Date.now() - since < 120000 ? receipt : null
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
        this.skipped = "“" + this.el.dataset.title + "” não toca. "
        this.swap("dismiss")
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
    const {jobs, waiting, title} = this.el.dataset
    const last = waiting && jobs?.split(" ").at(-1)
    if (this.job !== this.el.dataset.job) {
      this.reset()
      this.job = this.el.dataset.job
      if (this.job) this.tripMessage((this.skipped || "") + "Chegou “" + title + "”." + (this.playable() ? " C toca em seguida." : ""))
      this.skipped = null
    } else if (last && last !== this.last && trip()) {
      // This screen shows no card, only a passing message. Shortly after it offered the card,
      // or while its receipt runs, C still means it. Later, C has to mean the song announced now.
      if (this.done || this.pending || Date.now() - this.offered < offerMs) {
        this.tripMessage("Chegou “" + waiting + "”. " +
          (this.playable() && !this.done && !this.pending ? "C ainda toca “" + title + "”." : "Espera depois de “" + title + "”."))
      } else this.swap("newest")
    }
    this.waiting = waiting
    this.last = last
    this.heard = Date.now()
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
    const {job, jobs, track} = this.el.dataset, now = Date.now()
    this.kept = {
      since: this.kept?.since ?? now,
      // The line may be dead for a while before anyone notices. The last patch is what arrived.
      from: this.kept?.from ?? this.heard ?? now,
      // Every request nobody answered comes back. The answered one needs its receipt.
      jobs: (jobs || "").split(" ").filter(id => id && !(this.done && id === job)),
      receipt: this.done && !this.pending ? {job, track, done: this.done} : null,
    }
    try { sessionStorage.setItem(keptKey, JSON.stringify(this.kept)) } catch {}
  },

  recover() {
    try { this.kept ||= JSON.parse(sessionStorage.getItem(keptKey)) } catch {}
    if (!this.kept) return
    const receipt = validReceipt(this.kept)
    if (!this.done && !this.pending) this.restoring = receipt
    this.recovering = true
    const jobs = [receipt?.job, ...this.kept.jobs].filter(Boolean).map(Number)
    this.pushEvent("recover", {since: this.kept.from, jobs}, () => {
      this.recovering = false
      this.kept = null
      try { sessionStorage.removeItem(keptKey) } catch {}
    })
  },

  disconnected() {
    clearTimeout(this.expiry)
    this.swapping = false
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

  expireLater(ms = offerMs) {
    clearTimeout(this.expiry)
    const {job} = this.el.dataset
    if (!this.liveSocket.isConnected()) return
    this.expiry = setTimeout(() => {
      if (this.el.dataset.job === job && this.liveSocket.isConnected()) this.pushEvent("dismiss", {job})
    }, ms)
  },

  // Modo viagem hides the button that dismisses a card. One that C cannot answer
  // must not keep the request behind it out of reach.
  giveWay() {
    if (!trip() || !this.waiting || this.done) return
    // Asking again does not buy it more time.
    this.leaveAt ||= Date.now() + offerMs
    this.expireLater(Math.max(0, this.leaveAt - Date.now()))
  },

  // A C pressed while the songs change places, or too soon to have read the new name,
  // was meant for the other one.
  swap(event) {
    this.swapping = true
    this.pushEvent(event, {job: this.el.dataset.job}, () => setTimeout(() => { this.swapping = false }, 500))
  },

  playable() { return this.context().queue && this.el.dataset.wave },

  tripMessage(text) {
    if (!trip()) return
    const toast = byId("trip-toast")
    if (!toast) return
    toast.textContent = text
    toast.dataset.show = "true"
    if (text.includes("“" + this.el.dataset.title + "”")) this.offered = Date.now()
    clearTimeout(this.toast)
    this.toast = setTimeout(() => {
      if (toast.textContent === text) toast.dataset.show = "false"
    }, 4000)
  },

  act(name) {
    const {job, track} = this.el.dataset
    if (!job || this.pending || (name === "next" && this.swapping)) return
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
    const phones = action("pfl", ""), status = message(text), when = message("")
    // The booth writes here the moment its own countdown gives the song (paintCountdown in console.js).
    // The panel is a live region: a reader hears the seat, not every second.
    when.id = "arrival-when"
    when.dataset.track = this.done.id
    when.ariaHidden = "true"
    panel.replaceChildren(status, when, action("undo", "Desfazer"), phones)
    const row = byId("dj-queue-track-" + this.done.id)
    if (!row) { phones.hidden = true; return }
    // The queue can still change under the card.
    let seat = String(position)
    const update = () => {
      const now = !row.isConnected ? "fora" : row.matches("[aria-current=step]") ? "no ar" : row.dataset.position
      if (now !== seat) {
        seat = now
        status.textContent = now === "fora" ? "Saiu da fila." : now === "no ar" ? "No ar." :
          now === String(position) ? text : "Nº " + now + " da fila."
      }
      const deck = this.deck()
      phones.hidden = !deck
      if (deck) phones.textContent = "F  Fone no deck " + deck.toUpperCase()
    }
    this.watch = new MutationObserver(update)
    this.watch.observe(row, {childList: true, subtree: true, attributes: true, attributeFilter: ["data-loaded-deck", "aria-current", "data-position"]})
    if (row.parentElement) this.watch.observe(row.parentElement, {childList: true})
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
    this.pending = this.done = this.leaveAt = this.offered = null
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
