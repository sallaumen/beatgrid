// A listening bench: a stretch of a REAL track rendered OFFLINE (OfflineAudioContext: nothing
// reaches the speakers) through the real one_click_fx.js, with the moves Auto's roteiro would
// play there. Writes <out>-<tag>.wav (what the room would hear), <out>-dry.wav (the record
// alone through the same chain), <out>-<tag>.json (every move, lines by index: no lyric text)
// and prints a numeric report per move. It asserts nothing about the sound: it is for ears.
//
// The input JSON is the track as the booth gets it: {path, bpm, duration_ms, lines, markers,
// grid_phase_ms?, beats?}. It and every output hold real audio or lyrics: keep them out of the repo.
//
//   PLAYWRIGHT_MODULE=/path/to/playwright-core nice -n 10 node test/browser/fx_listen.mjs \
//     track.json --from-s=60 --to-s=115 --out=/tmp/listen/track --tag=before \
//     [--kinds=eco,pingpong,jato] [--level=alta] [--seed=1]
import assert from "node:assert/strict"
import {execFileSync} from "node:child_process"
import {readFile, writeFile} from "node:fs/promises"
import {createRequire} from "node:module"
import {relative, resolve} from "node:path"
import {fileURLToPath} from "node:url"
import {parseArgs} from "node:util"

const require = createRequire(import.meta.url)
const engines = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const repo = fileURLToPath(new URL("../../", import.meta.url))
// BEATGRID_DJ_SOURCES=/dir renders another revision's assets/js/dj (a `git archive` of it): the
// "before" of a change that is still being edited in this checkout.
const sources = resolve(process.env.BEATGRID_DJ_SOURCES || repo + "assets/js/dj") + "/"

