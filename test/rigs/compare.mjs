// compare.mjs <old-dir> <new-dir>: one trace per seed in each. Says where they part, or IDENTICAL.
import {existsSync, readFileSync, readdirSync} from "node:fs"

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
console.log(`${traces.length} seeds, ${lines} lines: ${!traces.length ? "NOTHING PLAYED" : differ ? `${differ} DIFFER` : "IDENTICAL"}`)
process.exit(traces.length && !differ ? 0 : 1)
