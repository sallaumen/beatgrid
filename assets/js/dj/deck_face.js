// The face of one deck: its transport, cue, pitch, pads, loop strip, vinyl label, marker
// ticks and lyric list. The engine owns the sound and the clock; the face turns gestures
// into engine calls and paints what the engine reports. Mount one per deck.
import {paintDeckStatus, paintLoopRegion, paintPitchWait, paintTempoTarget, syncFeedback} from "./deck_status.js"
import {HOT_CUE_PADS, hotCues} from "./hot_cues.js"
import {wireJogDrag} from "./jog_drag.js"
import {mountLoopControls} from "./loop_controls.js"
import {lineSpans} from "./lyrics_lane.js"
import {foldLyrics, followLyricRow, markLyricsToggle} from "./lyrics_motion.js"
import {fmt, paintText} from "./paint.js"

const MARKER_COLORS = {cue: "#ffb020", intro: "#5ad1a0", outro: "#ff5d6c", vocal: "#a594f5"}
const EMPTY_LABEL = "linear-gradient(135deg,#1a1c24,#0e0f15)"
const VINYL_SECONDS_PER_TURN = 1.8

// Hide superseded analysis on both waveforms, keeping the actual cues intact.
function visibleMarkers({markers = [], opening}) {
  if (!opening) return markers
  return markers.filter(marker => marker.type !== "intro" || marker.source !== "auto" ||
    (opening.confidence === "review" && marker.ms === opening.suggested_ms))
}

