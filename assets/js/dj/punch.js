// Each destination owns its compressor history. Only the knob setting is shared.
export function createPunch(ctx, initial = 0) {
  const input = ctx.createGain(), compressor = ctx.createDynamicsCompressor(), output = ctx.createGain()
  compressor.knee.value = 12
  compressor.ratio.value = 8
  compressor.attack.value = 0.004
  compressor.release.value = 0.24
  input.connect(compressor)
  compressor.connect(output)

  function set(value, smooth = true) {
    const amount = Math.min(1, Math.max(0, value))
    const drive = 1 + amount * 1.2
    const now = ctx.currentTime
    if (smooth) compressor.threshold.setTargetAtTime(-24 * amount, now, 0.05)
    else compressor.threshold.value = -24 * amount
    for (const [gain, target] of [[input.gain, drive], [output.gain, 1 / drive]]) {
      if (smooth) {
        const current = gain.value
        gain.cancelScheduledValues(now)
        gain.setValueAtTime(current, now)
        gain.exponentialRampToValueAtTime(target, now + 0.1)
      } else gain.value = target
    }
    return amount
  }
  set(initial, false)
  return {input, compressor, output, set}
}
