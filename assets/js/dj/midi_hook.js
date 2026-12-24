import {decode, describe, isControllerPort, repeatedFader} from "./midi_map.js"

export const DjMidi = {
  mounted() {
    this._ccAt = {}
    this.inputs = new Map()
    this.closed = false

    this.onPflLed = (e) => this.setLeds(e.detail)
    window.addEventListener("dj:pfl-led", this.onPflLed)

    if (!navigator.requestMIDIAccess) {
      this.pushEvent("midi_status", {connected: false, name: null})
      this.monitor("Web MIDI indisponível neste navegador")
      return
    }

    navigator
      .requestMIDIAccess()
      .then((access) => {
        if (this.closed) return
        this.access = access
        this._refresh = () => this.attachAll()
        access.addEventListener("statechange", this._refresh)
        this.attachAll()
      })
      .catch(() => {
        if (this.closed) return
        this.pushEvent("midi_status", {connected: false, name: null})
        this.monitor("acesso MIDI negado pelo navegador")
      })
  },

  destroyed() {
    this.closed = true
    window.removeEventListener("dj:pfl-led", this.onPflLed)
    if (!this.access) return
    this.access.removeEventListener("statechange", this._refresh)
    for (const input of this.inputs.keys()) this.detach(input)
    this.setLeds({a: false, b: false})
  },

  setLeds(pfl) {
    if (!this.access) return
    for (const port of this.access.outputs.values()) {
      if (port.state !== "connected" || !isControllerPort(port)) continue
      port.send([0x90, 0x1b, pfl.a ? 127 : 0])
      port.send([0x91, 0x1b, pfl.b ? 127 : 0])
    }
  },

  reconnected() {
    if (this.access) {
      this.active = undefined
      this.attachAll()
    }
  },

  detach(input) {
    const {listener, held} = this.inputs.get(input)
    input.removeEventListener("midimessage", listener)
    this.inputs.delete(input)
    for (const action of held.values()) {
      window.dispatchEvent(new CustomEvent("dj:midi", {detail: {...action, pressed: false}}))
    }
  },

  attachAll() {
    const inputs = Array.from(this.access.inputs.values()).filter(
      port => port.state === "connected" && isControllerPort(port)
    )
    for (const input of this.inputs.keys()) {
      if (!inputs.includes(input)) this.detach(input)
    }
    for (const input of inputs) {
      if (this.inputs.has(input)) continue
      const held = new Map()
      const faders = new Map()
      const listener = (msg) => this.handle(Array.from(msg.data), held, faders, msg.timeStamp)
      this.inputs.set(input, {listener, held})
      input.addEventListener("midimessage", listener)
    }
    const active = inputs[0] || null
    if (this.active !== active) {
      this.active = active
      this.pushEvent("midi_status", {connected: !!active, name: active?.name || null})
      if (active) this.monitor(`conectada: ${active.name}`, "#5ad1a0")
    }
    if (active) {
      // Sincroniza os LEDs de fone com o estado real do console.
      window.dispatchEvent(new CustomEvent("dj:pfl-sync"))
    }
  },

  handle(data, held, faders, inputTime) {
    if (data.length < 3) return
    const action = decode(data)
    if (!action) {
      this.throttled("raw", () =>
        this.monitor(`? ${data.map((b) => b.toString(16).padStart(2, "0")).join(" ")}`)
      )
      return
    }
    if (repeatedFader(action, faders)) return
    if (action.type === "jog_touch" || action.type === "jog_turn") action.inputTime = inputTime
    if (action.type === "cue" || action.type === "jog_touch") {
      const key = action.type + action.deck
      if (action.pressed) held.set(key, action)
      else held.delete(key)
    }
    window.dispatchEvent(new CustomEvent("dj:midi", {detail: action}))
    if (action.value != null || action.delta != null) {
      this.throttled(action.type + (action.deck || ""), () => this.monitor(describe(action)))
    } else {
      this.monitor(describe(action))
    }
  },

  // Faders/jog inundam de CC — o monitor mostra no máx. ~7 linhas/s por controle.
  throttled(key, fn) {
    const now = performance.now()
    if (this._ccAt[key] && now - this._ccAt[key] < 150) return
    this._ccAt[key] = now
    fn()
  },

  monitor(text, color) {
    const log = document.getElementById("dj-midi-log")
    if (!log) return
    const line = document.createElement("p")
    line.textContent = text
    if (color) line.style.color = color
    log.prepend(line)
    while (log.children.length > 20) log.lastChild.remove()
  },
}