export function mountDeckFace({doc, d, engine, accent, reducedMotion, track, markCue, log, notice}) {
  const find = name => doc.getElementById(`dj-${name}-${d}`)
  const deck = engine.decks[d], other = engine.decks[d === "a" ? "b" : "a"], name = d.toUpperCase()
  const events = new AbortController(), {signal} = events
  const on = (element, type, run) => element.addEventListener(type, run, {signal})
  const status = find("media-status"), pitchWait = find("pitch-wait")
  const pads = Array.from({length: HOT_CUE_PADS}, (_, i) => ({
    n: i + 1, button: doc.getElementById(`dj-pad-${d}-${i + 1}`), label: doc.getElementById(`dj-padlab-${d}-${i + 1}`)
  }))
  const loops = mountLoopControls({doc, engine, d, notice})
  const releaseJog = wireJogDrag(find("jog"), engine, d)
  let wasAudible = false

  const ratePercent = () => `${((deck.baseRate - 1) * 100).toFixed(1)}%`

  // 0..1 covers 0.80..1.20 of the record's speed.
  function pitch(position, midiStep = 0) {
    engine.setRate(d, 0.8 + position * 0.4, midiStep * 0.4)
    find("pitchlab").textContent = ratePercent()
  }

  function sync() {
    const matched = engine.sync(d)
    if (!(deck.bpm > 0 && other.bpm > 0)) return notice("O SYNC precisa de uma faixa com BPM em cada deck.")
    const message = syncFeedback(deck, other, matched)
    if (matched) log(message)
    else notice(message)
  }

  function wireCue() {
    const button = find("cue")
    let down = false
    const press = () => {
      if (!down) engine.cueButton(d, true)
      down = true
    }
    const release = () => {
      if (down) engine.cueButton(d, false)
      down = false
    }
    on(button, "pointerdown", event => {
      if (event.button !== 0) return
      // WebKit blurs a keyboard-focused button on mouse down, releasing Cue immediately.
      if (doc.activeElement === button) event.preventDefault()
      button.setPointerCapture(event.pointerId)
      press()
    })
    for (const type of ["pointerup", "pointercancel", "lostpointercapture", "blur"]) on(button, type, release)
    on(button, "keydown", event => {
      if (event.key !== " " && event.key !== "Enter") return
      event.preventDefault()
      if (!event.repeat) press()
    })
    on(button, "keyup", event => {
      if (event.key !== " " && event.key !== "Enter") return
      event.preventDefault()
      release()
    })
    // A click with no pointer behind it (assistive technology) is one tap.
    on(button, "click", event => {
      if (event.detail === 0) { press(); release() }
    })
  }

  on(find("play"), "click", () => engine.playPause(d))
  on(find("pfl"), "click", () => engine.togglePfl(d))
  wireCue()
  on(find("sync"), "click", sync)
  on(find("pitch"), "input", event => pitch(Number(event.target.value) / 100))
  on(find("level"), "input", event => engine.setDeckLevel(d, Number(event.target.value) / 100))
  // Lyric lines are server-rendered inside the deck face; a click cues a stopped deck.
  on(find("deck"), "click", event => {
    const toggle = event.target.closest(".booth-deck-lyrics > summary")
    if (toggle?.parentElement.open) {
      event.preventDefault()
      foldLyrics(toggle.parentElement)
    }
    const line = event.target.closest("[data-lyric-ms]")
    if (!line) return
    if (deck.audible()) return notice(`Deck ${name} no ar: a letra só posiciona um deck parado.`)
    engine.cueTo(d, Number(line.dataset.lyricMs))
  })
  // Escape folds the open list and hands focus back to its toggle.
  on(find("deck"), "keydown", event => {
    const list = event.key === "Escape" && event.target.closest?.(".booth-deck-lyrics[open]")
    if (!list) return
    event.preventDefault()
    list.open = false
    list.querySelector("summary").focus({preventScroll: true})
  })
  for (const {button} of pads) on(button, "click", () => {
    if (button.dataset.ms) engine.cueTo(d, Number(button.dataset.ms))
  })
  // Marcar: a new cue where the needle stands, saved on the track (and on its pads).
  on(find("markcue"), "click", () => {
    if (!track() || deck.trackId == null) return
    markCue(Math.round((engine.scratchPosSec(d) ?? deck.platterTime()) * 1000))
  })
  on(find("vinil"), "click", event => {
    const vinyl = event.currentTarget.dataset.on !== "true"
    event.currentTarget.dataset.on = String(vinyl)
    engine.setVinylMode(d, vinyl)
    log(vinyl ? `vinil ligado no deck ${name}` : `vinil desligado no deck ${name}`)
  })

  function paintPad({n, button, label}, cue) {
    button.disabled = !cue
    if (cue) button.dataset.ms = cue.ms
    else delete button.dataset.ms
    button.style.borderColor = cue ? "#ffb02055" : ""
    button.style.color = cue ? "#ffb020" : ""
    label.textContent = cue ? cue.label || fmt(cue.ms) : "—"
    button.title = cue ? `Hot cue ${n} · ${label.textContent}` : `Hot cue ${n}`
  }

  // The label on the platter: album art if trusted, else initials on the artist's
  // gradient, like every other cover in the app.
  function paintLabel(record) {
    const face = find("vinyl-face"), image = find("vinyl-img")
    if (!record) {
      face.textContent = ""
      face.style.background = EMPTY_LABEL
    } else {
      face.textContent = record.initials || "♪"
      if (record.art_a && record.art_b) face.style.background = `linear-gradient(135deg,${record.art_a},${record.art_b})`
    }
    if (record?.cover) {
      image.onerror = () => (image.style.display = "none")
      image.src = record.cover
      image.style.display = "block"
    } else {
      image.removeAttribute("src")
      image.style.display = "none"
    }
  }

  function paintOpening({opening: point, launchMs, recording_id, id}) {
    const link = find("opening")
    link.hidden = !point
    if (!point) return
    const planned = launchMs !== point.start_ms
    link.textContent = planned ? `Entrada · ${(launchMs / 1000).toLocaleString("pt-BR")} s` : point.summary
    link.title = (planned ? "Ponto desta carga." : point.description) + " Ajustar entrada na ficha."
    link.href = `/track/${recording_id || id}#track-markers`
    link.dataset.review = String(!planned && point.confidence === "review")
  }

  function paintTicks({opening: point, launchMs, lyrics}, markers, durMs) {
    const strip = find("marks")
    const add = (css, className) => {
      const tick = doc.createElement("div")
      if (className) tick.className = className
      tick.style.cssText = css
      strip.appendChild(tick)
      return tick
    }
    const at = ms => `${(ms / durMs) * 100}%`
    strip.innerHTML = ""
    if (!durMs) return
    if (point && launchMs > 0 && launchMs < durMs) add(`width: ${at(launchMs)}`, "dj-opening-region")
    for (const marker of markers) {
      if (marker.ms < 0 || marker.ms >= durMs) continue
      const tick = add(`position:absolute;top:0;bottom:0;left:${at(marker.ms)};` +
        `width:2px;background:${MARKER_COLORS[marker.type] || MARKER_COLORS.cue}`)
      if (marker.type === "intro" && point?.confidence === "review" && marker.ms === point.suggested_ms) {
        tick.style.background = "none"
        tick.style.borderLeft = "2px dashed var(--amber)"
      }
    }
    // Where the voice is: each sung span as a faint bar under the cue ticks.
    for (const {fromMs, toMs} of lineSpans(lyrics, durMs)) {
      if (fromMs < 0 || fromMs >= durMs) continue
      add(`position:absolute;bottom:0;height:3px;left:${at(fromMs)};` +
        `width:max(1px, ${at(toMs - fromMs)});background:var(--color-ink-faint)`)
    }
  }

  function markers(record) {
    record.visibleMarkers = visibleMarkers(record)
    const seconds = deck.el.duration
    const durMs = Number.isFinite(seconds) ? seconds * 1000 : 0
    paintOpening(record)
    paintTicks(record, record.visibleMarkers, durMs)
    const cues = hotCues(record.markers, durMs)
    for (const pad of pads) paintPad(pad, cues[pad.n - 1])
  }

  // The lyric list is a stopped-deck tool: it marks the line under the needle, keeps it
  // in view, and folds away when the deck goes on air so it never covers the countdown.
  // LiveView patches drop aria-current, so read the DOM.
  function followLyrics(seconds, audible) {
    const list = find("lyrics")
    const started = audible && !wasAudible
    wasAudible = audible
    if (!list) return
    if (started && list.open) {
      if (list.contains(doc.activeElement)) list.querySelector("summary").focus({preventScroll: true})
      foldLyrics(list)
      markLyricsToggle(list)
      log(`Deck ${name} no ar: letra recolhida.`)
    }
    if (!list.open) return
    let current = null
    for (const line of list.querySelectorAll("[data-lyric-ms]")) {
      if (Number(line.dataset.lyricMs) > seconds * 1000) break
      current = line
    }
    const marked = list.querySelector("[aria-current]")
    if (marked === current) return
    marked?.removeAttribute("aria-current")
    if (!current) return
    current.setAttribute("aria-current", "true")
    followLyricRow(current, marked)
  }

  return {
    pitch, sync, markers, followLyrics,
    loaded(record) {
      loops.loaded(true)
      find("markcue").disabled = false
      paintLabel(record)
      markers(record)
      find("jogbpm").textContent = record.bpm ? `${Math.round(record.bpm)}` : ""
      find("pitch").value = 50
      find("pitchlab").textContent = "0.0%"
    },
    cleared() {
      find("opening").hidden = true
      loops.loaded(false)
      find("markcue").disabled = true
      paintLabel(null)
      find("marks").innerHTML = ""
      for (const pad of pads) paintPad(pad, null)
      find("jogbpm").textContent = ""
    },
    lyricsArrived() { markLyricsToggle(find("lyrics")) },
    durationChanged(record) {
      if (record) markers(record)
      paintLoopRegion(find("loopregion"), deck)
    },
    loopChanged() {
      loops.sync()
      paintLoopRegion(find("loopregion"), deck)
    },
    // The engine recalled a mix, or reset the chain (which leaves the speed alone).
    showMix({level, vinyl, rate}) {
      find("level").value = Math.round(level * 100)
      find("vinil").dataset.on = String(vinyl)
      if (rate != null) find("pitch").value = (rate - 0.8) * 250
    },
    // One frame. Returns the needle in ms, for whoever draws over the same platter.
    paint() {
      const record = track()
      const durMs = deck.el.duration ? deck.el.duration * 1000 : record?.duration_ms || 0
      // The scratch read-head while scratching, so label and clock turn with the hand.
      const scratch = engine.scratchPosSec(d)
      paintDeckStatus(status, deck, scratch)
      paintPitchWait(pitchWait, deck)
      const seconds = scratch ?? deck.platterTime(), ms = seconds * 1000
      paintText(find("el"), fmt(ms))
      paintText(find("rem"), `−${fmt(Math.max(durMs - ms, 0))}`)
      if (record?.bpm) paintText(find("jogbpm"), (record.bpm * deck.playbackRate).toFixed(1))
      paintTempoTarget(find("target"), deck, other)
      loops.paint(ms)
      find("jogring").style.background =
        `conic-gradient(${accent} ${durMs ? (ms / durMs) * 360 : 0}deg, rgba(255,255,255,.06) 0deg)`
      if (!reducedMotion.matches) {
        find("vinyl").style.transform = `translate(-50%,-50%) rotate(${((seconds / VINYL_SECONDS_PER_TURN) * 360) % 360}deg)`
      }
      const cue = find("cue"), held = String(!!deck.cueState)
      if (cue.ariaPressed !== held) cue.ariaPressed = held
      // Play latches a Cue preview. Pause only becomes available after that handoff.
      const play = find("play"), playing = deck.audible() && deck.cueState !== "preview"
      if (play.ariaPressed !== String(playing)) {
        play.ariaPressed = String(playing)
        const icon = find("playicon")
        icon.classList.toggle("hero-play-solid", !playing)
        icon.classList.toggle("hero-pause-solid", playing)
      }
      // The fader follows the real rate: SYNC from any hand must never leave it lying.
      paintText(find("pitchlab"), ratePercent())
      const fader = find("pitch"), position = ((deck.baseRate - 0.8) / 0.4) * 100
      if (Math.abs(fader.valueAsNumber - position) > 0.125) fader.value = position
      return ms
    },
    destroy() {
      events.abort()
      loops.destroy()
      releaseJog()
    }
  }
}
