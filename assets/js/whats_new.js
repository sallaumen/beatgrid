import {pageSounding} from "./keep_playing.js"

const edition = "beatgrid:whats-new:2026-12-25"

function unheard() {
  try { return !window.localStorage.getItem(edition) }
  catch { return false } // Without a receipt, leave the guide on demand.
}

function sounding() {
  return pageSounding() || document.body.dataset.playing === "true" ||
    Boolean(document.querySelector("[data-vocal-panel]:not([hidden])")) ||
    Array.from(document.querySelectorAll("audio,video")).some(node => !node.paused && !node.ended)
}

function canOffer() {
  const {pathname, search, hash} = window.location
  return pathname === "/" && !search && !hash && document.activeElement === document.body &&
    window.matchMedia("(min-width: 80rem) and (min-height: 36rem)").matches &&
    document.querySelector("#library-table [data-row]") && unheard()
}

export default {
  mounted() {
    const sheet = this.el
    const life = new AbortController()
    const on = (source, name, fn, capture = false) =>
      source.addEventListener(name, fn, {signal: life.signal, capture})
    const tabs = window.BroadcastChannel && new window.BroadcastChannel(edition)
    let timer, notice, checking, attempt = 0

    const cancel = () => {
      clearTimeout(timer)
      checking = false
      attempt++
    }
    const hide = () => {
      cancel()
      sheet.hidden = true
    }
    const close = () => {
      const restore = sheet.contains(document.activeElement)
      hide()
      if (restore) document.getElementById("guide-open")?.focus({preventScroll: true})
    }
    const report = text => {
      const status = document.getElementById("guide-status")
      if (!status) return
      status.textContent = text
      clearTimeout(notice)
      notice = setTimeout(() => { status.textContent = "" }, 4500)
    }

    const refuse = auto => {
      if (!auto) report("Pare a cabine e feche o player ou a prévia para ler.")
    }

    // The server sees other booths. Tabs also hear one another's local previews.
    const playing = () => {
      tabs?.postMessage("playing")
      hide()
    }
    if (tabs) tabs.onmessage = ({data}) => {
      if (data === "playing") {
        if (checking) refuse(false)
        hide()
      }
      if (data === "check" && sounding()) playing()
    }
    this.handleEvent("guide_hide", hide)
    on(window, "beatgrid:playing", playing)
    on(document, "play", playing, true)
    on(window, "phx:navigate", hide)
    on(window, "pagehide", hide)
    on(document, "visibilitychange", () => { if (document.hidden) hide() })

    const open = async auto => {
      const ticket = ++attempt
      if (auto && !canOffer()) return
      if (sounding()) return refuse(auto)
      checking = !auto
      tabs?.postMessage("check")
      let reply
      try {
        const [answer] = await Promise.all([
          this.pushEvent("guide_check", {}),
          tabs && new Promise(resolve => setTimeout(resolve, 140)),
        ])
        reply = answer
      } catch {
        if (!auto && ticket === attempt) report("Sem conexão. Tente abrir de novo.")
        return
      } finally {
        if (ticket === attempt) checking = false
      }
      const show = () => {
        if (ticket !== attempt || document.hidden || !document.hasFocus() ||
            document.querySelector("dialog[open]") || (auto && !canOffer())) return
        if (!reply?.quiet || sounding()) return refuse(auto)
        const status = document.getElementById("guide-status")
        if (status) status.textContent = ""
        sheet.hidden = false
        sheet.scrollTop = 0
        if (!auto) sheet.querySelector("button").focus({preventScroll: true})
        try { window.localStorage.setItem(edition, "seen") } catch { /* on demand only */ }
      }
      if (auto && window.navigator?.locks) await window.navigator.locks.request(edition, show)
      else show()
    }

    on(document, "pointerdown", cancel, true)
    on(document, "wheel", cancel, true)
    on(window, "blur", cancel)
    on(document, "keydown", event => {
      cancel()
      if (sheet.hidden) return
      if (event.key === "Escape" && !document.querySelector("dialog[open]")) {
        if (sheet.contains(event.target)) event.preventDefault()
        close()
      } else if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "k") hide()
    }, true)
    on(document, "click", event => {
      if (event.target.closest("#guide-open")) {
        if (sheet.hidden) open(false)
        else close()
      } else if (event.target.closest("#guide-close")) close()
      else if (event.target.closest("[data-audition]")) playing()
      else if (event.target.closest("[data-find-open], a[href]")) {
        // A deck may have started before its play event reached us.
        if (sheet.contains(event.target) && sounding()) {
          event.preventDefault()
          event.stopPropagation()
        }
        hide()
      }
    }, true)

    if (canOffer()) timer = setTimeout(() => open(true), 1600)
    this.dismiss = hide
    this.dispose = () => {
      hide()
      clearTimeout(notice)
      life.abort()
      tabs?.close()
    }
  },
  disconnected() { this.dismiss() },
  destroyed() { this.dispose() },
}
