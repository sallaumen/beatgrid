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
export function primeEcho(ctx, record, mix, earliest, projection, clock = ctx) {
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
  const period = delay + (probes.get(clock)?.extra ?? 0)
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
  return voices
}

// Render only repeats born before the cue. Live pitch can change when the cue
// arrives, so collect these samples in record time during the headphone audition.
export async function renderEchoTail(ctx, plan, projection, wanted, punchPreroll) {
  const Offline = globalThis.OfflineAudioContext ?? globalThis.webkitOfflineAudioContext
  const mix = plan.mix.out
  if (!Offline || !mix.echo || !(mix.echoDelay > 0)) return null
  const sr = ctx.sampleRate, history = echoHistorySeconds(ctx, mix)
  // A privately chosen pitch starts its own grains at the beginning of the audition.
  const privatePitch = mix.rate !== 1 && !mix.vinyl && !projection
  const preroll = plan.mix.punch ? Math.min(punchPreroll, plan.outStart / mix.rate) : 0
  const lead = privatePitch ? plan.lead + preroll : Math.min(history, plan.exit / mix.rate)
  const offset = Math.max(0, plan.exit - lead * mix.rate)
  const before = Math.round(lead * sr)
  const after = Math.ceil(history * sr)
  if (!before || !after || !wanted()) return null
  const offline = new Offline(2, before + after, sr)
  const eq = createEq(offline)
  applyFilter(eq, mix.filter, 0, false)
  applyTone(eq, mix.tone, 0, false)
  const rack = {channel: offline.destination, echoSend: offline.createGain(), feedback: offline.createGain()}
  rack.feedback.gain.value = ECHO_FEEDBACK
  rack.echoSend.gain.value = mix.echo * .9
  rack.delay = connectEchoDelay(offline, rack, mix.echoDelay)
  eq.toneTreble.connect(rack.echoSend)
  const source = createRecordSource(offline, plan.outgoing, mix, undefined, projection)
  source.connect(eq.hpf)
  source.start(0, offset, lead * mix.rate)
  if (privatePitch) {
    const record = {at: 0, offset, buffer: plan.outgoing, echo: rack, end: (before + after) / sr}
    const voices = primeEcho(offline, record, mix, 0, projection, ctx)
    for (const {source: tap} of voices ?? []) await tap.renderAhead?.(wanted)
  }
  // Filter state after the cut belongs to the deck's new send.
  rack.echoSend.gain.setValueAtTime(0, before / sr)
  await source.renderAhead?.(wanted)
  if (!wanted()) return null
  const rendered = await offline.startRendering()
  if (!wanted()) return null
  const tail = ctx.createBuffer(2, after, sr)
  for (let ch = 0; ch < 2; ch++) tail.getChannelData(ch).set(rendered.getChannelData(ch).subarray(before))
  return tail
}
