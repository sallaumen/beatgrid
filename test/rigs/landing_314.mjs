// Review branch only. The media error on the incoming record is a deliberate
// change. Check its exact boundary, recovery, and full trace against #1186 alone.
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"

const [before, together, landing] = process.argv.slice(2).map(path => readFileSync(path, "utf8").split("\n"))
for (const trace of [before, together, landing]) {
  assert.ok(trace.length > 0 && !trace.some(line => line.startsWith("CRASH ")))
}
const at = before.findIndex(line => line.startsWith("# 10 error "))
assert.ok(at > 0)
assert.deepEqual(together.slice(0, at + 1), before.slice(0, at + 1))
assert.match(before[at + 2], /^E deckError .*"trackId":"r2"/)
const next = together.findIndex(line => line.startsWith("# 11 "))
assert.ok(next > at)
const recovery = together.slice(at + 1, next)
assert.ok(recovery.includes('E transitionCancelled {"trackId":"r1","deck":"a","failedTrackId":"r2"}'))
const frames = recovery.filter(line => line.startsWith("S "))
assert.equal(frames.length, 19)
for (const [i, line] of frames.entries()) {
  const [, state, program] = line.match(/^S (\{.*\}) ([ab]?) /)
  const frame = JSON.parse(state)
  assert.equal(program, "a")
  assert.equal(frame.activeDeck, "a")
  assert.equal(frame.a.trackId, "r1")
  assert.equal(frame.a.posMs, 16510 + 100 * i)
  assert.equal(frame.b.playing, false)
  assert.equal(frame.xfadePos, 0)
}
assert.equal(together.length, landing.length)
for (const [i, line] of together.entries()) assert.equal(line, landing[i], `314 at line ${i + 1}`)
console.log("314 matches main through the error, stays on A and matches the full isolated repair")
