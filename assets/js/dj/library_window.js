import {recordMotion} from "./source_motion.js"

// The LiveView owns the result window. A scroll requests just one adjacent
// page and never supplies an offset. Do not scroll the surrounding booth.
export const libraryWindow = {
  mounted() {
    const list = this.el
    this.motion = recordMotion(list)
    this.top = list.scrollTop
    this.revision = list.dataset.revision
    // A single-row last page cannot scroll. Arrows and the controller can
    // request the same page directly or join an in-flight scroll request.
    list.requestLibraryPage = (down, step) => {
      if (list.dataset[down ? "after" : "before"] !== "true") return false
      const action = down ? "down" : "up"
      if (this.pending) {
        if (this.pending.action !== action) return false
        if (step) this.pending.step = step
        return true
      }
      const revision = this.revision
      const request = this.pending = {action, step}
      this.pushEvent("library_page", {action, revision}, () => {
        if (this.pending !== request) return
        this.pending = null
        if (list.dataset.action === action && Number(this.revision) === Number(revision) + 1) {
          request.step?.(request.focused)
        }
      })
      return true
    }
    this.onScroll = () => {
      const previous = this.top
      this.top = list.scrollTop
      if (this.pending || previous === this.top || !list.clientHeight) return
      const down = this.top > previous
      const distance = down ? list.scrollHeight - list.clientHeight - this.top : this.top
      if (distance <= 100) list.requestLibraryPage(down)
    }
    list.addEventListener("scroll", this.onScroll, {passive: true})
  },

  beforeUpdate() {
    if (!this.pending) return this.motion.capture()
    const list = this.el
    this.pending.focused = document.activeElement
    const top = list.getBoundingClientRect().top
    const row = Array.from(list.children).find(el => el.getBoundingClientRect().bottom > top)
    this.anchor = row && {id: row.id, y: row.getBoundingClientRect().top - top}
  },

  updated() {
    const list = this.el
    if (this.revision === list.dataset.revision) return this.motion.update(true)
    this.revision = list.dataset.revision
    const row = this.anchor && document.getElementById(this.anchor.id)
    if (["up", "down"].includes(list.dataset.action) && row) {
      list.scrollTop += row.getBoundingClientRect().top - list.getBoundingClientRect().top - this.anchor.y
    } else {
      list.scrollTop = 0
    }
    this.top = list.scrollTop
    this.anchor = null
    this.motion.update(["up", "down"].includes(list.dataset.action))
  },

  reconnected() { this.pending = null },
  destroyed() {
    this.pending = null
    delete this.el.requestLibraryPage
    this.motion.stop()
    this.el.removeEventListener("scroll", this.onScroll)
  }
}
