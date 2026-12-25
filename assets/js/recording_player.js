import {mountRecordingWave} from "./recording_wave.js"
import {mountRecordingTransport} from "./recording_transport.js"

// The study list, ruler and split dialog share a single absolute clock.
// Navigation from a name field must never start a paused recording.
export function mountRecordingPlayer(root, confirmSplit) {
  const study = root.closest("[data-mix-study]")
  const find = selector => root.querySelector(selector)
  const life = new AbortController()
  const on = (el, name, fn, capture = false) => el.addEventListener(name, fn, {capture, signal: life.signal})
  let audio, transport, duration, wave
  const playState = active => {
    const button = find("[data-mix-toggle]")
    if (!button) return
    button.setAttribute("aria-label", active ? "Pausar gravação" : "Tocar gravação")
    const icon = button.querySelector("span")
    icon.classList.toggle("hero-play-solid", !active)
    icon.classList.toggle("hero-pause-solid", active)
    if (active) {
      find("[data-audio-error]").hidden = true
      study.querySelector("#recorte-player")?.pause()
      study.querySelector("#mix-split-preview")?.pause()
    }
  }

  const connect = () => {
    const element = find("#mix-audio")
    const length = Number(root.dataset.durationMs)
    if (element === audio && length === duration) return
    transport?.destroy()
    audio = element
    duration = length
    transport = audio && mountRecordingTransport(audio, {
      url: root.dataset.audioUrl, duration,
      onTime: ms => wave?.paint(ms),
      onPlaying: playState,
      onError: () => { find("[data-audio-error]").hidden = false },
    })
    const start = Number(find("#mix-player").dataset.startAt)
    if (start > 0) transport?.seek(start, false)
  }
  const position = () => transport?.position() ?? 0
  const split = () => {
    if (transport && find("[data-mix-split]")) confirmSplit(position())
  }
  const toggle = () => transport?.toggle()
  on(root, "recording-wave-error", () => { find("[data-wave-error]").hidden = false })
  on(study, "play", event => {
    if (event.target.matches("#mix-split-preview, #recorte-player")) transport?.pause()
  }, true)
  on(study, "mix-position", event => transport?.move(event.detail))
  on(study, "click", event => {
    const btn = event.target.closest("button")
    if (!btn) return
    if (btn.matches("[data-wave-reload]")) {
      find("[data-wave-error]").hidden = true
      wave.reload()
    } else if (btn.matches("[data-mix-toggle]")) toggle()
    else if (btn.matches("[data-mix-split]")) split()
    else if (btn.matches("[data-seg-play]")) transport?.seek(Number(btn.dataset.startMs))
    else if (btn.matches("[data-mix-prev],[data-mix-next]")) {
      const starts = root.dataset.segmentStarts.split(",").map(Number)
      const at = position()
      const current = starts.findLastIndex(ms => ms <= at + 750)
      const index = btn.matches("[data-mix-next]") ? current + 1 : Math.max(0, current - 1)
      if (starts[index] != null) transport?.seek(starts[index])
    }
  })
  connect()
  wave = mountRecordingWave(root, {seek: ms => transport?.move(ms), position, toggle, split})
  return {
    update() {
      connect()
      if (audio) audio.dataset.positionMs = String(position())
      wave.update()
      playState(transport?.active())
    },
    destroy() {
      life.abort()
      wave.destroy()
      transport?.destroy()
    },
  }
}
