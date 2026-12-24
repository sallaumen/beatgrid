import {mountTrackWave} from "./track_wave.js"

export default {
  mounted() {
    const a = this.el
    const lifetime = new AbortController()
    const on = (target, event, fn) => target.addEventListener(event, fn, {signal: lifetime.signal})
    const offset = parseInt(a.dataset.previewOffsetMs || "20000", 10)
    const minDur = parseInt(a.dataset.previewMinMs || "25000", 10)
    const byId = (id) => document.getElementById(id)
    const fmt = (s) => {
      if (!isFinite(s)) return "0:00"
      const m = Math.floor(s / 60), ss = Math.floor(s % 60)
      return `${m}:${ss < 10 ? "0" : ""}${ss}`
    }
    const setIcon = (playing) => {
      const icon = byId("player-toggle-icon")
      icon?.classList.toggle("hero-play-solid", !playing)
      icon?.classList.toggle("hero-pause-solid", playing)
      byId("player-toggle")?.setAttribute("aria-pressed", String(playing))
    }
    this.playToken = 0
    this.lastAdvanceToken = null
    this.loadingAudio = false
    let autoplayOnLoad = false
    let selection = null
    let playbackTrigger = null

    // The pointer broadcast by the server can belong to another tab. Only
    // this audio element knows whether a marker can be placed at its position.
    const canMarkSelection = () =>
      selection && !this.loadingAudio && !a.error &&
      Number.isFinite(a.duration) && a.duration > 0 &&
      Number.isFinite(a.currentTime) && a.currentTime > 0

    const syncMarkerControl = () => {
      const control = byId("track-add-marker")
      if (!control) return
      const enabled = Boolean(canMarkSelection() && control.dataset.trackId === selection.id)
      control.disabled = !enabled
      control.title = enabled ? "Marcar a posição atual do player" : "Toque esta faixa antes de adicionar um marcador"
      const help = byId("track-add-marker-help")
      if (help) help.hidden = enabled
      if (enabled) control.removeAttribute("aria-describedby")
      else control.setAttribute("aria-describedby", "track-add-marker-help")
    }

    // The player survives LiveView navigation, but the track controls can be
    // replaced or reset by any patch. Reconcile them from local media state.
    on(document, "phx:update", syncMarkerControl)
    syncMarkerControl()

    const notifyPaused = () => {
      if (selection) this.pushEvent("playback_paused", {track_id: selection.id})
    }
    const setPlaying = (on) => { document.body.dataset.playing = on ? "true" : "false" }

    const safePlay = (el) => {
      const token = this.playToken
      const attempt = el.play()
      if (attempt && typeof attempt.catch === "function") {
        attempt.catch((err) => {
          if (token !== this.playToken || !err || err.name === "AbortError") return
          setIcon(false)
          setPlaying(false)
          notifyPaused()
          console.warn("Beatgrid playback failed", err)
        })
      }
    }

    const clearPendingStart = () => {
      if (!a._pendingStart) return
      a.removeEventListener("loadedmetadata", a._pendingStart)
      a._pendingStart = null
    }

    // --- cue-point markers drawn over the seek lane (data pushed from the server) ---
    this._markers = []
    const lane = byId("player-marker-lane")
    const renderMarkers = () => {
      if (!lane) return
      lane.innerHTML = ""
      const durMs = (a.duration || 0) * 1000
      if (!durMs || this.loadingAudio) return
      const COLORS = {cue: "#ffb020", intro: "#5ad1a0", outro: "#ff5d6c", vocal: "#a594f5"}
      this._markers.forEach((m) => {
        if (m.ms < 0 || m.ms > durMs) return
        const left = (m.ms / durMs) * 100
        const color = COLORS[m.type] || COLORS.cue
        const auto = m.source === "auto"
        const tick = document.createElement("button")
        tick.type = "button"
        tick.title = (auto ? "auto · " : "") + (m.label || fmt(m.ms / 1000))
        tick.style.cssText =
          `position:absolute;top:0;bottom:0;left:${left}%;width:3px;` +
          `transform:translateX(-1px);background:${color};border:0;border-radius:2px;` +
          `cursor:pointer;pointer-events:auto;opacity:${auto ? 0.55 : 1}`
        tick.addEventListener("click", () => { if (a.duration) a.currentTime = m.ms / 1000 })
        lane.appendChild(tick)
      })
    }
    // The record's own wave behind the slider. A saved marker renames the wave's version,
    // not the recording: only another record is read again.
    const seekLane = byId("player-lane")
    const wave = byId("player-wave") && mountTrackWave(byId("player-wave"))
    let waveOf = null
    const showWave = async (id, url) => {
      if (!wave || waveOf === id) return
      waveOf = id
      seekLane.dataset.wave = "false"
      const drawn = await wave.show(url)
      if (waveOf === id) seekLane.dataset.wave = String(drawn)
    }
    const paintNeedle = () => {
      seekLane?.style.setProperty("--at", (a.duration ? 100 * a.currentTime / a.duration : 0) + "%")
    }

    let legacyNextMarkers = null
    this.handleEvent("player_markers", ({track_id, markers, wave: url}) => {
      if (!selection || (track_id != null && track_id !== selection.id)) return
      if (track_id != null) showWave(track_id, url)
      // An older server sends untagged markers immediately before its play_track reply.
      if (track_id == null && this.lastAdvanceToken === this.playToken) {
        legacyNextMarkers = markers
        return
      }
      this._markers = markers || []
      renderMarkers()
    })
    // "Mark now": the button (player or track page) dispatches this; we read the
    // live position and let the server persist it on the now-playing track. Ignore
    // it when nothing has loaded/played yet, so we never store a junk 0:00 cue.
    on(a, "beatgrid:add-marker", ({detail}) => {
      if (!canMarkSelection()) return
      if (detail?.track_id && detail.track_id !== selection.id) return
      const mark = {track_id: selection.id, ms: Math.round(a.currentTime * 1000)}
      // The track page marks entry, cue, voice or exit in one press.
      if (detail?.type) mark.type = detail.type
      this.pushEvent("add_marker", mark)
    })
    on(a, "beatgrid:seek", (e) => {
      if (a.duration) {
        a.currentTime = e.detail.ms / 1000
        syncMarkerControl()
      }
    })

    // Load + play a src. `atMs` (jump to a marker) wins; else a preview jumps
    // to the configured offset for long tracks; otherwise start at 0.
    const playSrc = (track, initialMarkers = []) => {
      if (selection?.id !== track.id) this._markers = initialMarkers
      legacyNextMarkers = null
      selection = track
      const {src, preview, at_ms: atMs} = track
      this.playToken++
      const token = this.playToken
      autoplayOnLoad = true
      this.lastAdvanceToken = null
      if (lane) lane.innerHTML = ""
      clearPendingStart()
      const start = () => {
        a.removeEventListener("loadedmetadata", start)
        if (token !== this.playToken) return
        this.loadingAudio = false
        renderMarkers()
        const durMs = (a.duration || 0) * 1000
        if (atMs != null) a.currentTime = atMs / 1000
        else a.currentTime = (preview && durMs >= minDur) ? offset / 1000 : 0
        // Volume is client-owned: it persists on this phx-update="ignore" <audio>
        // element and is only changed by the slider's input listener. Do NOT reset
        // it per load — that snapped the volume on every track change (live bug).
        a.playbackRate = 1
        syncMarkerControl()
        if (autoplayOnLoad) safePlay(a)
        a._pendingStart = null
      }
      const absoluteSrc = new URL(src, window.location.href).href
      this.loadingAudio = true
      syncMarkerControl()
      a._pendingStart = start
      if (!a.error && a.currentSrc === absoluteSrc && a.src === absoluteSrc && a.readyState >= 1) {
        start()
      } else {
        a.src = src
        a.load()
        a.addEventListener("loadedmetadata", start)
      }
    }

    // Only the selection whose ending requested the next song may accept the reply.
    const matchesAdvance = (token) =>
      selection?.set_id && this.lastAdvanceToken === this.playToken &&
      (token == null || token === this.playToken)

    this.handleEvent("play_track", ({id, src, set_id, after_token, at_ms}) => {
      if (!matchesAdvance(after_token)) return
      playSrc({id, src, at_ms, set_id: set_id ?? selection.set_id}, legacyNextMarkers || [])
    })
    this.handleEvent("player_set_finished", ({after_token}) => {
      if (matchesAdvance(after_token)) selection = {...selection, set_id: null}
    })

    const cancelAdvance = () => {
      if (this.lastAdvanceToken === this.playToken) {
        this.playToken++
        this.lastAdvanceToken = null
      }
    }
    const toggle = () => {
      if (!selection) return
      cancelAdvance()
      if (a.error) {
        playSrc(selection)
      } else if (this.loadingAudio) {
        autoplayOnLoad = !autoplayOnLoad
        if (!autoplayOnLoad) notifyPaused()
      } else if (a.paused) {
        safePlay(a)
      } else {
        a.pause()
      }
    }
    on(a, "beatgrid:toggle", toggle)

    on(a, "beatgrid:play", ({detail: {dispatcher, ...track}}) => {
      playbackTrigger = dispatcher
      // A cover can be highlighted by another tab. Toggle only this tab's matching audio.
      if (track.toggle_if_current && selection?.id === track.id && selection.src === track.src &&
          (!track.set_id || track.set_id === selection.set_id)) {
        toggle()
      } else {
        playSrc(track)
        this.pushEvent("now_playing", {id: track.id, set_id: track.set_id || null})
      }
    })

    const stop = () => {
      this.playToken++
      selection = null
      playbackTrigger = null
      setIcon(false)
      setPlaying(false)
      this.loadingAudio = false
      clearPendingStart()
      a.pause()
      a.removeAttribute("src")
      a.load()
      syncMarkerControl()
    }
    on(a, "beatgrid:stop", ({detail}) => {
      const close = detail?.dispatcher
      if (close && close === document.activeElement && byId("player-bar")?.contains(close)) {
        if (playbackTrigger?.isConnected) playbackTrigger.focus()
        if (document.activeElement === close) byId("workspace-content")?.focus({preventScroll: true})
      }
      stop()
    })

    const requestAdvance = () => {
      if (!selection?.set_id || this.lastAdvanceToken === this.playToken) return
      this.lastAdvanceToken = this.playToken
      this.pushEvent("track_ended", {
        track_id: selection.id, set_id: selection.set_id, play_token: this.playToken,
      })
    }

    // A new server process knows nothing about the record still playing here. An advance
    // it never answered is asked again.
    this.announce = () => {
      if (!selection) return
      const media = {track_id: selection.id, set_id: selection.set_id || null}
      this.pushEvent("now_playing", {id: selection.id, set_id: media.set_id})
      this.pushEvent(a.paused ? "playback_paused" : "playback_playing", media)
      if (a.ended && !this.loadingAudio) {
        this.lastAdvanceToken = null
        requestAdvance()
      }
    }

    // Body flag drives the now-playing disc spin (CSS), pause-aware + correct
    // for pages mounted mid-playback.
    on(a, "play", () => {
      if (!selection || a.paused) return
      setIcon(true)
      setPlaying(true)
      this.pushEvent("playback_playing", {track_id: selection.id, set_id: selection.set_id || null})
      window.dispatchEvent(new CustomEvent("beatgrid:playing", {detail: {source: "player-audio"}}))
    })
    on(a, "pause", () => {
      if (!a.paused || !selection) return
      setIcon(false)
      setPlaying(false)
      if (!this.loadingAudio) notifyPaused()
      window.dispatchEvent(new CustomEvent("beatgrid:paused"))
    })
    on(a, "ended", () => {
      if (!a.ended || this.loadingAudio || !selection) return
      setIcon(false)
      setPlaying(false)
      notifyPaused()
      window.dispatchEvent(new CustomEvent("beatgrid:paused"))
      requestAdvance()
    })
    on(a, "error", () => {
      if (!selection || !a.error) return
      clearPendingStart()
      this.loadingAudio = false
      syncMarkerControl()
      setIcon(false)
      setPlaying(false)
      notifyPaused()
      console.warn("Beatgrid media error", a.error)
    })

    on(a, "loadedmetadata", () => {
      const seek = byId("player-seek")
      const dur = byId("player-duration")
      if (seek) { seek.max = Math.floor(a.duration || 0); seek.value = 0 }
      if (dur) dur.textContent = fmt(a.duration)
    })
    on(a, "timeupdate", () => {
      const seek = byId("player-seek")
      const el = byId("player-elapsed")
      if (el) el.textContent = fmt(a.currentTime)
      paintNeedle()
      if (seek && document.activeElement !== seek) seek.value = Math.floor(a.currentTime)
      syncMarkerControl()
    })

    const seek = byId("player-seek")
    if (seek) on(seek, "input", () => {
      a.currentTime = Number(seek.value)
      paintNeedle()
      syncMarkerControl()
    })
    const vol = byId("player-volume")
    if (vol) on(vol, "input", () => { a.volume = Number(vol.value) / 100 })

    // WebKit may leave focus on the document after a pointer drag. Keep the
    // next arrow key on the slider the DJ just adjusted.
    for (const control of [seek, vol]) {
      if (control) on(control, "pointerup", event => {
        if (event.isPrimary && event.button === 0 && document.activeElement === document.body) {
          control.focus({preventScroll: true})
        }
      })
    }

    on(window, "beatgrid:playing", (e) => {
      if (e.detail.source === "player-audio") return
      cancelAdvance()
      autoplayOnLoad = false
      a.pause()
    })

    this.release = () => {
      lifetime.abort()
      stop()
      if (lane) lane.innerHTML = ""
      wave?.destroy()
    }
  },

  reconnected() {
    this.announce()
  },

  destroyed() {
    this.release()
  },
}
