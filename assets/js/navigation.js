import {boothSounding} from "./keep_playing.js"

// Navigation disclosure and local scroll. Desktop rail sizing and persistence belong to the
// root layout; LiveView remains responsible for history and page scroll.
let pendingDestination = null

function focusWorkspace(event) {
  const destination = pendingDestination
  pendingDestination = null

  if (!destination || event.detail?.pop || event.detail?.href !== destination) return

  window.requestAnimationFrame(() => {
    document.getElementById("workspace-content")?.focus({preventScroll: true})
  })
}

function revealWithinPanel(panel, item) {
  const top = panel.getBoundingClientRect().top + panel.clientTop
  const bottom = top + panel.clientHeight
  const bounds = item.getBoundingClientRect()

  if (bounds.top < top) panel.scrollTop += bounds.top - top
  else if (bounds.bottom > bottom) panel.scrollTop += bounds.bottom - bottom
}

export default {
  mounted() {
    this.open = false
    this.updated()
    this.railResize = new window.ResizeObserver(() => this.revealDesktopDestination())
    this.railResize.observe(this.panel)

    this.onClick = event => {
      const link = event.target.closest("#app-destinations a[href], #arrival a[href]")
      if (link && (event.defaultPrevented || event.button !== 0 ||
          event.metaKey || event.ctrlKey || event.shiftKey || event.altKey)) return

      // Switching pages destroys the audio elements. Use the booth's own
      // chooser for a normal click, keeping modified links native.
      if (link?.dataset?.picker) {
        const picker = document.getElementById(link.dataset.picker)
        if (picker) {
          event.preventDefault()
          if (this.open) this.setOpen(false)
          picker.click()
          return
        }
      }

      // The other destinations open beside a booth that is playing. LiveView leaves a
      // link with a target to the browser.
      if (link) {
        if (!boothSounding()) link.target = ""
        else {
          if (this.open) this.setOpen(false)
          if (link.ariaCurrent === "page") {
            event.preventDefault()
            event.stopPropagation()
          } else link.target = "_blank"
          return
        }
      }

      if (!this.isMobile()) return
      if (event.target.closest("#mobile-nav-toggle")) {
        this.setOpen(!this.open)
        if (this.open) {
          const destination = this.panel.querySelector("a[aria-current=page]") ||
            this.panel.querySelector("a[href]")
          if (destination) {
            destination.focus({preventScroll: true})
            revealWithinPanel(this.panel, destination)
          }
        } else {
          this.toggle.focus({preventScroll: true})
        }
        return
      }

      if (!this.open || !link) return

      // Do not leave focus on a now-hidden link during the route change.
      this.setOpen(false)
      this.toggle.focus({preventScroll: true})
      pendingDestination = link.href
      // A navigation destroys this hook before phx:navigate, so keep a single
      // one-shot handler across the remount. Leave back/forward scrolling alone.
      window.addEventListener("phx:navigate", focusWorkspace, {once: true})
    }

    this.onKeyDown = event => {
      if (event.key !== "Escape" || event.defaultPrevented || !this.open || !this.isMobile()) return

      const focusInNavigation = this.el.contains(document.activeElement)
      this.setOpen(false)
      if (focusInNavigation) {
        event.preventDefault()
        this.toggle.focus({preventScroll: true})
      }
    }

    this.el.addEventListener("click", this.onClick)
    window.addEventListener("keydown", this.onKeyDown)
  },

  updated() {
    this.toggle = this.el.querySelector("#mobile-nav-toggle")
    this.panel = this.el.querySelector("#app-destinations")
    this.setOpen(this.open)
    const previousHref = this.current?.href
    this.current = this.panel.querySelector("a[aria-current=page]")
    if (this.current?.href !== previousHref) {
      this.revealedTop = undefined
      this.revealDesktopDestination()
    }
  },

  destroyed() {
    this.railResize.disconnect()
    this.el.removeEventListener("click", this.onClick)
    window.removeEventListener("keydown", this.onKeyDown)
  },

  revealDesktopDestination() {
    if (this.isMobile() || !this.current) {
      this.revealedTop = undefined
      return
    }

    // Keep keyboard exploration and deliberate scrolling intact. A growing
    // panel can also clamp scrollTop to its new maximum without a user scroll.
    const focused = this.panel.querySelector("a:focus")
    const limit = this.panel.scrollHeight - this.panel.clientHeight
    const expectedTop = Math.min(this.revealedTop ?? this.panel.scrollTop, limit)
    if (!focused && Math.abs(this.panel.scrollTop - expectedTop) > 1) return

    revealWithinPanel(this.panel, focused || this.current)
    this.revealedTop = this.panel.scrollTop
  },

  isMobile() {
    return this.toggle.getClientRects().length > 0
  },

  setOpen(open) {
    this.open = open
    this.toggle.setAttribute("aria-expanded", String(open))
  },
}
