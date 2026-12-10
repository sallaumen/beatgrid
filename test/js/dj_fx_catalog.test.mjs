import assert from "node:assert/strict"
import test from "node:test"
import {readFileSync} from "node:fs"
import {FX_CATALOG, catalogList} from "../../assets/js/dj/fx_catalog.js"
import {LAYER} from "../../assets/js/dj/fx_roteiro.js"
import {FX_GROUP, FX_NAMES, ONE_CLICK_FX} from "../../assets/js/dj/one_click_fx.js"

const source = file => readFileSync(new URL(`../../assets/js/dj/${file}`, import.meta.url), "utf8")
const declares = (file, symbol) => new RegExp(`^(?:export )?(?:const|function\\*?) ${symbol}\\b`, "m").test(source(file))

// A new effect in ONE_CLICK_FX with no entry here fails: the booth's sheet documents every effect it can play.
test("every effect has a catalog entry, and the catalog has no effect the engine lacks", () => {
  assert.deepEqual(Object.keys(FX_CATALOG).sort(), [...ONE_CLICK_FX].sort())
  assert.ok(Object.isFrozen(FX_CATALOG))
})

test("an entry agrees with the engine's own name, lane and group, and says what it does and where Auto puts it", () => {
  for (const kind of ONE_CLICK_FX) {
    const entry = FX_CATALOG[kind]
    assert.deepEqual([entry.kind, entry.name, entry.layer, entry.group], [kind, FX_NAMES[kind], LAYER[kind], FX_GROUP[kind]], kind)
    for (const text of [entry.what, entry.where]) assert.match(text, /^\p{Lu}.{20,}\.$/u, `${kind}: ${text}`)
    assert.ok(entry.key === null || /^[A-Z]$/.test(entry.key), kind)
  }
})

test("the pad letters are the booth keyboard's", () => {
  const keyboard = source("booth_keyboard.js")
  const [, table] = /throwKind = \{([^}]*)\}/.exec(keyboard)
  const keys = Object.fromEntries([...table.matchAll(/(\w): "(\w+)"/g)].map(([, key, kind]) => [kind, key.toUpperCase()]))
  for (const kind of ONE_CLICK_FX) assert.equal(FX_CATALOG[kind].key, keys[kind] ?? null, kind)
})

test("every entry cites code that exists: each symbol is declared in the file it names", () => {
  for (const kind of ONE_CLICK_FX) {
    const {code} = FX_CATALOG[kind]
    assert.ok(code.length >= 2, `${kind} cites its sound and where Auto places it`)
    assert.ok(code.some(c => c.file === "one_click_fx.js") && code.some(c => c.file === "fx_roteiro.js"), kind)
    for (const {file, symbol} of code) assert.ok(declares(file, symbol), `${kind}: ${symbol} is not declared in ${file}`)
  }
  assert.equal(declares("one_click_fx.js", "NOT_THERE"), false)
})

test("the list reads voice first, then band, each in the engine's order", () => {
  const list = catalogList()
  assert.deepEqual(list.map(e => e.kind), [...ONE_CLICK_FX.filter(k => LAYER[k] === "voz"), ...ONE_CLICK_FX.filter(k => LAYER[k] === "banda")])
  assert.equal(list[0], FX_CATALOG.eco)
})

test("the engine's effect list tells a contributor to document a new effect", () => {
  assert.match(source("one_click_fx.js"), /FX_CATALOG[^\n]*\n(?:\/\/[^\n]*\n)*export const FX_NAMES/)
})

test("the booth explains the rounded radio and the longer whole-phrase Eco", () => {
  assert.match(FX_CATALOG.radio.what, /entra e sai suavemente/)
  assert.match(FX_CATALOG.eco.what, /compasso inteiro/)
  assert.match(FX_CATALOG.eco.what, /próxima entrada/)
})