// With --probe the input also specifies probe: {kind, fromMs, landMs, lineIndex?, lush?}.
// Render just that move, in isolation, irrespective of the random roteiro. The mix and dry
// are float WAVs (over-range samples survive metering). Throws also export the stereo return.
// Runs in the page.
async function lab({track, fromS, toS, kinds, level, seed, probe}) {
  const {createOneClickFx, balancedRepeat, canAnswer, accentsIn, calorProfile, horizonGain} = await import("/dj/one_click_fx.js")
  const {createEq} = await import("/dj/deck_mix.js")
  const {planRoteiro} = await import("/dj/fx_roteiro.js")
  const {LAYER} = await import("/dj/fx_traits.js")
  const {bandPhrase} = await import("/dj/fx_band.js")
  const {gridPhase} = await import("/dj/fx_booth.js")
  const {beatGrid} = await import("/dj/beat_grid.js")
  const {getDeckAudio, loadPeaks} = await import("/dj/waveform.js")
  const SR = 44_100, QUANTUM = 128, fromMs = fromS * 1000, toMs = toS * 1000, beat = 60_000 / track.bpm
  const frames = Math.round((toS - fromS) * SR)
  const sleep = ms => new Promise(resolve => setTimeout(resolve, ms))
  const round = (value, digits = 1) => value == null ? null : Math.round(value * 10 ** digits) / 10 ** digits

  // The app's own loader: it decodes the file and folds the mono copy the engine reads (the
  // reverse echo's samples, the radio's makeup), so the engine's default `record` just works.
  await loadPeaks("listen", "/audio", new OfflineAudioContext(2, 1, SR))
  const audio = getDeckAudio("listen")

  // The roteiro exactly as fx_booth.js asks for it (roteiro()), then the stretch's share of it.
  // track.beats: the beats the analyzer tracked (priv/scripts/analyze.py), as the booth's payload has them.
  const loaded = {transcribed: track.transcribed, answerEligible: (a,b) => canAnswer(audio, a, b), repeatEligible: (a,b) => balancedRepeat(audio, a, b), bandPhrase: track.transcribed ? (a, b) => bandPhrase(audio, a, b) : null, lyrics: track.lines, markers: track.markers || [], beats: track.beats || null}
  const gridPhaseMs = track.grid_phase_ms ?? gridPhase(loaded)
  const tracked = loaded.beats?.length >= 2 ? {beatTimes: loaded.beats} : {}
  // A worker may finish after the first pass. Replan with the same seed until
  // every requested texture has either settled or hit the engine's queue/cache limit.
  const tonal = ["foco", "oitava"]
  const pending = new Set()
  let plan = []
  // Raiz and Sanfona can use tonal layers even at Baixa. The planner
  // checks the effective profile caps before calling each eligibility probe.
  if (tonal.includes(probe?.kind) || (!probe && LAYER.foco)) {
    const {prepareHarmonic} = await import("/dj/fx_harmonic.js")
    const {suspensionProfile} = await import("/dj/fx_tonal.js")
    const ready = (from, to, kind) => {
      const entry = prepareHarmonic(audio, from, to, kind)
      if (entry?.status === "pending") pending.add(entry)
      return entry?.status === "ready"
    }
    Object.assign(loaded, {
      horizonEligible: (from, to) => horizonGain(audio, from, to) != null,
      accentEligible: (from, to) => accentsIn(audio, from, to).length > 0,
      calorEligible: (from, to) => calorProfile(audio, from, to) != null,
      suspensionEligible: (from, to) => suspensionProfile(audio, from, to) != null,
      focoEligible: (from, to) => ready(from, to, "foco"),
      octaveEligible: (from, to) => ready(from, to, "oitava"),
    })
    if (probe) ready(probe.fromMs, probe.landMs, probe.kind)
  }
  do {
    if (!probe) plan = planRoteiro({...loaded, lines: loaded.lyrics, bpm: track.bpm, durationMs: track.duration_ms,
      level, settings: track.settings && {...track.settings, level}, seed, gridPhaseMs})
    if (!pending.size) break
    while ([...pending].some(entry => entry.status === "pending")) await sleep(20)
    pending.clear()
  } while (!probe)
  const moves = probe ? [{...probe, id: "probe", line: track.lines[probe.lineIndex], layer: LAYER[probe.kind]}] :
    plan.filter(m => m.fromMs - 200 > fromMs && m.fromMs < toMs && (!kinds || kinds.includes(m.kind)))

  // moves = [] renders the record alone through the same graph (engine built, nothing fired).
  async function render(moves) {
    const returnBus = probe && moves.length && {eco: "echo", salao: "room", pingpong: "pingpong"}[probe.kind]
    const ctx = new OfflineAudioContext(returnBus ? 4 : 2, frames, SR)
    const eq = createEq(ctx)
    const input = ctx.createGain(), dry = ctx.createGain(), analyser = ctx.createGain(), remixOutput = ctx.createGain()
    input.connect(eq.hpf)
    eq.toneTreble.connect(dry)
    dry.connect(remixOutput)
    remixOutput.connect(analyser)
    const output = returnBus && ctx.createChannelMerger(4)
    function stereoPair(node, first) {
      const split = ctx.createChannelSplitter(2)
      node.connect(split)
      split.connect(output, 0, first)
      split.connect(output, 1, first + 1)
    }
    if (output) {
      stereoPair(analyser, 0)
      output.connect(ctx.destination)
    } else analyser.connect(ctx.destination)
    const deck = {id: "a", loadToken: 1, bpm: track.bpm, durationMs: track.duration_ms, playbackRate: 1, controls: {filter: 0},
      trackId: "listen", ...eq, input, dry, remixOutput, analyser, audible: () => true,
      positionMs: () => fromMs + ctx.currentTime * 1000}
    const source = ctx.createBufferSource()
    source.buffer = audio
    source.connect(input)
    source.start(0, fromS)
    const events = [], refused = new Map(), ringing = new Map()
    const fx = createOneClickFx(ctx, deck, (name, e) => {
      events.push(e)
      if (e.state === "on") ringing.set(e.kind, e.plan.tailEndMs)
      if (e.state === "off") ringing.delete(e.kind)
    })
    let failure = null
    // Auto arms ahead of the move; 200 ms before it the render waits for the real arm timer to
    // land. Moves due in the same render quantum share one suspend (a second one would throw).
    const slots = new Map()
    for (const move of moves) {
      const frame = Math.floor(((move.fromMs - fromMs) / 1000 - 0.2) * SR / QUANTUM)
      slots.set(frame, [...(slots.get(frame) || []), move])
    }
    for (const [frame, due] of slots) ctx.suspend(frame * QUANTUM / SR).then(async () => {
      try {
        // The engine frees an effect on a wall-clock timer and the render outruns the wall
        // clock: wait for every tail that is already over on the record, as the booth would have.
        const nowMs = deck.positionMs()
        for (let i = 0; i < 3000 && [...ringing.values()].some(tailEndMs => tailEndMs <= nowMs); i++) await sleep(10)
        const asked = []
        for (const move of due) {
          // fx_booth.js arm(): a throw gets its own line, a band move the whole lyric.
          const answer = fx.fire(move.kind, {lyrics: move.layer === "voz" ? [move.rest ? {...move.line, gap_ms: move.rest.toMs - move.landMs} : move.line] : loaded.lyrics, gridPhaseMs, ...tracked,
            ...(move.lush ? {lush: true} : {}),
            move: {id: move.id, ...(move.rest ? {rest: move.rest} : {}), ...(move.verse ? {verse: true, tailMs: move.tailMs} : {}), fromMs: move.fromMs, landMs: move.landMs, label: move.label,
              ...(move.answer ? {answer: true} : {}), ...(move.sliceBeats ? {sliceBeats: move.sliceBeats} : {})}})
          if (answer.ok) {
            asked.push(move)
            if (returnBus) stereoPair(fx.rack()[returnBus].ret, 2)
            // An isolated throw can be armed several beats before its words. Let the
            // offline audio clock reach the landing window before waiting on the wall timer.
            if (probe && answer.spot.startMs - nowMs > 300) {
              const landing = (answer.spot.startMs - fromMs - 150) / 1000
              const paused = ctx.suspend(landing)
              await ctx.resume()
              await paused
            }
          } else refused.set(move.id, answer.reason)
        }
        const settled = move => events.some(e => e.moveId === move.id && e.state !== "armed")
        for (let i = 0; i < 300 && !asked.every(settled); i++) await sleep(10)
      } catch (error) {
        failure = error
      }
      ctx.resume()
    })
    const out = await ctx.startRendering()
    if (failure) throw failure
    return {channels: [out.getChannelData(0), out.getChannelData(1)], events, refused,
      returns: returnBus ? [out.getChannelData(2), out.getChannelData(3)] : null}
  }

  const dry = await render([]), wet = await render(moves)
  const diff = wet.channels.map((channel, c) => channel.map((sample, i) => sample - dry.channels[c][i]))
  // RMS over a stretch of record time, dBFS; null outside the render.
  const rmsDb = (channels, aMs, bMs) => {
    const a = Math.max(0, Math.round((aMs - fromMs) / 1000 * SR)), b = Math.min(frames, Math.round((bMs - fromMs) / 1000 * SR))
    if (b <= a) return null
    let sum = 0
    for (const channel of channels) for (let i = a; i < b; i++) sum += channel[i] * channel[i]
    return round(10 * Math.log10(sum / ((b - a) * channels.length) + 1e-12))
  }
  // Signed distance to the nearest line of the beat grid the wave draws.
  const grid = beatGrid({beats: loaded.beats, bpm: track.bpm, phaseMs: gridPhaseMs})
  const offBeat = ms => round(ms - grid.line(ms))

  const sounded = []
  for (const move of moves) {
    const on = wet.events.find(e => e.moveId === move.id && e.state === "on")
    const ended = wet.events.find(e => e.moveId === move.id && e.state === "off" && e.reason !== "done")?.reason
    const lineIndex = move.line ? track.lines.indexOf(move.line) : null
    const entry = {deltaDb: rmsDb(diff, move.fromMs, on?.plan.tailEndMs ?? move.landMs), id: move.id, kind: move.kind, layer: move.layer, lineIndex, fromMs: round(move.fromMs), landMs: round(move.landMs),
      tailMs: round(move.tailMs)}
    if (!on) { sounded.push({...entry, sounded: false, why: wet.refused.get(move.id) ?? ended ?? "never landed"}); continue }
    const {plan} = on
    Object.assign(entry, {sounded: true, ...(probe ? {plan} : {}), startMs: round(on.startMs), endMs: round(on.endMs), beats: round(on.beats, 2),
      tailEndMs: round(plan.tailEndMs), startOffBeatMs: offBeat(on.startMs), ...(ended ? {cutShort: ended} : {})})
    if (["eco", "pingpong", "dub"].includes(move.kind)) {
      // Everything relative to the last syllable: the send should open on it and the repeats
      // should ring in the rest after it, not over the band or the next line.
      const voiceEndMs = move.line.voice_end_ms ?? move.line.end_ms, restEndMs = voiceEndMs + (move.line.gap_ms ?? 0)
      entry.voiceEndMs = voiceEndMs
      entry.restMs = move.line.gap_ms ?? null
      entry.send = {opensMs: round(on.startMs - voiceEndMs), fadesFromMs: round(plan.fadeFromMs - voiceEndMs), closesMs: round(on.endMs - voiceEndMs)}
      entry.feedback = round(plan.feedback, 3)
      // wet - dry is the return alone only while no other move sounds: `under` names the others.
      entry.rest = {returnDb: rmsDb(diff, voiceEndMs, restEndMs), leftDb: rmsDb([diff[0]], voiceEndMs, restEndMs),
        rightDb: rmsDb([diff[1]], voiceEndMs, restEndMs), recordDb: rmsDb(dry.channels, voiceEndMs, restEndMs)}
      entry.repeats = plan.repeats.map(r => ({atMs: round(r.atMs), afterVoiceEndMs: round(r.atMs - voiceEndMs), offBeatMs: offBeat(r.atMs),
        planDb: round(20 * Math.log10(r.level)), returnDb: rmsDb(diff, r.atMs, r.endMs), overVoice: r.atMs >= restEndMs}))
    }
    sounded.push(entry)
  }
  for (const entry of sounded) {
    entry.under = sounded.filter(o => o !== entry && o.sounded && o.startMs < (entry.tailEndMs ?? 0) && entry.startMs < o.tailEndMs).map(o => o.kind)
  }

  // Until the first move starts the two renders must be the same samples, or the A/B is off.
  const firstMs = Math.min(toMs, ...sounded.filter(e => e.sounded).map(e => e.startMs))
  const encode = channels => {
    const pcm = probe ? new Float32Array(frames * 2) : new Int16Array(frames * 2)
    for (let i = 0; i < frames; i++) for (let c = 0; c < 2; c++) pcm[2 * i + c] = probe ? channels[c][i] : Math.round(Math.max(-1, Math.min(1, channels[c][i])) * 32_767)
    const bytes = new Uint8Array(pcm.buffer)
    let text = ""
    for (let i = 0; i < bytes.length; i += 0x8000) text += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
    return btoa(text)
  }
  const peak = channels => round(20 * Math.log10(Math.max(...channels.map(channel => channel.reduce((max, s) => Math.max(max, Math.abs(s)), 0)))), 2)
  let loudest = {peak: 0, i: 0}
  for (const channel of wet.channels) for (let i = 0; i < frames; i++) if (Math.abs(channel[i]) > loudest.peak) loudest = {peak: Math.abs(channel[i]), i}
  return {
    report: {sampleRate: SR, bpm: track.bpm, beatMs: round(beat, 2), gridPhaseMs, fromS, toS, level, seed, kinds,
      planned: probe ? 1 : plan.length, peakDb: peak(wet.channels), peakAtS: round(fromS + loudest.i / SR, 2), dryPeakDb: peak(dry.channels),
      overs: wet.channels.reduce((sum, channel) => sum + channel.reduce((n, s) => n + (Math.abs(s) >= 1), 0), 0),
      beforeFirstMoveDb: rmsDb(diff, fromMs, firstMs - 10), moves: sounded},
    wet: encode(wet.channels), dry: encode(dry.channels), returns: wet.returns && encode(wet.returns),
  }
}

