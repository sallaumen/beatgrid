// Render both booth gestures against a dry reference through the production deck EQ.
import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {readFile} from "node:fs/promises"

const require = createRequire(import.meta.url)
const {chromium} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const browser = await chromium.launch()
try {
  const page = await browser.newPage()
  await page.route("http://show.test/**", async route => {
    const path = new URL(route.request().url()).pathname
    if (path === "/") return route.fulfill({contentType: "text/html", body: "<title>Show</title>"})
    const file = new URL("../../assets/js/dj/" + path.slice(1), import.meta.url)
    return route.fulfill({contentType: "text/javascript", body: await readFile(file, "utf8")})
  })
  await page.goto("http://show.test/")
  const changes = await page.evaluate(async () => {
    const {createEq} = await import("/deck_mix.js")
    const {scheduleShowGesture} = await import("/show_score.js")
    const sampleRate = 24_000
    async function render(kind) {
      const ctx = new OfflineAudioContext(2, sampleRate * 3, sampleRate)
      const input = ctx.createBuffer(2, ctx.length, sampleRate)
      for (const [channel, hz] of [70, 2400].entries()) {
        const samples = input.getChannelData(channel)
        for (let i = 0; i < samples.length; i++) samples[i] = .4 * Math.sin(2 * Math.PI * hz * i / sampleRate)
      }
      const voice = ctx.createBufferSource(), eq = createEq(ctx), dry = ctx.createGain()
      voice.buffer = input
      voice.connect(eq.hpf)
      eq.toneTreble.connect(dry)
      dry.connect(ctx.destination)
      if (kind) scheduleShowGesture({...eq, dry}, {kind, atMs: 29_000, endMs: 30_000}, 1)
      voice.start()
      return ctx.startRendering()
    }
    const reference = await render()
    const changes = {}
    for (const kind of ["bass_lift", "beat_tuck"]) {
      const take = await render(kind)
      const difference = (channel, sec) => {
        const start = Math.round(sec * sampleRate), length = Math.round(.035 * sampleRate)
        const energy = buffer => buffer.getChannelData(channel).subarray(start, start + length)
          .reduce((sum, sample) => sum + sample * sample, 0)
        return 10 * Math.log10(energy(take) / energy(reference))
      }
      const times = kind === "bass_lift" ? [1.75] : [1.08, 1.38, 1.58]
      changes[kind] = [.6, ...times, 2.25].map(time => [difference(0, time), difference(1, time)])
    }
    return changes
  })
  for (const bands of Object.values(changes)) {
    assert.ok([...bands[0], ...bands.at(-1)].every(db => Math.abs(db) < .01), "the original balance returns")
  }
  const [low, high] = changes.bass_lift[1]
  assert.ok(low < -5 && low > -7 && Math.abs(high) < .1, "only the low end retreats")
  const [, first, between, second] = changes.beat_tuck
  assert.ok([...first, ...second].every(db => db < -2.8 && db > -3.2), "both cuts are present")
  assert.ok(between.every(db => Math.abs(db) < .01), "the beat breathes between cuts")
  console.log(JSON.stringify(changes))
} finally {
  await browser.close()
}
