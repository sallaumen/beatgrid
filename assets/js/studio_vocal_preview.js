// The studio owns this short-lived context. Decks, meters and waveform caches are independent.
function stereoBuffer(context, encoded) {
  const bytes = atob(encoded)
  const frames = bytes.length / 4
  if (!Number.isInteger(frames) || frames < 1 || frames > 5 * 48000) throw Error("Invalid studio clip")
  const buffer = context.createBuffer(2, frames, 48000)
  for (let channel = 0; channel < 2; channel++) {
    const samples = buffer.getChannelData(channel)
    for (let i = 0, offset = channel * 2; i < frames; i++, offset += 4) {
      const word = bytes.charCodeAt(offset) | (bytes.charCodeAt(offset + 1) << 8)
      samples[i] = (word << 16 >> 16) / 32768
    }
  }
  return buffer
}

export const StudioVocalPreview = {
  mounted() {
    this.onClick = event => {
      const button = event.target.closest("button[data-audition]")
      if (!button || !this.el.contains(button)) return
      const pair = button.closest("[data-vocal-pair]")
      const action = button.dataset.audition
      if (action === "stop") {
        this.release(true)
        this.status("Prévia parada.")
        return
      }
      const panel = pair.querySelector("[data-vocal-panel]")
      if (this.selection?.panel !== panel) this.reset(true)
      const side = button.dataset.side || this.selection?.side
      const mode = action === "repeat" ? this.selection?.mode : action
      if (!side || !mode) return
      this.release(true)
      this.selection = {side, mode, panel, panelId: panel.id}
      panel.hidden = false
      if (document.body.dataset.playing === "true") {
        this.showActive(false)
        return
      }
      this.status("Preparando trecho…")
      this.begin(pair.dataset)
    }
    this.onProgram = () => this.showActive(true)
    this.el.addEventListener("click", this.onClick)
    window.addEventListener("beatgrid:playing", this.onProgram)
    this.handleEvent("vocal-preview", message => this.receive(message))
  },

  begin({setId, previous, track}) {
    const {side, mode} = this.selection
    try {
      // Open and resume inside the native click (also fired by Enter/Space on the button).
      const token = crypto.randomUUID()
      const context = new AudioContext()
      const run = {token, context}
      this.run = run
      run.ready = context.resume().catch(() => this.fail(run))
      this.pushEvent("review_vocal_cue", {set_id: setId, previous, track, side, start: mode, token})
    } catch {
      this.fail(this.run)
    }
  },

  async receive({token, state, pcm}) {
    const run = this.run
    if (!run || run.token !== token) return
    if (state === "stopped") return this.reset(false)
    if (state === "show") return this.showActive(false)
    if (state !== "ready") return this.fail(run)
    try {
      await run.ready
      if (this.run !== run) return
      const {context} = run
      const source = context.createBufferSource()
      run.source = source
      source.buffer = stereoBuffer(context, pcm)
      source.connect(context.destination)
      source.onended = () => {
        if (this.run !== run) return
        this.release(true)
        this.status("Prévia concluída.")
      }
      source.start(context.currentTime + 0.2)
      this.status(this.selection.side === "out" ? "Ouvindo saída." : "Ouvindo entrada.")
    } catch {
      this.fail(run)
    }
  },

  showActive(notify) {
    this.release(notify)
    this.status("Encerre a reprodução na cabine ou feche o player para ouvir o CUE.")
  },

  status(text) {
    const status = this.selection?.panel.querySelector("[role=status]")
    if (status) status.textContent = text
  },

  fail(run) {
    if (this.run !== run) return
    this.release(true)
    this.status("Não foi possível ouvir o trecho. Confira o arquivo e tente novamente.")
  },

  release(notify) {
    const run = this.run
    this.run = null
    if (!run) return
    if (run.source) {
      run.source.onended = null
      try { run.source.stop() } catch { /* Source never started. */ }
      run.source.disconnect()
      run.source.buffer = null
    }
    run.context.close().catch(() => {})
    if (notify) this.pushEvent("stop_vocal_preview", {token: run.token})
  },

  reset(notify) {
    this.release(notify)
    if (this.selection) this.selection.panel.hidden = true
    this.selection = null
  },

  updated() {
    const choice = this.selection
    if (choice && (!choice.panel.isConnected || choice.panel.id !== choice.panelId)) this.reset(true)
  },
  disconnected() { this.reset(false) },
  destroyed() {
    this.el.removeEventListener("click", this.onClick)
    window.removeEventListener("beatgrid:playing", this.onProgram)
    this.reset(false)
  }
}