function wav(pcm, sampleRate, float = false) {
  const frameBytes = float ? 8 : 4
  const head = Buffer.alloc(44)
  head.write("RIFF", 0); head.writeUInt32LE(36 + pcm.length, 4); head.write("WAVEfmt ", 8)
  head.writeUInt32LE(16, 16); head.writeUInt16LE(float ? 3 : 1, 20); head.writeUInt16LE(2, 22)
  head.writeUInt32LE(sampleRate, 24); head.writeUInt32LE(sampleRate * frameBytes, 28); head.writeUInt16LE(frameBytes, 32); head.writeUInt16LE(frameBytes * 4, 34)
  head.write("data", 36); head.writeUInt32LE(pcm.length, 40)
  return Buffer.concat([head, pcm])
}

const {values: flags, positionals: [inputPath]} = parseArgs({allowPositionals: true, options: {
  "from-s": {type: "string", default: "0"}, "to-s": {type: "string"}, kinds: {type: "string"},
  probe: {type: "boolean"}, level: {type: "string", default: "alta"}, seed: {type: "string", default: "1"}, out: {type: "string"}, tag: {type: "string", default: "before"}}})
assert.ok(inputPath && flags.out, "usage: fx_listen.mjs track.json --out=/dir/name [--from-s --to-s --kinds --level --seed --tag]")
// Real audio and lyrics never land in the checkout.
assert.ok(relative(repo, resolve(flags.out)).startsWith(".."), "--out must be outside the repository")
const track = JSON.parse(await readFile(inputPath, "utf8"))
const fromS = Number(flags["from-s"]), toS = Math.min(Number(flags["to-s"] ?? fromS + 60), track.duration_ms / 1000)
assert.ok(toS > fromS, "nothing to render between --from-s and --to-s")

