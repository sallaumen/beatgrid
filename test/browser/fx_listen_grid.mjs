// The listening bench must measure its report against the same tracked beats as the engine.
// Run standalone or via fx_remix_sound.mjs; the recording is a disposable synthetic tone.
import assert from "node:assert/strict"
import {execFileSync} from "node:child_process"
import {mkdtempSync, readFileSync, rmSync, writeFileSync} from "node:fs"
import {tmpdir} from "node:os"
import {join} from "node:path"
import {fileURLToPath} from "node:url"

const dir = mkdtempSync(join(tmpdir(), "beatgrid-listen-grid-"))
try {
  const audio = join(dir, "tone.wav"), input = join(dir, "track.json"), out = join(dir, "probe")
  execFileSync("ffmpeg", ["-nostdin", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=440:duration=20", audio])
  // Tracked beats at 520 ms, not the nominal 500 ms. The 16th beat is 320 ms
  // from its nominal position, but it is exactly on the record's tracked grid.
  const beats = Array.from({length: 38}, (_, i) => 400 + i * 520)
  writeFileSync(input, JSON.stringify({path: audio, bpm: 120, duration_ms: 20_000, lines: [], markers: [],
    beats, grid_phase_ms: beats[0], probe: {kind: "jato", fromMs: beats[16], landMs: beats[24]}}))
  execFileSync(process.execPath, [fileURLToPath(new URL("./fx_listen.mjs", import.meta.url)), input,
    "--probe", "--from-s=7", "--to-s=15", `--out=${out}`], {encoding: "utf8"})
  const {moves: [move]} = JSON.parse(readFileSync(`${out}-before.json`, "utf8"))
  assert.ok(move.sounded, "the tracked Jato reached the engine")
  assert.equal(move.startMs, beats[16])
  assert.equal(move.startOffBeatMs, 0, "the bench reports the actual tracked beat, not the steady BPM grid")
  console.log("listening bench: tracked grid offset measured from the actual record")
  for (const kind of ["foco", "oitava"]) {
    const track = JSON.parse(readFileSync(input, "utf8"))
    track.probe.kind = kind
    writeFileSync(input, JSON.stringify(track))
    execFileSync(process.execPath, [fileURLToPath(new URL("./fx_listen.mjs", import.meta.url)), input,
      "--probe", "--from-s=7", "--to-s=15", `--out=${out}`, `--tag=${kind}`], {encoding: "utf8"})
    const {moves: [layer]} = JSON.parse(readFileSync(`${out}-${kind}.json`, "utf8"))
    assert.equal(layer.layer, "banda")
    assert.equal(layer.startMs, beats[16])
    assert.equal(layer.endMs, beats[24])
    const pcm = tag => {
      const file = readFileSync(`${out}-${tag}.wav`)
      return new Float32Array(file.buffer, file.byteOffset + 44, (file.length - 44) / 4)
    }
    const wet = pcm(kind), dry = pcm("dry")
    let peak = 0
    for (let i = 3 * 44100 * 2; i < 4 * 44100 * 2; i++) peak = Math.max(peak, Math.abs(wet[i] - dry[i]))
    assert.ok(peak > 0.001, `${kind} adds a prepared layer to the actual PCM`)
  }
} finally {
  rmSync(dir, {recursive: true, force: true})
}
