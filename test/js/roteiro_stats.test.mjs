import assert from "node:assert/strict"
import {execFileSync} from "node:child_process"
import {mkdtempSync, writeFileSync, rmSync} from "node:fs"
import {tmpdir} from "node:os"
import {join} from "node:path"
import test from "node:test"

// Two instances of a hook, with enough measured space for an answer to each.
// A second recording has no transcription and therefore no planned sound.
test("library audit counts silent recordings, unintended vocal overlaps, and answered chorus occurrences", () => {
  const dir = mkdtempSync(join(tmpdir(), "roteiro-stats-"))
  try {
    const lines = [[20000, 23000, "synthetic hook"], [40000, 43000, "other verse"], [60000, 63000, "synthetic hook"]]
      .map(([ms, end_ms, label], i, rows) => ({ms, end_ms, voice_end_ms: end_ms,
        gap_ms: (rows[i + 1]?.[0] ?? 80000) - end_ms, label}))
    const path = join(dir, "example.json")
    writeFileSync(path, JSON.stringify([lines, []].map(lines => ({lines, bpm: 120, duration_ms: 80000, markers: []}))))
    const result = execFileSync(process.execPath, ["test/js/support/roteiro_stats.mjs", "--all-tracks"], {
      encoding: "utf8", env: {...process.env, ROTEIRO_EXPORT: path, ROTEIRO_SETTINGS: ""},
    })
    const low = result.split("== baixa")[1].split("== media")[0]
    const high = result.split("== alta")[1]
    assert.match(low, /whole-track effect coverage: 11%/)
    assert.match(low, /time with an effect sounding .*median 0%/)
    assert.match(low, /unintended vocal overlaps: 0/)
    assert.match(high, /unintended vocal overlaps: 0/)
    assert.match(high, /chorus occurrences answered with Eco or Ping-pong: 2 of 2/)
    // Where the sound falls, and what a higher level adds over the one below it.
    assert.match(low, /share of the time with an effect: band alone 26%, singing 0%, intro before the first sung line 0%/)
    const compared = result.split("== levels compared")[1]
    assert.match(compared, /baixa -> media: identical script on 0% of the records with a move; 33% of the baixa moves kept as they were; 14\.3 points more/)
    assert.match(compared, /media -> alta: identical script on 0% of the records with a move; 63% of the media moves kept as they were; 2\.5 points more/)
    assert.doesNotMatch(result, /synthetic hook|other verse/)
  } finally {
    rmSync(dir, {recursive: true, force: true})
  }
})
