// Run the recalled effect muted so its history is ready when the saved beat arrives.
export function stageEffectSwitch(ctx, live, next, adopt, disposeLive, disposeNext) {
  let at = null, finished = false
  const edge = .008
  next.gain.value = 0
  function cancel() {
    if (finished || at === null) return null
    const when = at
    at = null
    for (const [gate, value] of [[live, 1], [next, 0]]) {
      gate.gain.cancelScheduledValues(when)
      gate.gain.setValueAtTime(value, ctx.currentTime)
    }
    return when
  }
  return {
    cancel,
    schedule(when) {
      at = when
      live.gain.setValueAtTime(1, when)
      live.gain.linearRampToValueAtTime(0, when + edge)
      next.gain.setValueAtTime(0, when)
      next.gain.linearRampToValueAtTime(1, when + edge)
      return when + edge
    },
    commit() {
      if (finished) return
      finished = true
      adopt()
      setTimeout(disposeLive, Math.max(0, at + edge - ctx.currentTime) * 1000)
    },
    discard() {
      if (finished) return
      cancel()
      finished = true
      disposeNext()
    }
  }
}
