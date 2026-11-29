export const ECHO_FEEDBACK = 0.6

export function connectEchoDelay(ctx, rack, seconds) {
  const delay = ctx.createDelay(2)
  delay.delayTime.value = seconds
  rack.echoSend.connect(delay)
  delay.connect(rack.feedback)
  rack.feedback.connect(delay)
  delay.connect(rack.channel)
  return delay
}

export function pendingEchoAttack(rack, now) {
  const attack = rack.echoAttack
  return attack && now < attack.start + .1 ? attack : null
}

function hold(param, now) {
  const value = param.value
  param.cancelScheduledValues(now)
  param.setValueAtTime(value, now)
}

export function releaseEchoTail(rack, now) {
  if (rack.echoTailUntil !== Infinity && rack.echoSend.gain.value < 0.0001) return
  const feedback = Math.max(0.01, Math.min(rack.feedback.gain.value, 0.99))
  const repeats = Math.ceil(Math.log(0.0001) / Math.log(feedback))
  rack.echoTailUntil = now + 0.2 + repeats * rack.delay.delayTime.value
}

export function setManualEcho(rack, amount, now, initial = false) {
  const send = amount * .9
  const gain = rack.channel.gain
  const feedback = Math.min(rack.feedback.gain.value, 0.99)
  const sum = 1 + send / (1 - feedback)
  const fresh = (rack.echoTailUntil ?? 0) <= now && rack.echoSend.gain.value < .0001
  if (send) rack.echoTailUntil = Infinity
  else releaseEchoTail(rack, now)
  if (initial) {
    rack.echoSend.gain.value = send
    gain.value = 1 / sum
    return
  }
  hold(rack.echoSend.gain, now)
  rack.echoSend.gain.setTargetAtTime(send, now, .02)
  const delay = rack.delay.delayTime.value
  const current = gain.value
  const attack = pendingEchoAttack(rack, now)
  const reserved = attack ? Math.min(current, attack.gain) : current
  hold(gain, now)
  if (1 / sum <= reserved) {
    const start = fresh ? now + Math.max(0, delay - 0.1) : now
    rack.echoAttack = send > 0 ? {start, gain: 1 / sum} : null
    gain.setTargetAtTime(1 / sum, start, 0.02)
    return
  }
  // A short throw can close at unity before its first repeat reaches the channel.
  if (reserved < current) gain.setTargetAtTime(reserved, Math.max(now, attack.start), 0.02)
  // Old repeats survive a lower send. Give back their headroom one tap at a time.
  let when = now + delay + 0.1 // allow the 20 ms send ramp to settle
  gain.setValueAtTime(reserved, when)
  for (let tail = (1 / reserved - sum) * feedback; tail > 0.001; tail *= feedback) {
    when += delay
    gain.linearRampToValueAtTime(1 / (sum + tail), when)
  }
  gain.linearRampToValueAtTime(1 / sum, when + delay)
}
