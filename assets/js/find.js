// "Achar" (FindLive): ⌘K opens it over any screen. The field keeps the focus; the arrows move
// a cursor over the options the server lists and Enter clicks the one under it.
import {boothSounding} from "./keep_playing.js"
import {mountTrackWave} from "./track_wave.js"

// Where the DJ is, so the page's own song and set come first.
export function pageContext(doc, {pathname, search}) {
  const [, page, id] = pathname.split("/")
  return {
    path: pathname,
    track: page === "track" ? id : doc.querySelector("[data-row][data-cursor]")?.dataset.row,
    set: page === "set" ? id : new URLSearchParams(search).get("set"),
    // The booth takes a song only into the queue it has open.
    queue: page === "discotecagem" && Boolean(doc.querySelector("#dj-console")?.dataset.setId),
  }
}

export default {
  mounted() {
    this.dialog = this.el.querySelector("dialog")
    this.input = this.el.querySelector("input")
    this.life = new AbortController()
    this.at = 0
    const on = (target, type, run) => target.addEventListener(type, run, {signal: this.life.signal})

    on(window, "keydown", event => {
      if (event.key.toLowerCase() !== "k" || !(event.metaKey || event.ctrlKey) || event.altKey || event.shiftKey) return
      event.preventDefault()
      if (this.dialog.open) this.dialog.close()
      else this.open()
    })
    on(document, "beatgrid:pick-set", event => this.open(event.detail.track))
    on(document, "click", event => { if (event.target.closest("[data-find-open]")) this.open() })
    on(this.dialog, "close", () => this.pushEvent("close", {}))
    on(this.dialog, "cancel", event => {
      if (this.el.dataset.step === "find") return
      event.preventDefault()
      this.pushEvent("back", {})
    })
    on(this.input, "input", () => this.pushEvent("find", {q: this.input.value}))
    on(this.dialog, "keydown", event => this.key(event))
    on(this.dialog, "pointermove", event => {
      const n = this.options().indexOf(event.target.closest("[role=option]"))
      if (n >= 0 && n !== this.at) this.point(n)
    })
    on(this.dialog, "click", event => {
      if (event.target === this.dialog) return this.dialog.close()
      const option = event.target.closest("[role=option]")
      if (!option) return
      this.input.focus()
      // Leaving the booth would silence it: with a record playing the page opens beside it.
      if (option.href) option.target = boothSounding() ? "_blank" : ""
      if (option.href || "closes" in option.dataset) this.dialog.close()
    })
    this.handleEvent("find_step", () => { this.input.value = ""; this.point(0) })
  },

  updated() {
    if (this.settled !== this.el.dataset.query) this.at = 0
    this.settled = this.el.dataset.query
    this.point(this.at)
    this.drawWave()
    // Enter pressed before the answer to the last letter waited for it.
    if (this.waiting && this.answered()) { this.waiting = false; this.choose() }
  },

  destroyed() {
    this.life.abort()
    this.wave?.destroy()
  },

  open(pick) {
    if (document.querySelector("dialog[open]")) return
    this.input.value = ""
    this.at = 0
    this.waiting = false
    this.dialog.showModal()
    this.input.focus()
    this.pushEvent("open", {...pageContext(document, window.location), ...(pick ? {pick} : {})})
  },

  key(event) {
    const step = {ArrowDown: 1, ArrowUp: -1}[event.key]
    if (step) {
      event.preventDefault()
      const count = this.options().length
      if (count) this.point((this.at + step + count) % count)
    } else if (event.key === "Enter" && !event.isComposing) {
      event.preventDefault()
      if (this.answered()) this.choose()
      else this.waiting = true
    } else if (event.key === "Backspace" && !this.input.value && this.el.dataset.step !== "find") {
      event.preventDefault()
      this.pushEvent("back", {})
    }
  },

  options() { return [...this.dialog.querySelectorAll("[role=option]")] },
  answered() { return this.input.value.trim() === this.el.dataset.query },
  choose() { this.options()[this.at]?.click() },

  point(n) {
    const options = this.options()
    this.at = Math.min(n, Math.max(0, options.length - 1))
    options.forEach((option, i) => option.setAttribute("aria-selected", String(i === this.at)))
    const option = options[this.at]
    if (option) {
      this.input.setAttribute("aria-activedescendant", option.id)
      option.scrollIntoView({block: "nearest"})
    } else this.input.removeAttribute("aria-activedescendant")
  },

  drawWave() {
    const canvas = this.dialog.querySelector(".find-wave canvas")
    if (canvas === this.canvas) return
    this.wave?.destroy()
    this.canvas = canvas
    this.wave = canvas && mountTrackWave(canvas)
    this.wave?.show(canvas.dataset.src)
  },
}
