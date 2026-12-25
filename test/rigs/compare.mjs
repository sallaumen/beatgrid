// compare.mjs <old-dir> <new-dir>: one trace per seed in each. Says where they part, or IDENTICAL.
import {existsSync, readFileSync, readdirSync} from "node:fs"
import {apart} from "./ear.mjs"

const [oldDir, newDir] = process.argv.slice(2), show = line => String(line).slice(0, 600)
const traces = readdirSync(oldDir).filter(name => name.endsWith(".txt")).sort((a, b) => parseInt(a) - parseInt(b))
let lines = 0, differ = 0
for (const name of traces) {
  const before = readFileSync(`${oldDir}/${name}`, "utf8").split("\n")
  const after = existsSync(`${newDir}/${name}`) ? readFileSync(`${newDir}/${name}`, "utf8").split("\n") : []
  lines += before.length
  const at = before.findIndex((line, i) => line !== after[i])
  if (at < 0 && before.length === after.length) continue
  differ += 1
  if (differ > 5) continue
  const where = at < 0 ? before.length : at, last = before.slice(0, where).findLast(line => line.startsWith("#")) ?? ""
  // A session line is long: start near the first letter that changed.
  const [a, b] = [before[where] ?? "(nothing)", after[where] ?? "(nothing)"]
  const from = Math.max(0, [...a].findIndex((letter, i) => letter !== b[i]) - 160)
  console.log(`seed ${parseInt(name)}, line ${where + 1} ${last}\n  start ${show(a.slice(0, 160))}\n  old   ${show(a.slice(from))}\n  new   ${show(b.slice(from))}`)
}
sound()
console.log(`${traces.length} seeds, ${lines} lines: ${!traces.length ? "NOTHING PLAYED" : differ ? `${differ} DIFFER` : "IDENTICAL"}`)

// The engine's traces also say what the room hears, twenty times a second (`H`). Two samples in a
// row apart are a difference; a night's story after its first one is another night.
function sound() {
  const hear = dir => name => {
    const said = [], heard = []
    for (const line of existsSync(`${dir}/${name}`) ? readFileSync(`${dir}/${name}`, "utf8").split("\n") : []) {
      if (line.startsWith("H ")) heard.push({now: JSON.parse(line.slice(2)), after: said.length})
      else if (/^(#|E (deckError|deckStarted|transitionStarted|transitionCancelled|trackEnded))/.test(line)) said.push(line)
    }
    return {said, heard}
  }
  const [old, young] = [oldDir, newDir].map(hear)
  let played = 0, changed = 0
  for (const name of traces) {
    const before = old(name), after = young(name), length = Math.min(before.heard.length, after.heard.length)
    if (!length) continue
    played++
    const parts = i => i < length && apart(before.heard[i].now, after.heard[i].now)
    const at = before.heard.findIndex((_, i) => parts(i) && parts(i + 1))
    if (at < 0) continue
    if (++changed > 12) continue
    console.log(`seed ${parseInt(name)} sounds different at ${(at * .05).toFixed(1)} s: ${parts(at)}\n  ${
      after.said.slice(0, after.heard[at].after).slice(-4).map(line => line.slice(0, 160)).join("\n  ")}\n  old ${
      JSON.stringify(before.heard[at].now)}\n  new ${JSON.stringify(after.heard[at].now)}`)
  }
  if (played) console.log(`${played} nights heard: ${changed || "none"} sound different`)
}

process.exit(traces.length && !differ ? 0 : 1)
