import {FX_NAMES as NAMES, LAYER} from "../../assets/js/dj/fx_traits.js"

// The longest names a lane can put on the jog, as the booth joins them (fx_booth.js paintCaption).
const longest = (layer, count) => Object.keys(NAMES).filter(kind => LAYER[kind] === layer).map(kind => NAMES[kind])
  .sort((a, b) => b.length - a.length).slice(0, count).join(" + ")

// What must hold for an open decision panel: whole in the window and inside its own deck's pad
// bank, so never over a deck (transport, clocks) nor the overviews, and within reach of the
// control that opened it (a selector). Returns the list of problems found.
export function decisionPanelProblems(page, d, opener) {
  return page.evaluate(([d, opener]) => {
    const problems = []
    const box = selector => document.querySelector(selector).getBoundingClientRect()
    const panel = box(`#dj-pauta-decision-${d}`), bank = box(`#dj-padbank-${d}`), from = box(opener)
    const at = `${Math.round(panel.left)},${Math.round(panel.top)} ${Math.round(panel.width)}×${Math.round(panel.height)}`
    if (!(panel.width > 0 && panel.height > 0)) problems.push("the decision panel is not open")
    if (panel.left < 0 || panel.top < 0 || panel.right > innerWidth || panel.bottom > innerHeight) problems.push(`the decision panel leaves the window (${at})`)
    if (panel.left < bank.left - 0.5 || panel.top < bank.top - 0.5 || panel.right > bank.right + 0.5 || panel.bottom > bank.bottom + 0.5) {
      problems.push(`the decision panel leaves its deck's pad bank (${at})`)
    }
    for (const part of ["#dj-deck-a", "#dj-deck-b", "#dj-waves"]) {
      const other = box(part)
      if (panel.left < other.right && other.left < panel.right && panel.top < other.bottom && other.top < panel.bottom) {
        problems.push(`the decision panel covers ${part} (${at})`)
      }
    }
    const far = Math.hypot(from.left + from.width / 2 - panel.left - panel.width / 2, from.top + from.height / 2 - panel.top - panel.height / 2)
    if (far > 300) problems.push(`the decision panel opens ${Math.round(far)} px from its control`)
    return problems
  }, [d, opener])
}

// "Por que aqui?" answers a press over 24×24 px at least, however small its icon is drawn:
// the square is probed at its corners, from the button's right edge.
export function decisionOpenerProblems(page, d) {
  return page.evaluate(d => {
    const opener = document.querySelector(`#dj-pauta-${d} [data-decision-open]`), box = opener.getBoundingClientRect()
    const middle = box.top + box.height / 2
    const missed = [[box.right - 23.5, middle - 11.5], [box.right - 0.5, middle - 11.5], [box.right - 23.5, middle + 11.5], [box.right - 0.5, middle + 11.5]]
      .filter(([x, y]) => document.elementFromPoint(x, y)?.closest("[data-decision-open]") !== opener)
    return missed.map(([x, y]) => `a press at ${x},${y} misses “Por que aqui?” (drawn ${Math.round(box.width)}×${Math.round(box.height)} px)`)
  }, d)
}