if (flags.probe) {
  const p = track.probe
  const band = ["radio", "jato", "repete", "horizonte", "acento", "calor", "suspensao", "foco", "oitava"]
  assert.ok(p && ["eco", "salao", "pingpong", "plateia", ...band].includes(p.kind), "missing probe kind")
  assert.ok(p.fromMs > fromS * 1000 + 200 && p.fromMs < toS * 1000 && p.landMs <= toS * 1000, "probe outside render")
  if (!band.includes(p.kind)) assert.ok(track.lines[p.lineIndex], "missing probe line")
}
const started = Date.now()
// Playwright's WebKit has no MP3 decoder: ffmpeg (the app's own tool) hands the page a WAV.
const audio = execFileSync("ffmpeg", ["-v", "error", "-i", track.path, "-f", "wav", "-c:a", "pcm_f32le", "-ac", "2", "-ar", "44100", "-"],
  {maxBuffer: 2 ** 30, stdio: ["ignore", "pipe", "inherit"]})
// BEATGRID_BROWSER / BEATGRID_BROWSER_PATH as in fx_remix_sound.mjs.
const browser = await engines[process.env.BEATGRID_BROWSER || "webkit"].launch(
  process.env.BEATGRID_BROWSER_PATH ? {executablePath: process.env.BEATGRID_BROWSER_PATH} : {})
