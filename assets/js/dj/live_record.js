import {createRecordRenderer} from "./record_source.js"

// The audible recording owns both the clock and the samples. A new bend can
// replace queued blocks, never the block coming out of the speakers.
export function startLiveRecord(ctx, input, buffer, offset, mix, onEnd, onFailure, fadeIn = 0, start = ctx.currentTime, saved, staged = false) {
  const output = ctx.createGain()
  output.connect(input)
  const sr = buffer.sampleRate
  let fadeAt = start
  if (fadeIn) {
    // A fractional buffer offset can start one sample before the timed ramp.
    output.gain.value = 0
  }
  const blocks = []
  const idleVoices = staged ? new Set() : null
  let pending = staged
  let silenceTail = null
  let direct = null, renderer = null, closed = false, lastBend = -Infinity
  let next = {when: start, frame: Math.round(offset * sr), rate: mix.rate, previous: null}
  const floor = saved?.first ?? Math.round(offset * sr)
  let runOrigin, renderEnd = buffer.length, skip = 0
  if (saved) {
    skip = saved.skip
    renderEnd = saved.end
    renderer = createRecordRenderer(ctx, buffer, saved.first, renderEnd)
    next = {when: start - skip / sr, frame: saved.frame, rate: mix.rate, previous: saved.previous}
  }

  function dispose(voice, stop = false) {
    voice.onended = null
    const idle = idleVoices?.delete(voice)
    if (stop && !idle) voice.stop()
    voice.disconnect()
  }

  function audibleSegment(time) {
    if (direct && time < direct.until) return direct
    return blocks.findLast(b => b.when <= time) ?? blocks[0]
  }

  function position(time = ctx.currentTime) {
    const part = audibleSegment(time)
    if (!part) return next.frame / sr
    return Math.min(buffer.duration, part.offset + Math.max(0, time - part.when) * part.rate)
  }

  function clockAt(seconds) {
    const part = blocks.findLast(block => block.offset <= seconds) ?? direct
    if (!part || seconds < part.offset || seconds > buffer.duration) return null
    return part.when + (seconds - part.offset) / part.rate
  }

  function queue() {
    if (!renderer) renderer = createRecordRenderer(ctx, buffer, floor, buffer.length)
    // Keep the full 960 ms runway of the rehearsal when steady. While the
    // wheel moves, precompute 240 ms and replace only its unplayed blocks.
    const grains = ctx.currentTime - lastBend < 0.24 ? 6 : 24
    const horizon = (pending ? start : ctx.currentTime) + (2 * grains * renderer.hop - skip) / sr
    while (!closed && next.when < horizon - 1e-8 && next.frame < buffer.length) {
      const {when, frame, rate, previous} = next
      if (runOrigin?.rate !== rate) runOrigin = {frame, rate, previous}
      if (frame >= renderEnd - rate / 2 && renderEnd < buffer.length) {
        // A rescue may let the deck run beyond the outgoing audio heard privately.
        renderEnd = buffer.length
        renderer = createRecordRenderer(ctx, buffer, saved.first, renderEnd)
      }
      const frames = Math.max(1, Math.min(grains * renderer.hop, Math.round((renderEnd - frame) / rate)))
      const splices = []
      const rendered = renderer.render(frame, rate, previous, frames, splices)
      const voice = ctx.createBufferSource()
      const block = {...next, offset: frame / sr, frames, splices, voice}
      voice.buffer = rendered.block
      voice.connect(output)
      next = {when: when + frames / sr, frame: Math.min(buffer.length, frame + frames * rate),
        previous: rendered.previous, rate}
      voice.onended = () => {
        dispose(voice)
        const index = blocks.indexOf(block)
        if (index < 0) return
        blocks.splice(index, 1)
        try { queue() } catch { onFailure(); return }
        if (!closed && !blocks.length) onEnd()
      }
      if (pending) idleVoices.add(voice)
      else {
        const audibleAt = saved ? Math.max(when + skip / sr, ctx.currentTime) : when
        try { voice.start(audibleAt, Math.max(0, audibleAt - when)) } catch (error) { dispose(voice); throw error }
      }
      skip = 0
      blocks.push(block)
    }
  }

  function grainCursor(rate, earliestFrame) {
    if (closed || pending || mix.vinyl || runOrigin?.rate !== rate) return null
    // A future cue can start from the queued audio. A nearby cue may need the
    // beginning of this tempo run to reconstruct the echo already ringing.
    const recent = [next, ...blocks.slice().reverse()].find(part => part.rate === rate &&
      part.frame >= runOrigin.frame && part.frame <= earliestFrame)
    const {frame, previous} = recent ?? runOrigin
    return {floor, frame, previous}
  }

  function setRate(rate) {
    if (closed) return
    const now = ctx.currentTime
    if (direct && mix.vinyl) {
      if (direct.rate === rate) return
      const when = Math.max(now, direct.when) // A queued voice still holds its first sample.
      direct.offset = position(when)
      direct.when = when
      direct.rate = rate
      // The buffer start rounds to a sample, but playbackRate is sampled at block boundaries.
      direct.voice.playbackRate.setValueAtTime(rate, now)
      return
    }
    // Leave two render quanta for Web Audio to accept a new scheduling command.
    const earliest = now + 256 / ctx.sampleRate
    if (direct?.until === Infinity) {
      if (rate === direct.rate || position(earliest) >= buffer.duration) return
      const frame = position(earliest) * sr
      renderer = createRecordRenderer(ctx, buffer, floor, buffer.length)
      next = {when: earliest, frame, rate, previous: Math.round(frame) - renderer.hop}
      direct.until = earliest
      direct.voice.stop(earliest)
    } else {
      // Cut on a grain boundary inside the long scheduled buffer. Its prior
      // splice belongs to the actual outgoing sound, including after reversal.
      const hop = renderer.hop
      let index = blocks.findIndex(b => b.when + b.frames / sr > earliest)
      if (index < 0) return
      let block = blocks[index]
      let samples = Math.max(0, Math.ceil((earliest - block.when) * sr / hop)) * hop
      if (samples >= block.frames) {
        block = blocks[++index]
        if (!block) return
        samples = 0
      }
      if (block.rate === rate && next.rate === rate) return
      const when = block.when + samples / sr
      const previous = samples ? block.splices[samples / hop - 1] : block.previous
      next = {when, frame: block.frame + samples * block.rate, previous, rate}
      if (samples) {
        block.frames = samples
        block.voice.stop(when)
        index++
      }
      for (const future of blocks.splice(index)) dispose(future.voice, true)
    }
    lastBend = now
    queue()
  }

  if (mix.vinyl || mix.rate === 1) {
    const voice = ctx.createBufferSource()
    direct = {voice, when: start, offset, rate: mix.rate, until: Infinity}
    voice.buffer = buffer
    voice.playbackRate.value = mix.rate
    voice.connect(output)
    voice.onended = () => {
      if (closed || direct?.voice !== voice) return
      const finished = direct.until === Infinity
      if (finished) { next.frame = buffer.length; next.rate = direct.rate }
      dispose(voice)
      direct = null
      if (finished) onEnd()
    }
    if (pending) idleVoices.add(voice)
    else voice.start(start, offset)
  } else {
    try { queue() } catch (error) { stop(); throw error }
  }
  function fadeFrom(when) {
    fadeAt = when
    if (!fadeIn) return
    output.gain.setValueAtTime(0, fadeAt)
    output.gain.linearRampToValueAtTime(1, fadeAt + fadeIn)
  }
  if (!pending) fadeFrom(Math.max(start, ctx.currentTime))

  // Both records are built before either voice is started. Only the record
  // already on air advances during preparation; the receiver keeps its cue.
  function launch(when, head = offset) {
    if (!pending || closed) throw Error("Record is not prepared")
    const shift = when - start - (head - offset) / mix.rate
    if (direct) {
      direct.when = when
      direct.offset = head
      direct.voice.start(when, head)
      idleVoices.delete(direct.voice)
    } else {
      if (next.when + shift <= when) throw Error("Prepared record has expired")
      for (const block of [...blocks]) {
        block.when += shift
        const at = Math.max(when, block.when)
        if (at >= block.when + block.frames / sr) {
          blocks.splice(blocks.indexOf(block), 1)
          dispose(block.voice)
          continue
        }
        block.voice.start(at, at - block.when)
        idleVoices.delete(block.voice)
      }
    }
    next.when += shift
    pending = false
    fadeFrom(when)
  }

  function fadeOut(when, fade) {
    const level = fadeIn ? Math.max(0, Math.min(1, (when - fadeAt) / fadeIn)) : 1
    output.gain.cancelScheduledValues(when)
    output.gain.setValueAtTime(level, when)
    output.gain.linearRampToValueAtTime(0, when + fade)
    return () => {
      if (closed) return
      output.gain.cancelScheduledValues(when)
      if (level < 1) {
        output.gain.setValueAtTime(level, when)
        output.gain.linearRampToValueAtTime(1, fadeAt + fadeIn)
      }
    }
  }

  function stop(fade = 0, finished, when = ctx.currentTime) {
    if (closed) {
      if (!fade) silenceTail?.()
      return
    }
    closed = true
    const voices = new Set(blocks.splice(0).map(block => block.voice))
    if (direct) voices.add(direct.voice)
    function finish() {
      silenceTail = null
      output.disconnect()
      finished?.()
    }
    function detach(voice, immediate) {
      dispose(voice, immediate)
      voices.delete(voice)
      if (!voices.size) finish()
    }
    if (!voices.size) return finish()
    const silence = () => { for (const voice of voices) detach(voice, true) }
    if (!fade) return silence()

    const until = when + fade
    fadeOut(when, fade)
    silenceTail = silence
    for (const voice of voices) {
      voice.onended = () => detach(voice, false)
      voice.stop(until)
    }
  }
  // A tempo change waits for the next grain. A voice that replaces this one starts from it.
  const targetRate = () => direct && (mix.vinyl || direct.until === Infinity) ? direct.rate : next.rate
  return {position, clockAt, targetRate, rate: () => audibleSegment(ctx.currentTime)?.rate ?? next.rate,
    grainCursor, setRate, stop, launch, fadeOut, get fadeAt() { return fadeAt }}
}