// What must hold for a deck's effects bank at any width: nothing cut, nothing on top of
// something else, every text big enough and bright enough to read in a dark booth.
// Returns the list of problems found (empty when the bank is sound).
export function fxBankProblems(page, d) {
  return page.evaluate(([d, voiceNames, bandNames]) => {
    const problems = []
    const $ = selector => document.querySelector(selector)
    const box = el => el.getBoundingClientRect()
    const within = (inner, outer, slack = 0.5) => inner.left >= outer.left - slack && inner.right <= outer.right + slack &&
      inner.top >= outer.top - slack && inner.bottom <= outer.bottom + slack
    const shown = el => el && !el.hidden && getComputedStyle(el).visibility === "visible" && box(el).width > 0
    const luminance = colour => {
      const [r, g, b] = colour.match(/[\d.]+/g).slice(0, 3).map(v => {
        const c = Number(v) / 255
        return c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4
      })
      return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }
    const contrast = (a, b) => {
      const [hi, lo] = [luminance(a), luminance(b)].sort((x, y) => y - x)
      return (hi + 0.05) / (lo + 0.05)
    }
    const readable = (el, what, background) => {
      if (!shown(el) || !el.textContent.trim()) return
      const style = getComputedStyle(el), size = parseFloat(style.fontSize)
      if (size < 10) problems.push(`${what} is set at ${size}px`)
      const ratio = contrast(style.color, background)
      if (ratio < 4.5) problems.push(`${what} reads at ${ratio.toFixed(2)}:1 (${style.color} on ${background})`)
    }

    const bank = $(`#dj-padbank-${d}`), pauta = $(`#dj-pauta-${d}`), feed = $(`#dj-fxfeed-${d}`)
    const surface = getComputedStyle(bank).backgroundColor
    if (!within(box(pauta), box(bank))) problems.push("the pauta leaves the pad bank")

    // The feed: inside the bank, two lines at most, fully opaque while it shows, whole in its title.
    const feedStyle = getComputedStyle(feed), feedBox = box(feed)
    if (!within(feedBox, box(bank))) problems.push("the feed leaves the pad bank")
    if (feedStyle.opacity !== "1") problems.push(`the feed is at opacity ${feedStyle.opacity}`)
    if (feedBox.height > 2 * parseFloat(feedStyle.lineHeight) + 1) problems.push(`the feed is ${feedBox.height}px tall`)
    if (feed.dataset.show === "true") {
      readable(feed, "the feed", surface)
      const cut = feed.scrollHeight > feed.clientHeight + 1 || feed.scrollWidth > feed.clientWidth + 1
      if (cut && feed.title.replaceAll(" · ", "") !== feed.textContent.replaceAll("\n", "").replaceAll(" · ", "")) {
        problems.push("the feed is cut and its title does not hold the whole text")
      }
    } else if (feedStyle.visibility !== "hidden") {
      problems.push("a feed that left is still painted")
    }

    // The head: the next move on the left, what Auto played on the right, never over each other.
    const next = pauta.querySelector("[data-pauta-next]"), tally = pauta.querySelector(".booth-pauta-tally")
    const inspect = pauta.querySelector("[data-decision-open]")
    const overlaps = (a, b) => a.left < b.right - 0.5 && b.left < a.right - 0.5 &&
      a.top < b.bottom - 0.5 && b.top < a.bottom - 0.5
    for (const el of pauta.querySelectorAll(".booth-pauta-head span, .booth-pauta-head strong, .booth-pauta-name")) {
      readable(el, `the pauta's “${el.textContent.trim()}”`, surface)
    }
    for (const el of next.children) {
      if (!shown(next) || !el.textContent.trim()) continue
      const part = box(el)
      const lyric = el.hasAttribute("data-next-line")
      const cut = el.scrollWidth > el.clientWidth + 1
      if (!within(part, box(next), 1) || (cut && (!lyric || part.width < 40 || el.title !== el.textContent))) {
        problems.push(`“${el.textContent}” is cut in the next-move line`)
      }
      for (const control of [inspect, tally]) {
        if (shown(control) && overlaps(part, box(control))) problems.push(`“${el.textContent}” runs over ${control.getAttribute("aria-label") || control.innerText}`)
      }
    }

    // The chips: whole inside their lane, apart from each other, their name never cut.
    for (const lane of pauta.querySelectorAll(".booth-pauta-lane")) {
      const chips = [...lane.querySelectorAll(".booth-pauta-chip")]
      const laneBox = box(lane)
      const scrolls = lane.dataset.scroll === "true"
      const trackBox = scrolls ? {left: laneBox.left, right: Math.min(laneBox.right, laneBox.left + lane.clientWidth),
        top: laneBox.top - lane.scrollTop, bottom: laneBox.top - lane.scrollTop + lane.scrollHeight} : laneBox
      if (!within(laneBox, box(pauta), 1)) problems.push(`the ${lane.dataset.lane} lane leaves the pauta`)
      chips.forEach((chip, i) => {
        const chipBox = box(chip), title = chip.getAttribute("aria-label")
        if (!within(chipBox, trackBox)) problems.push(`${title}: the chip leaves its lane (${chipBox.left}–${chipBox.right} in ${laneBox.left}–${laneBox.right})`)
        const [label, beats, line] = chip.children
        for (const part of [label, beats]) {
          if (part.scrollWidth > part.clientWidth + 1) problems.push(`${title}: “${part.textContent}” is cut`)
        }
        const chipStyle = getComputedStyle(chip)
        const face = chipStyle.backgroundColor
        for (const part of [label, beats, line]) readable(part, `${title}: “${part.textContent}”`, face)
        if (box(line).height > 0 && !within(box(line), chipBox, 1)) problems.push(`${title}: its line leaves the chip`)
        for (const other of chips.slice(i + 1)) {
          const otherBox = box(other)
          const overlap = Math.min(chipBox.right, otherBox.right) - Math.max(chipBox.left, otherBox.left) > 1 &&
            Math.min(chipBox.bottom, otherBox.bottom) - Math.max(chipBox.top, otherBox.top) > 1
          if (overlap) problems.push(`${title} overlaps ${other.getAttribute("aria-label")}`)
        }
      })
    }
    const empty = pauta.querySelector("[data-pauta-empty]")
    if (shown(empty)) {
      readable(empty, "the empty pauta's reason", surface)
      if (!within(box(empty), box(pauta), 1)) problems.push("the empty pauta's reason leaves the pauta")
      if (empty.scrollHeight > empty.clientHeight + 1) problems.push("the empty pauta's reason is cut")
    }

    // A pad's label reads while it waits and through the whole time it sounds, whoever lit it.
    // The pad's own clock is stepped, never waited for: the 110 ms press feedback is not the claim.
    const ink = document.createElement("canvas").getContext("2d", {willReadFrequently: true})
    const solid = (colour, under) => { // any CSS colour (an animated one is oklab) over an opaque one, as rgb()
      ink.clearRect(0, 0, 1, 1)
      ink.fillStyle = colour
      ink.fillRect(0, 0, 1, 1)
      const [r, g, b, a] = ink.getImageData(0, 0, 1, 1).data, below = under.match(/[\d.]+/g).map(Number)
      return `rgb(${[r, g, b].map((v, i) => Math.round(v * a / 255 + below[i] * (1 - a / 255))).join(", ")})`
    }
    for (const pad of bank.querySelectorAll(".booth-throw")) {
      if (!shown(pad)) continue
      const was = {state: pad.dataset.state, origin: pad.dataset.origin, ring: pad.style.getPropertyValue("--throw-ring")}
      for (const [state, origin] of [["armed", "hand"], ["armed", "auto"], ["on", "hand"], ["on", "auto"]]) {
        pad.dataset.state = state
        pad.dataset.origin = origin
        pad.style.setProperty("--throw-ring", "2000ms")
        const moving = pad.getAnimations({subtree: true})
        for (const motion of moving) motion instanceof CSSTransition ? motion.finish() : motion.pause()
        let worst = Infinity
        for (let ms = 0; ms <= 2000; ms += 100) {
          for (const motion of moving) if (motion instanceof CSSAnimation) motion.currentTime = ms
          const style = getComputedStyle(pad), face = solid(style.backgroundColor, surface)
          worst = Math.min(worst, contrast(solid(style.color, face), face))
        }
        if (worst < 4.5) problems.push(`${pad.dataset.name} ${state} by ${origin} reads at ${worst.toFixed(2)}:1 at its worst`)
      }
      pad.dataset.state = was.state
      if (was.origin == null) delete pad.dataset.origin
      else pad.dataset.origin = was.origin
      if (was.ring) pad.style.setProperty("--throw-ring", was.ring)
      else pad.style.removeProperty("--throw-ring")
    }

    // The legenda no jog stays on the platter.
    const caption = $(`#dj-fxcaption-${d}`), jog = box($(`#dj-jog-${d}`))
    const onJog = plate => {
      if (!within(box(plate), jog)) problems.push(`“${plate.textContent}” leaves the jog (${Math.round(box(plate).width)}×${Math.round(box(plate).height)} px on a ${Math.round(jog.width)} px jog)`)
      if (parseFloat(getComputedStyle(plate).fontSize) < 10) problems.push(`“${plate.textContent}” on the jog is too small`)
    }
    for (const plate of caption.hidden ? [] : caption.children) if (!plate.hidden) onJog(plate)
    // So do the longest names it may have to hold: two band effects, alone and under a voice effect.
    if (jog.width > 0) {
      const [voice, band] = caption.children, kept = [caption.hidden, voice.hidden, voice.textContent, band.hidden, band.textContent]
      for (const [above, below] of [["", bandNames], [voiceNames, `+ ${bandNames}`]]) {
        caption.hidden = band.hidden = false
        voice.hidden = !above
        voice.textContent = above
        band.textContent = below
        for (const plate of caption.children) {
          if (plate.hidden) continue
          onJog(plate)
          if (plate.scrollWidth > plate.clientWidth + 1) problems.push(`“${plate.textContent}” is cut on the jog`)
        }
      }
      ;[caption.hidden, voice.hidden, voice.textContent, band.hidden, band.textContent] = kept
    }
    return problems
  }, [d, longest("voz", 1), longest("banda", 2)])
}
