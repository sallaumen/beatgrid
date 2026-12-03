import assert from "node:assert/strict"

// Feed the same tone through the regular deck inputs, changing only the number and polarity
// of its channels. The fixture mutes the hardware after the master meter.
export async function checkStereoLevels(page) {
  await page.waitForFunction(() => window.__djEngine)
  const readings = await page.evaluate(async () => {
    const engine = window.__djEngine, ctx = engine.ctx
    await ctx.resume()
    const previous = engine.snapshot().xfadePos
    const readings = {}
    try {
      for (const deck of ["a", "b"]) {
        engine.setCrossfader(deck === "a" ? 0 : 1)
        const scenarios = {silence: [0, 0], inPhase: [1, 1], opposite: [1, -1], left: [1, 0], right: [0, 1], mono: [1]}
        readings[deck] = {}
        for (const [name, channels] of Object.entries(scenarios)) {
          const buffer = ctx.createBuffer(channels.length, 256, ctx.sampleRate)
          for (const [index, gain] of channels.entries()) {
            const samples = buffer.getChannelData(index)
            for (let i = 0; i < samples.length; i++) samples[i] = gain * 0.2 * Math.sin(i * 2 * Math.PI / 64)
          }
          const source = ctx.createBufferSource()
          source.buffer = buffer
          source.loop = true
          source.connect(engine.decks[deck].input)
          source.start()
          try {
            // Let the filters, crossfader and analyser settle on the rendering clock.
            const ready = ctx.currentTime + 0.12
            const timeout = performance.now() + 10_000
            while (ctx.currentTime < ready) {
              if (performance.now() > timeout) throw new Error("Audio clock stopped during the VU check")
              await new Promise(resolve => setTimeout(resolve, 20))
            }
            readings[deck][name] = engine.levels()
          } finally {
            source.stop()
            source.disconnect()
          }
        }
      }
    } finally {
      engine.setCrossfader(previous)
    }
    return readings
  })

  for (const [deck, sample] of Object.entries(readings)) {
    for (const meter of [deck, "master"]) {
      const reference = sample.inPhase[meter]
      assert.ok(reference > 0.05, `${deck} → ${meter}: in-phase RMS ${reference}`)
      assert.ok(sample.silence[meter] < 0.001, `${deck} → ${meter}: silence ${sample.silence[meter]}`)
      for (const [name, expectedDb] of Object.entries({opposite: 0, left: -3.01, right: -3.01, mono: 0})) {
        const db = 20 * Math.log10(sample[name][meter] / reference)
        assert.ok(Math.abs(db - expectedDb) < 0.5, `${deck} → ${meter}, ${name}: ${db} dB relative to in-phase, expected ${expectedDb} dB`)
      }
    }
    const idle = deck === "a" ? "b" : "a"
    assert.ok(sample.inPhase[idle] < 0.001, `playing deck ${deck} lights up the idle deck ${idle}`)
  }
}
