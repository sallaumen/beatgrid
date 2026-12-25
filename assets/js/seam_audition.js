// The shared player owns the audio. Follow its media clock, not the wall clock.
function passage(panel) {
  const side = name => {
    const id = panel.dataset[name + "Id"]
    const cue = Number(panel.dataset[name + "Ms"])
    const beat = 60_000 / Number(panel.dataset[name + "Bpm"])
    if (!id || !Number.isFinite(cue) || cue < 0 || !Number.isFinite(beat) || beat <= 0) return null
    const at_ms = name === "out" ? Math.max(0, Math.round(cue - 16 * beat)) : cue
    return {cue, beat, track: {src: "/audio/" + id, id, at_ms}}
  }
  return {out: side("out"), in: side("in")}
}

export function mountSeamAudition(panel, {canPlay}) {
  const doc = panel.ownerDocument, win = doc.defaultView
  const audio = doc.getElementById("player-audio")
  const life = new AbortController()
  const on = (el, event, fn) => el?.addEventListener(event, fn, {signal: life.signal})
  let run, frame

  function buttons() {
    for (const button of panel.querySelectorAll("[data-audition]")) {
      button.setAttribute("aria-pressed", String(run?.mode === button.dataset.audition))
    }
  }

  function release() {
    if (!run) return
    win.cancelAnimationFrame(frame)
    run = null
    delete panel.dataset.auditionSide
    panel.style.removeProperty("--audition-at")
    buttons()
  }

  const ownsPlayer = () => run?.side && audio.getAttribute("src") === run[run.side].track.src

  function stop() {
    const owns = ownsPlayer()
    release()
    if (!owns) return
    // A pause cannot cancel the player's deferred start before metadata.
    if (audio._pendingStart) audio.dispatchEvent(new CustomEvent("beatgrid:toggle"))
    else audio.pause()
  }

  function play(side) {
    run.side = side
    run.started = false
    const detail = run[side].track
    panel.dataset.auditionSide = side
    needle(detail.at_ms)
    audio.dispatchEvent(new CustomEvent("beatgrid:play", {detail}))
  }

  function needle(ms) {
    const {cue, beat} = run[run.side]
    const beats = (ms - cue) / beat
    panel.style.setProperty("--audition-at", 50 + 100 * beats / 64 + "%")
    return beats
  }

  function advance() {
    win.cancelAnimationFrame(frame)
    if (run.mode === "pair" && run.side === "out") play("in")
    else stop()
  }

  function follow() {
    if (!ownsPlayer()) return release()
    if (audio.ended) return advance()
    if (audio.paused || audio.seeking) return release()
    const beats = needle(audio.currentTime * 1000)
    if (beats >= (run.side === "out" ? 0 : 16)) return advance()
    frame = win.requestAnimationFrame(follow)
  }

  function update() {
    if (!run) return
    if (!panel.isConnected || JSON.stringify(passage(panel)) !== run.signature) return stop()
    buttons()
    if (run.side) panel.dataset.auditionSide = run.side
  }

  async function click(event) {
    const button = event.target.closest("[data-audition]")
    if (!audio || !button || button.disabled) return
    const mode = button.dataset.audition
    if (mode === run?.mode) return stop()
    const pair = passage(panel)
    if (mode === "pair" ? !pair.out || !pair.in : !pair[mode]) return
    const probe = audio.paused
    stop()
    const request = run = {...pair, mode, signature: JSON.stringify(pair)}
    buttons()
    if (probe) {
      let allowed = false
      try { allowed = await canPlay() } catch { /* A lost connection cannot grant playback. */ }
      if (run !== request) return
      if (!allowed || !audio.paused) return release()
      update()
      if (!run) return
    }
    play(mode === "in" ? "in" : "out")
  }

  on(panel, "click", click)
  on(audio, "beatgrid:play", event => {
    if (event.detail !== run?.[run.side]?.track) release()
  })
  for (const event of ["beatgrid:stop", "beatgrid:seek", "beatgrid:toggle", "error"]) on(audio, event, release)
  on(win, "beatgrid:playing", event => {
    if (event.detail.source !== "player-audio" || !ownsPlayer()) release()
  })
  // The player seeks once to the requested start. Later seeks belong to the DJ.
  on(audio, "playing", () => {
    if (!ownsPlayer() || run.started || audio.paused || audio.seeking) return
    run.started = true
    follow()
  })
  on(audio, "seeking", () => { if (run?.started) release() })
  on(audio, "pause", () => {
    if (run?.started && audio.paused && !audio.ended) release()
  })
  on(audio, "ended", () => {
    if (ownsPlayer() && audio.ended) advance()
  })

  return {stop, update, destroy() { life.abort(); stop() }}
}
