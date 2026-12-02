// Mute only the final hardware output. The booth can still measure and route a real program mix.
export function muteSpeakers() {
  window.__toSpeakers = 0
  const mutes = new WeakMap()
  const connect = AudioNode.prototype.connect
  AudioNode.prototype.connect = function (target, ...rest) {
    if (!(target instanceof AudioDestinationNode)) return connect.call(this, target, ...rest)
    window.__toSpeakers++
    if (!mutes.has(target)) {
      const mute = target.context.createGain()
      mute.gain.value = 0
      connect.call(mute, target)
      mutes.set(target, mute)
    }
    return connect.call(this, mutes.get(target), ...rest)
  }
}
