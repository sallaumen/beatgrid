import {recordMotion} from "./source_motion.js"

const normalize = text => text.normalize("NFD").replace(/\p{M}/gu, "").toLowerCase().replace(/\s+/g, " ").trim()

// Locate within the actual running order. Keep every seat visible and draggable.
export const queueFind = {
  mounted() {
    const panel = this.el.closest("#dj-queue-panel")
    const opener = panel.querySelector("#dj-queue-find")
    const bar = panel.querySelector("#dj-queue-search")
    const input = bar.querySelector("input")
    const status = bar.querySelector("output")
    this.motion = recordMotion(this.el)
    this.set = this.el.dataset.setId
    this.bar = bar
    this.events = new AbortController()
    const options = {signal: this.events.signal}
    let current = null

    this.find = (step = 0, reveal = true) => {
      current?.removeAttribute("data-found")
      const term = normalize(input.value)
      const matches = term ? Array.from(this.el.children).filter(row =>
        normalize(row.querySelector(".dj-source-identity").textContent).includes(term)) : []
      const count = matches.length
      const index = Math.max(0, matches.indexOf(current))
      const next = count ? (index + step + count) % count : 0
      current = matches[next]
      status.value = !term ? "" : count ? `${next + 1} / ${count}` : "Sem resultado"
      for (const b of bar.querySelectorAll("[data-step]")) b.disabled = count < 2
      if (!current) return
      current.dataset.found = ""
      if (reveal) current.scrollIntoView({block: "nearest"})
    }

    this.closeFind = (focus = true) => {
      input.value = ""
      this.find()
      bar.hidden = true
      opener.setAttribute("aria-expanded", "false")
      if (focus) opener.focus({preventScroll: true})
    }
    opener.addEventListener("click", () => {
      bar.hidden = false
      opener.setAttribute("aria-expanded", "true")
      input.focus()
    }, options)
    input.addEventListener("input", () => {
      current?.removeAttribute("data-found")
      current = null
      this.find()
    }, options)
    bar.addEventListener("keydown", event => {
      if (event.isComposing) return
      if (event.key === "Escape") {
        event.preventDefault()
        this.closeFind()
      } else if (event.key === "Enter" && event.target === input) {
        event.preventDefault()
        this.find(event.shiftKey ? -1 : 1)
      }
    }, options)
    bar.addEventListener("click", event => {
      const button = event.target.closest("button")
      if (!button) return
      if (button.dataset.step) this.find(Number(button.dataset.step))
      else this.closeFind()
    }, options)
  },
  beforeUpdate() { this.motion.capture() },
  updated() {
    if (this.set !== this.el.dataset.setId || !this.el.children.length) this.closeFind(false)
    else if (!this.bar.hidden) this.find(0, false)
    this.motion.update(this.set !== this.el.dataset.setId)
    this.set = this.el.dataset.setId
  },
  destroyed() {
    this.events.abort()
    this.motion.stop()
  }
}
