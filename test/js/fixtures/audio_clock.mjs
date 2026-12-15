// AudioScheduledSourceNode endings follow the audio context, independent of page timers.
export function audioClock(ctx) {
  const markers = new Set()
  ctx.createConstantSource = () => ({
    offset: {value: 1}, connect() {}, disconnect() { markers.delete(this) },
    start() { markers.add(this) }, stop(when = ctx.currentTime) { this.end = when },
  })
  return ms => {
    ctx.currentTime += ms / 1000
    for (const marker of markers) if (marker.end - ctx.currentTime < 1 / ctx.sampleRate) {
      markers.delete(marker)
      marker.onended?.()
    }
  }
}
