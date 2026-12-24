// The native picker and the full running order address the same track IDs.
const fold = text => text.normalize("NFD").replace(/\p{M}/gu, "").toLowerCase()

export default {
  mounted() {
    this.sequence = document.getElementById("set-track-scroll")
    this.choice = this.el.querySelector("#set-passage-choice")
    this.list = this.el.querySelector("#set-running-order")
    this.search = this.el.querySelector("#set-running-search")
    this.clear = this.el.querySelector("#set-route-clear")
    this.workspace = this.el.closest("#set-workspace")
    this.setId = this.workspace.dataset.selectedSet
    this.query = ""
    this.onInput = () => this.filter(this.search.value)
    this.onChange = () => this.selectTrack(this.choice.value, true)
    this.onSubmit = event => {
      event.preventDefault()
      this.locate(this.choice.value)
    }
    this.onClick = event => {
      const landmark = event.target.closest("[data-landmark], .set-arc-bar")
      const item = event.target.closest("[data-route-track]")
      if (landmark) {
        this.filter("")
        this.locate(landmark.dataset.landmark || landmark.dataset.track)
      } else if (item) {
        this.locate(item.dataset.routeTrack)
      } else if (event.target.closest("#set-route-clear")) {
        this.filter("")
        this.search.focus()
      }
    }
    this.onFocus = event => {
      const item = event.target.closest("[data-route-track]")
      if (item) this.selectTrack(item.dataset.routeTrack, false)
    }
    this.followSequence = event => {
      const row = event.target.closest("li[id^='set-track-']")
      if (row) this.selectTrack(row.id.slice("set-track-".length), true)
    }
    this.onKey = event => {
      if (event.isComposing || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return
      const inSearch = event.target === this.search
      const item = event.target.closest("[data-route-track]")
      if (!inSearch && !item) return
      if (event.key === "Escape" && this.query) {
        event.preventDefault()
        this.filter("")
        this.list.querySelector("[aria-current]")?.focus()
        return
      }
      if (inSearch && event.key === "Enter") {
        event.preventDefault()
        if (this.results.length) this.locate(this.results[0].dataset.routeTrack)
        return
      }
      if (inSearch && !["ArrowUp", "ArrowDown"].includes(event.key)) return
      const index = this.results.indexOf(item)
      const next = {
        ArrowUp: inSearch ? this.results.length - 1 : index - 1,
        ArrowDown: inSearch ? 0 : index + 1,
        Home: 0,
        End: this.results.length - 1
      }
      if (!Object.hasOwn(next, event.key)) return
      event.preventDefault()
      this.results[next[event.key]]?.focus()
    }
    this.search.addEventListener("input", this.onInput)
    this.choice.addEventListener("change", this.onChange)
    this.el.addEventListener("submit", this.onSubmit)
    this.el.addEventListener("click", this.onClick)
    this.el.addEventListener("focusin", this.onFocus)
    this.el.addEventListener("keydown", this.onKey)
    this.sequence.addEventListener("focusin", this.followSequence)
    this.filter("")
    this.selectTrack(this.choice.value, false)
  },
  filter(query) {
    this.search.value = this.query = query
    const terms = fold(query).trim()
    const trio = terms.match(/^trio\s+(\d+)(?:\s+|$)/u)
    const words = (trio ? terms.slice(trio[0].length) : terms).split(/\s+/).filter(Boolean)
    const items = Array.from(this.list.querySelectorAll("[data-route-track]"))
    const visibleTrios = new Set()
    this.results = items.filter(item => {
      const title = fold(item.title)
      const matchesTrio = !trio || item.dataset.routeTrio === trio[1]
      const visible = matchesTrio && words.every(word => title.includes(word))
      item.parentElement.hidden = !visible
      if (visible) visibleTrios.add(item.dataset.routeTrio)
      return visible
    })
    for (const group of this.list.children) group.hidden = !visibleTrios.has(group.dataset.routeGroup)
    const count = this.results.length
    let message = ""
    if (trio || words.length) {
      message = count ? (count === 1 ? "1 faixa encontrada" : count + " faixas encontradas") : "Nenhuma faixa neste set corresponde à busca."
    }
    if (trio) message = `Trio ${trio[1]} · ${message}`
    const status = this.el.querySelector("#set-search-result")
    if (status.textContent !== message) status.textContent = message
    this.clear.hidden = !query
    this.setTabStop()
  },
  setTabStop() {
    for (const previous of this.list.querySelectorAll("[tabindex='0']")) previous.tabIndex = -1
    const current = this.list.querySelector("[aria-current]")
    const target = current && !current.parentElement.hidden ? current : this.results[0]
    if (target) target.tabIndex = 0
  },
  selectTrack(id, reveal) {
    const item = document.getElementById("set-index-track-" + id)
    if (!item) return
    this.el.querySelector("#set-passage-strip [data-selected]")?.removeAttribute("data-selected")
    document.getElementById("set-index-tick-" + id).setAttribute("data-selected", "")
    this.list.querySelector("[aria-current]")?.removeAttribute("aria-current")
    item.setAttribute("aria-current", "true")
    this.setTabStop()
    this.choice.value = id
    this.selectedId = id
    this.selectedIndex = this.choice.selectedIndex
    if (reveal && !item.parentElement.hidden && this.list.clientHeight) {
      const target = item.getBoundingClientRect()
      const pane = this.list.getBoundingClientRect()
      if (target.top < pane.top) this.list.scrollTop += target.top - pane.top
      else if (target.bottom > pane.bottom) this.list.scrollTop += target.bottom - pane.bottom
    }
  },
  locate(id) {
    const row = document.getElementById("set-track-" + id)
    const target = row?.querySelector("[data-passage-target]") || document.getElementById("set-position-" + id)
    if (!target) return
    target.focus({preventScroll: true})
    row.scrollIntoView({block: "nearest", inline: "nearest"})
  },
  beforeUpdate() {
    this.hadIndexFocus = Boolean(document.activeElement?.closest("#set-running-order"))
  },
  updated() {
    if (this.setId !== this.workspace.dataset.selectedSet) {
      this.setId = this.workspace.dataset.selectedSet
      this.selectedId = null
      this.selectedIndex = 0
      this.query = ""
      this.list.scrollTop = 0
    }
    this.filter(this.query)
    const surviving = document.getElementById("set-index-track-" + this.selectedId)
    const next = this.choice.options[Math.min(this.selectedIndex, this.choice.length - 1)]
    this.selectTrack(surviving?.dataset.routeTrack || next?.value, true)
    if (this.hadIndexFocus && document.activeElement === document.body) {
      const target = this.list.querySelector("[tabindex='0']") || this.search
      target.focus({preventScroll: true})
    }
  },
  destroyed() {
    this.search.removeEventListener("input", this.onInput)
    this.choice.removeEventListener("change", this.onChange)
    this.el.removeEventListener("submit", this.onSubmit)
    this.el.removeEventListener("click", this.onClick)
    this.el.removeEventListener("focusin", this.onFocus)
    this.el.removeEventListener("keydown", this.onKey)
    this.sequence.removeEventListener("focusin", this.followSequence)
  }
}
