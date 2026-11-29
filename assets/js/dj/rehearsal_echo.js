import {applyFilter, applyTone, createEq} from "./deck_mix.js"
import {connectEchoDelay, ECHO_FEEDBACK} from "./manual_echo.js"
import {createRecordSource} from "./record_source.js"

const probes = new WeakMap()

// DelayNode feedback can add a render quantum per repeat. Measure it off-air.
export function prepareEchoHistory(ctx) {
  if (probes.has(ctx)) return probes.get(ctx).ready
  const probe = {extra: 0}
  probes.set(ctx, probe)
  probe.ready = Promise.resolve().then(async () => {
    const Offline = globalThis.OfflineAudioContext ?? globalThis.webkitOfflineAudioContext
    if (!Offline || !ctx.sampleRate) return
    const frames = 512, offline = new Offline(1, frames * 4, ctx.sampleRate)
    const source = offline.createBufferSource()
    source.buffer = offline.createBuffer(1, 1, ctx.sampleRate)
    source.buffer.getChannelData(0)[0] = 1
    const rack = {echoSend: offline.createGain(), channel: offline.createGain(), feedback: offline.createGain()}
    rack.feedback.gain.value = ECHO_FEEDBACK
    connectEchoDelay(offline, rack, frames / ctx.sampleRate)
    source.connect(rack.echoSend)
    rack.channel.connect(offline.destination)
    source.start()
    const samples = (await offline.startRendering()).getChannelData(0)
    const first = samples.findIndex(x => x > .25)
    if (first < 0) return
    const second = samples.findIndex((x, i) => i >= first + frames - 1 && x > .25)
    if (second >= 0) probe.extra = Math.max(0, second - first - frames) / ctx.sampleRate
  }).catch(() => {})
  return probe.ready
}

export function echoHistorySeconds(ctx, mix) {
  if (!mix.echo) return 0
  const period = mix.echoDelay + (probes.get(ctx)?.extra ?? 0)
  return period * Math.max(0, Math.ceil(Math.log(.0001 / (mix.echo * .9)) / Math.log(ECHO_FEEDBACK)))
}

// Only music played before the preview is missing from its new delay line.
export function primeEcho(ctx, record, mix, earliest, projection) {
  const {at, offset, echo, buffer} = record
  if (!echo || offset <= earliest) return
  const delay = echo.delay.delayTime.value, rate = mix.rate
  if (!(delay > 0)) return
  const eq = createEq(ctx)
  applyFilter(eq, mix.filter, at, false)
  applyTone(eq, mix.tone, at, false)
  eq.toneTreble.connect(echo.channel)
  const voices = []
  record.clearHistory = () => {
    for (const {source, tap} of voices) {
      source.stop()
      source.disconnect()
      tap.disconnect()
    }
    for (const node of Object.values(eq)) node.disconnect()
  }
  const period = delay + (probes.get(ctx)?.extra ?? 0)
  let gain = echo.echoSend.gain.value, lag = delay
  while (gain > .0001) {
    const before = offset - lag * rate
    const wait = Math.max(0, (earliest - before) / rate)
    const start = at + wait, duration = Math.min(lag - wait, record.end - start)
    if (duration > 0) {
      const source = createRecordSource(ctx, buffer, mix, undefined, projection), tap = ctx.createGain()
      tap.gain.value = gain
      source.connect(tap)
      tap.connect(eq.hpf)
      voices.push({source, tap})
      source.start(start, Math.max(earliest, before), duration * rate)
    }
    lag += period
    gain *= echo.feedback.gain.value
  }
}