try {
  const page = await browser.newPage()
  await page.route("http://fx.test/**", async route => {
    const path = new URL(route.request().url()).pathname
    if (path === "/audio") return route.fulfill({contentType: "audio/wav", body: audio})
    if (!path.startsWith("/dj/")) return route.fulfill({contentType: "text/html", body: "<!doctype html><body>"})
    await route.fulfill({contentType: "text/javascript", body: await readFile(sources + path.slice(4))})
  })
  await page.goto("http://fx.test/")
  const {report, wet, dry, returns} = await page.evaluate(lab, {track, probe: flags.probe && track.probe, fromS, toS, level: flags.level, seed: Number(flags.seed),
    kinds: flags.kinds ? flags.kinds.split(",") : null})
  if (flags.probe) assert.ok(report.moves[0]?.sounded, `probe did not sound: ${report.moves[0]?.why}`)
  const asWav = pcm => wav(Buffer.from(pcm, "base64"), report.sampleRate, flags.probe)
  if (returns) await writeFile(`${flags.out}-${flags.tag}-return.wav`, asWav(returns))
  await writeFile(`${flags.out}-${flags.tag}.wav`, asWav(wet))
  await writeFile(`${flags.out}-dry.wav`, asWav(dry))
  await writeFile(`${flags.out}-${flags.tag}.json`, JSON.stringify(report, null, 1))

  const s = ms => (ms / 1000).toFixed(2), signed = ms => `${ms >= 0 ? "+" : ""}${Math.round(ms)}`
  console.log(`${report.bpm} BPM (beat ${report.beatMs} ms), grid phase ${report.gridPhaseMs} ms, ${fromS}-${toS} s, ${flags.level}, seed ${flags.seed}: ` +
    `${report.moves.length} of ${report.planned} moves; peak ${report.peakDb} dBFS at ${report.peakAtS} s (record ${report.dryPeakDb}), ${report.overs} overs; ` +
    `wet vs dry before the first move ${report.beforeFirstMoveDb} dB`)
  for (const m of report.moves) {
    const line = m.lineIndex == null ? "" : ` line ${m.lineIndex}`
    if (!m.sounded) { console.log(`${s(m.fromMs)}  ${m.kind}${line}  DID NOT SOUND: ${m.why}`); continue }
    console.log(`${s(m.startMs)}-${s(m.endMs)}  ${m.kind}${line}  ${m.beats} beats, start ${signed(m.startOffBeatMs)} ms off the grid, tail to ${s(m.tailEndMs)}` +
      `${m.cutShort ? `, CUT SHORT: ${m.cutShort}` : ""}${m.under.length ? `, under ${m.under.join("+")}` : ""}`)
    if (m.send) {
      console.log(`    send vs voice end (${s(m.voiceEndMs)}): opens ${signed(m.send.opensMs)}, fades from ${signed(m.send.fadesFromMs)}, shut ${signed(m.send.closesMs)} ms; ` +
        `rest ${m.restMs} ms: return ${m.rest.returnDb} dBFS (L ${m.rest.leftDb}, R ${m.rest.rightDb}; record ${m.rest.recordDb}); feedback ${m.feedback}`)
      console.log(`    repeats: ${m.repeats.map(r => `${signed(r.afterVoiceEndMs)}ms ${r.returnDb}dBFS(plan ${r.planDb}) grid${signed(r.offBeatMs)}${r.overVoice ? " OVER-VOICE" : ""}`).join(" | ")}`)
    }
    if (m.gates) console.log(`    gates (floor ${m.floor}): ${m.gates.map(g => `${Math.round(g.openMs)}-${Math.round(g.closeMs)}ms ${g.levelDb}dB`).join(" | ")}`)
  }
  console.log(`rendered in ${((Date.now() - started) / 1000).toFixed(1)} s -> ${flags.out}-${flags.tag}.wav, ${flags.out}-dry.wav, ${flags.out}-${flags.tag}.json`)
} finally {
  await browser.close()
}
