import assert from "node:assert/strict"
import test from "node:test"
import {execFileSync} from "node:child_process"
import {mkdtempSync, writeFileSync} from "node:fs"
import {tmpdir} from "node:os"
import {join} from "node:path"
import {filler, planRoteiro, sections} from "../../assets/js/dj/fx_roteiro.js"
import {defaultFxSettings, setEffect, setLevel, setMix} from "../../assets/js/dj/fx_settings.js"
import {AUTO_LEVELS, AUTO_LEVEL_ORDER} from "../../assets/js/dj/fx_visuals.js"
import {lineSpans} from "../../assets/js/dj/lyrics_lane.js"
import {FX_GROUP, ONE_CLICK_FX, REVERSO_BEATS, findSpot, planFor, plannedSpot, sizeSpot} from "../../assets/js/dj/one_click_fx.js"

// 120 BPM: one beat = 500 ms. The voice enters at 10 s; "vem dançar" is the refrão.
const lines = [
  {ms: 10_000, end_ms: 12_000, voice_end_ms: 12_000, gap_ms: 1_200, label: "chegou o forró"},
  {ms: 18_000, end_ms: 20_000, voice_end_ms: 20_000, gap_ms: 900, label: "vem dançar"},
  {ms: 22_000, end_ms: 24_000, voice_end_ms: 24_000, gap_ms: 600, label: "olha o salão"},
  {ms: 26_000, end_ms: 28_000, voice_end_ms: 28_000, gap_ms: 1_200, label: "luz no céu"},
  {ms: 34_000, end_ms: 36_000, voice_end_ms: 36_000, gap_ms: 800, label: "vem dançar"},
  {ms: 40_000, end_ms: 42_000, voice_end_ms: 42_000, gap_ms: 2_500, label: "até amanhã"},
]
const section = ms => ({type: "cue", source: "auto", role: "repeated_section", ms, repeat_ms: ms + 20_000})
const markers = [section(30_000), section(50_000)]
const plan = level => planRoteiro({lines, markers, bpm: 120, durationMs: 90_000, level})
const brief = events => events.map(e => [e.kind, e.landMs])


// A whole forró at 120 BPM (200 s), every line 3 s long, gaps in beats as the voice step
// measures them. Verse, refrão, verse, refrão, a sanfona solo (which Whisper labels and
// the voice step reads as a voice within a beat), verse, refrão, verse, a second solo,
// and the refrão to the end.
const sung = (ms, label, gapBeats) => ({ms, end_ms: ms + 3_000, voice_end_ms: ms + 3_000, label,
  ...(gapBeats == null ? {} : {gap_ms: gapBeats * 500})})
const refrao = (ms, lastGap) => [sung(ms, "vem dançar", 0.4), sung(ms + 4_000, "Até o sol raiar!", lastGap)]
const song = [
  sung(20_000, "chegou a noite", 0.4), sung(24_000, "a sanfona chamou", 1.2), sung(28_000, "o salão encheu", 0.4),
  sung(32_000, "e a zabumba bateu", 2),
  ...refrao(36_000, 1.6),
  sung(44_000, "no passo do xote", 0.4), sung(48_000, "de rosto colado", 1.5), sung(52_000, "ninguém vai embora", 0.4),
  sung(56_000, "enquanto tem fole", 1),
  ...refrao(60_000, 3.2),
  sung(72_000, "[Música]", 0.4), sung(76_000, "[Música]", 0.4),
  sung(84_000, "a lua subiu", 0.4), sung(88_000, "o candeeiro acendeu", 0.4), sung(92_000, "e o trio tocou", 2),
  sung(96_000, "pra gente rodar", 0.4),
  ...refrao(100_000, 1.6),
  sung(108_000, "a poeira subiu", 1.5), sung(112_000, "do chão do terreiro", 0.4), sung(116_000, "e o dia nasceu", 2.4),
  ...refrao(150_000, null),
]
const SONG_MS = 200_000, BEAT = 500
const roteiro = (level, lines = song, seed = 0) => planRoteiro({lines, bpm: 120, durationMs: SONG_MS, level, seed})
// How much of the song, from 16 beats in to its last 8, has a move sounding; and the longest stretch with none.
function coverage(plan, songMs = SONG_MS) {
  const from = 16 * BEAT, to = songMs - 8 * BEAT
  let covered = 0, reach = from, quiet = 0
  for (const m of [...plan].sort((a, b) => a.fromMs - b.fromMs)) {
    const a = Math.max(from, m.fromMs), b = Math.min(to, m.tailMs)
    if (b <= a) continue
    if (a > reach) quiet = Math.max(quiet, a - reach)
    covered += Math.max(0, b - Math.max(a, reach))
    reach = Math.max(reach, b)
  }
  return {share: covered / (to - from), quietBeats: Math.max(quiet, to - reach) / BEAT}
}
// The sung lines whose measured rest holds a repeat (the last one rests until the record ends).
const restLines = () => lineSpans(song, SONG_MS).filter(s => s.gapMs >= BEAT && !filler(s.line.label)).map(s => s.line)
// The most moves sounding at one instant.
const peak = plan => Math.max(0, ...plan.map(m => plan.filter(o => o.fromMs <= m.fromMs && m.fromMs < o.tailMs).length))
const lineAt = ms => song.find(line => line.ms === ms)

test("sections come from the lyrics: a refrão the floor already heard, and the voice back after a solo", () => {
  const found = sections(lineSpans(song, SONG_MS), BEAT)
  assert.deepEqual(found.map(s => [s.span.fromMs, s.afterBreak, s.refrain]), [
    [60_000, false, true], // the refrão again: its first time (36 s) nobody knew it yet
    [84_000, true, false], // back from the solo; the labels inside it are not lines
    [100_000, false, true],
    [150_000, true, true],
  ])
  assert.equal(found[1].left.line, lineAt(64_000), "the line the voice left on, before the solo")
  assert.equal(found[0].repeats, 4)
})

test("what Whisper writes over a passage with no singing is never a refrão nor a section", () => {
  for (const label of ["[Música]", "(instrumental)", "♪", "", "A", "Se inscreva no canal.", "Inscreva-se no canal!", "Tchau, tchau.", "Obrigado.",
    "Obrigada por assistir!", "Obrigado por assistir ao vídeo.", "Legenda por Sônia Ruberti", "Transcrição e Legendas Pedro Negri",
    "Legendas pela comunidade Amara.org", "A CIDADE NO BRASIL."]) {
    assert.equal(filler(label), true, label)
  }
  assert.equal(filler("vem dançar"), false)
  assert.equal(filler("a música me chamou"), false, "a sung line may say música")
  // An instrumental with stray labels: repeated, far apart, even with a located rest.
  const stray = [sung(30_000, "[Música]", 4), sung(70_000, "Se inscreva no canal.", 4), sung(120_000, "[Música]", 4)]
  assert.deepEqual(sections(lineSpans(stray, SONG_MS), BEAT), [])
  for (const level of AUTO_LEVEL_ORDER) {
    assert.ok(roteiro(level, stray).every(m => m.layer === "banda" && m.kind !== "radio" && m.label == null),
      `nothing to throw on, no voice for the radio to open on (${level})`)
  }
  assert.deepEqual(roteiro("baixa", stray), [])
  assert.ok(roteiro("alta", stray).length > 10, "Alta still remixes an instrumental with its beds")
})

test("a sung refrain stays in the roteiro when it shares a word with a Whisper sign-off", () => {
  for (const label of ["Obrigado, meu amor", "Eu sou obrigado a partir", "Tchau, meu bem",
    "Me inscrevi pra dançar", "Minha cidade no Brasil"]) {
    const lyrics = [24_000, 60_000, 96_000].map(ms => sung(ms, label, 4))
    assert.ok(sections(lineSpans(lyrics, SONG_MS), BEAT).some(section => section.refrain), label)
    assert.ok(roteiro("media", lyrics).some(move => move.layer === "voz" && move.label === label), label)
  }
})

test("Baixa: four throws on the voice, one at a time, the room where it leaves the band alone", () => {
  const plan = roteiro("baixa")
  assert.equal(plan.length, AUTO_LEVELS.baixa.budget)
  assert.ok(plan.every(m => m.layer === "voz" && ["eco", "salao"].includes(m.kind)))
  const rooms = plan.filter(m => m.kind === "salao").map(m => [m.line, m.landMs])
  assert.deepEqual(rooms, [
    [lineAt(64_000), 67_000], // the last word before the solo rings in the room
    [lineAt(154_000), 157_000], // and the song's last line, over the outro
  ])
  for (let i = 1; i < plan.length; i++) assert.ok(plan[i].fromMs - 2 * BEAT >= plan[i - 1].tailMs, "one at a time")
  assert.ok(plan.every(m => !m.lush), "Baixa keeps the short throws")
})

test("the budget is spread over the song instead of spent on the first rests", () => {
  // Twelve equal rests, ten seconds apart: nothing makes one better than another.
  const even = Array.from({length: 12}, (_, i) => sung(30_000 + i * 12_000, `verso ${i}`, 2))
  const thirds = level => roteiro(level, even).filter(m => m.layer === "voz").map(m => Math.floor(m.landMs / (SONG_MS / 3)))
  assert.deepEqual(new Set(thirds("media")), new Set([0, 1, 2]), "Média reaches every third")
  assert.ok(roteiro("media", even).filter(m => m.layer === "voz").length <= AUTO_LEVELS.media.budget)
  const baixa = roteiro("baixa", even)
  assert.ok(baixa.at(-1).landMs - baixa[0].landMs > SONG_MS / 3, "Baixa's four are far apart")
  assert.ok(roteiro("alta", even).at(-1).landMs > SONG_MS * 2 / 3)
})

test("Média: two at once at most, long throws, a climb into the voice's return and a jet over the solo", () => {
  const plan = roteiro("media")
  assert.ok(plan.length >= 3 * AUTO_LEVELS.baixa.budget / 2 && plan.length <= AUTO_LEVELS.media.budget + AUTO_LEVELS.media.fillMax)
  // The return is on the bar: the climb, or the lows dropped for that bar, as the seed picks.
  const climb = plan.find(m => ["subida", "queda"].includes(m.kind) && m.landMs === 84_000)
  assert.deepEqual([climb.layer, climb.fromMs, climb.landMs, climb.label], ["banda", 82_000, 84_000, "a lua subiu"],
    "four beats up to the first sung beat after the solo, with no marker saying so")
  const jet = plan.find(m => ["jato", "phaser"].includes(m.kind) && m.fromMs >= 67_000 && m.landMs <= 84_000)
  assert.ok(jet, "the band alone gets the jet or the phaser: from a bar after the voice leaves to a bar before it is back")
  assert.ok(plan.at(-1).landMs > SONG_MS * 2 / 3)
  assert.ok(peak(plan) <= AUTO_LEVELS.media.atOnce)
  assert.ok(plan.filter(m => ["eco", "pingpong"].includes(m.kind)).every(m => m.lush), "Média's echoes ring long")
  assert.ok(plan.every(m => !["picote", "repete", "dub", "reverso", "tremolo"].includes(m.kind)), "the chops, the dub, the reverse echo and the tremolo are Alta's")
})

test("a phrase echo opens two local beats before the singer stops", () => {
  const beats = Array.from({length: 120}, (_, i) => i * 650)
  const lyrics = [{ms: 25000, voice_end_ms: 29000, end_ms: 29000, gap_ms: 2000, label: "silver turn"}]
  const settings = tuned("baixa", {salao: {on: false}})
  const plan = planRoteiro({lines: lyrics, beats, bpm: 120, durationMs: 70000, settings})
  assert.equal(plan[0].kind, "eco")
  assert.equal(plan[0].fromMs, 27700)
})

test("a refrain with room for a whole phrase gets a vocal echo within the same budget", () => {
  const lyrics = [
    sung(20_000, "silver spiral", 3), sung(24_000, "under the lantern", 3),
    sung(36_000, "silver spiral", 3), sung(40_000, "a different verse", 3),
  ]
  for (const seed of SEEDS) {
    const move = roteiro("alta", lyrics, seed).find(m => m.id === "voz@2")
    assert.ok(["eco", "pingpong"].includes(move?.kind), "a repeated phrase with room for two beats")
  }
  const onlyDub = tuned("alta", {eco: {on: false}, pingpong: {on: false}})
  assert.ok(tunedPlan(onlyDub, lyrics).every(m => !["eco", "pingpong"].includes(m.kind)))
})

test("Plateia goes to a refrão the floor already heard, never its first time", () => {
  // No rest anywhere: only the refrão is left to play with.
  const tight = song.filter(line => !filler(line.label)).map(line => ({...line, gap_ms: 100}))
  const handed = roteiro("media", tight).filter(m => m.kind === "plateia")
  assert.equal(handed.length, 1)
  assert.equal(handed[0].line.label, "vem dançar")
  assert.ok(handed[0].landMs > 36_000, "36 s is the first time the song sings it")
  assert.deepEqual([handed[0].fromMs, handed[0].landMs], [handed[0].line.ms - BEAT / 8, handed[0].line.ms])
  assert.deepEqual(roteiro("baixa", tight), [], "Baixa only throws on rests")
  assert.equal(roteiro("alta").filter(m => m.kind === "plateia").every(m => m.landMs > 36_000), true)
})

test("Alta remixes the whole song: three at once, something always sounding, every rest thrown", () => {
  const plan = roteiro("alta")
  assert.ok(plan.length >= 2.5 * roteiro("media").length, `${plan.length} moves at Alta`)
  const {share, quietBeats} = coverage(plan)
  assert.ok(share >= 0.75, `an effect sounds through ${Math.round(share * 100)}% of the song`)
  assert.ok(quietBeats <= 16, `the longest stretch with nothing is ${quietBeats} beats`)
  assert.equal(peak(plan), AUTO_LEVELS.alta.atOnce)
  // Every line end with a beat of rest gets a throw, the three taking turns.
  assert.deepEqual(plan.filter(m => m.id.startsWith("voz@")).map(m => m.line), restLines())
  assert.deepEqual(new Set(plan.filter(m => m.id.startsWith("voz@") && m.kind !== "salao").map(m => m.kind)), new Set(["eco", "pingpong", "dub"]))
  // Into the refrão: a climb or a roll lands on its first beat while the line before still rings.
  const into = plan.filter(m => m.landMs === 60_000 && ["subida", "repete", "queda"].includes(m.kind))
  assert.ok(into.length >= 1)
  const ringing = plan.find(m => m.layer === "voz" && m.line === lineAt(56_000))
  assert.ok(ringing.tailMs > into[0].fromMs, "thrown before the roll, ringing over the refrão's first beat")
  // Every kind of the remix plays somewhere in the song.
  for (const kind of ["varredura", "jato", "picote", "repete", "dub", "plateia", "queda", "reverso", "phaser", "tremolo"]) assert.ok(plan.some(m => m.kind === kind), kind)
  // A long intro and few sections: the radio runs eight beats into the first voice.
  const radio = roteiro("alta", song.slice(0, 6)).find(m => m.kind === "radio")
  assert.deepEqual([radio.id, radio.fromMs, radio.landMs], ["radio@20000", 16_000, 20_000])
})

// What a couple dancing needs from the two effects that stop or cut the record: a count they
// can use, on the marcação, and seldom. The library: the song, the song a little off the grid
// (as sung lines are), a crowded one and an instrumental.
const nudged = ms => song.map(line => ({...line, ms: line.ms + ms, end_ms: line.end_ms + ms, voice_end_ms: line.voice_end_ms + ms}))
const packed = Array.from({length: 30}, (_, i) => sung(20_000 + i * 4_000, i % 5 ? `verso ${i}` : "vem dançar", 2))
const library = [song, nudged(40), nudged(200), packed, [sung(30_000, "[Música]", 4), sung(120_000, "[Música]", 4)]]
const BAR = 4 * BEAT
const sungOver = (lines, fromMs, toMs) => lineSpans(lines, SONG_MS).some(span => !filler(span.line.label) && span.fromMs < toMs && span.stopMs > fromMs)

test("Repete is rare and countable: at most the level's few, one bar into a section's one, 2 or 4 plays", () => {
  assert.deepEqual(AUTO_LEVEL_ORDER.map(level => AUTO_LEVELS[level].repeteMax), [0, 0, 2])
  let seen = 0
  const slices = new Set()
  for (const lines of library) for (const level of AUTO_LEVEL_ORDER) for (let seed = 0; seed < 30; seed++) {
    const plan = roteiro(level, lines, seed), rolls = plan.filter(m => m.kind === "repete")
    assert.ok(rolls.length <= AUTO_LEVELS[level].repeteMax, `${rolls.length} Repete at ${level}, seed ${seed}`)
    const turns = sections(lineSpans(lines, SONG_MS), BEAT).map(turn => turn.span.fromMs)
    for (const move of rolls) {
      seen++
      slices.add(move.sliceBeats)
      assert.deepEqual([move.fromMs % BAR, move.landMs - move.fromMs], [0, BAR], "one bar, from a bar's downbeat")
      const one = turns.find(ms => Math.abs(ms - move.landMs) <= BEAT / 4)
      assert.ok(one != null && one - move.landMs >= -BEAT / 8, `${move.id} ends on a section's first sung beat`)
      // The engine plays it whole from there: the slice 2 or 4 times, the first one the record itself.
      const spot = sizeSpot(plannedSpot("repete", move, {positionMs: move.fromMs - BAR, bpm: 120, durationMs: SONG_MS}), {bpm: 120})
      const {plays, sliceMs} = planFor(spot, {bpm: 120})
      assert.ok([2, 4].includes(plays) && plays * sliceMs === BAR, `${plays} plays of ${sliceMs} ms`)
    }
  }
  assert.ok(seen > 20, "the library does get its Repetes")
  assert.deepEqual(slices, new Set([1, 2]), "a beat four times or two beats twice, as the seed picks")
  // A section whose first word is off the bar's one gets none: there is no count to land on.
  for (let seed = 0; seed < 30; seed++) assert.ok(roteiro("alta", nudged(200), seed).every(m => m.kind !== "repete"))
})

test("Picote is two whole bars on the marcação, a few per record, only while the band plays alone", () => {
  assert.deepEqual(AUTO_LEVEL_ORDER.map(level => AUTO_LEVELS[level].picoteMax), [0, 0, 4])
  let seen = 0, intoReturn = 0
  for (const lines of library) for (const level of AUTO_LEVEL_ORDER) for (let seed = 0; seed < 30; seed++) {
    const chops = roteiro(level, lines, seed).filter(m => m.kind === "picote")
    assert.ok(chops.length <= AUTO_LEVELS[level].picoteMax, `${chops.length} Picote at ${level}, seed ${seed}`)
    for (const move of chops) {
      seen++
      assert.deepEqual([move.fromMs % BAR, move.landMs - move.fromMs], [0, 8 * BEAT], `${move.id}: eight beats from a bar's downbeat`)
      assert.equal(sungOver(lines, move.fromMs, move.landMs), false, `${move.id} chops no sung line`)
      if (lines === song && move.landMs === 84_000) intoReturn++
    }
  }
  assert.ok(seen > 100)
  assert.ok(intoReturn > 0, "the eight beats before the voice is back from the solo")
})

test("Queda do grave is one bar that ends on a one: into a section on the bar instead of the climb, or a phrase's last bar in a solo", () => {
  assert.deepEqual(AUTO_LEVEL_ORDER.map(level => AUTO_LEVELS[level].quedaMax), [0, 1, 3])
  let intoTurn = 0, inSolo = 0
  for (const lines of library) for (const level of AUTO_LEVEL_ORDER) for (let seed = 0; seed < 30; seed++) {
    const plan = roteiro(level, lines, seed), drops = plan.filter(m => m.kind === "queda")
    assert.ok(drops.length <= AUTO_LEVELS[level].quedaMax, `${drops.length} Queda at ${level}, seed ${seed}`)
    const turns = sections(lineSpans(lines, SONG_MS), BEAT).map(turn => turn.span.fromMs)
    for (const move of drops) {
      assert.deepEqual([move.id, move.layer, move.fromMs % BAR, move.landMs - move.fromMs, move.tailMs],
        [`queda@${move.landMs}`, "banda", 0, BAR, move.landMs], "one bar, from a bar's downbeat to the next one")
      const one = turns.find(ms => Math.abs(ms - move.landMs) <= BEAT / 4)
      if (one != null) {
        intoTurn++
        assert.ok(one - move.landMs >= -BEAT / 8, `${move.id} ends on a section's first sung beat`)
        assert.ok(plan.every(m => m.kind !== "subida" || m.landMs !== one), `${move.id}: one way into a turn, the drop or the climb`)
      } else {
        inSolo++
        assert.equal(move.landMs % (8 * BEAT), 0, `${move.id} ends on a phrase's downbeat`)
        assert.equal(sungOver(lines, move.fromMs, move.landMs + BAR), false, `${move.id}: the band alone, and still alone a bar later`)
      }
    }
  }
  assert.ok(intoTurn > 50 && inSolo > 50, `into a turn ${intoTurn}, in a solo ${inSolo}`)
  // A section whose first word is off the bar keeps its climb: there is no "one" to slam back on.
  for (let seed = 0; seed < 30; seed++) {
    const turns = new Set(sections(lineSpans(nudged(200), SONG_MS), BEAT).map(turn => Math.round(turn.span.fromMs / BAR) * BAR))
    assert.ok(roteiro("alta", nudged(200), seed).every(m => m.kind !== "queda" || !turns.has(m.landMs)))
  }
})

test("Eco reverso rises for two beats into a line the voice comes back on, a couple per record at Alta only", () => {
  assert.deepEqual(AUTO_LEVEL_ORDER.map(level => AUTO_LEVELS[level].reversoMax), [0, 0, 2])
  let seen = 0
  for (const lines of library) for (const level of AUTO_LEVEL_ORDER) for (let seed = 0; seed < 30; seed++) {
    const swells = roteiro(level, lines, seed).filter(m => m.kind === "reverso")
    assert.ok(swells.length <= AUTO_LEVELS[level].reversoMax, `${swells.length} Eco reverso at ${level}, seed ${seed}`)
    const spans = lineSpans(lines, SONG_MS).filter(span => !filler(span.line.label))
    for (const move of swells) {
      seen++
      const at = spans.findIndex(span => span.line === move.line)
      assert.deepEqual([move.id, move.layer, move.landMs, move.landMs - move.fromMs, move.tailMs],
        [`reverso@${lines.indexOf(move.line)}`, "voz", spans[at].fromMs, REVERSO_BEATS * BEAT, move.landMs], "the swell ends on the line's first word")
      assert.ok(at === 0 || move.fromMs >= spans[at - 1].stopMs, `${move.id} rises in a rest, not over the line before`)
      // The engine plays it there, whole.
      const spot = sizeSpot(plannedSpot("reverso", move, {positionMs: move.fromMs - BAR, bpm: 120, durationMs: SONG_MS}), {bpm: 120})
      assert.deepEqual([spot.startMs, spot.endMs, spot.anchor, planFor(spot, {bpm: 120}).swellMs], [move.fromMs, move.landMs, "voz", 2 * BEAT])
    }
  }
  assert.ok(seen > 100)
})

test("the Tremolo is whole bars from a bar's downbeat; Baixa has none of the four and Média only the Queda and the Phaser", () => {
  const seen = {baixa: new Set(), media: new Set(), alta: new Set()}
  for (const lines of library) for (const level of AUTO_LEVEL_ORDER) for (let seed = 0; seed < 30; seed++) {
    for (const move of roteiro(level, lines, seed)) {
      seen[level].add(move.kind)
      if (move.kind === "tremolo") assert.deepEqual([move.fromMs % BAR, (move.landMs - move.fromMs) % BAR], [0, 0], `${move.id}: whole bars`)
      if (move.kind === "phaser") assert.ok(move.landMs - move.fromMs >= BAR, `${move.id}: a bar or more`)
    }
  }
  const fresh = level => ["queda", "reverso", "phaser", "tremolo"].filter(kind => seen[level].has(kind))
  assert.deepEqual([fresh("baixa"), fresh("media"), fresh("alta")], [[], ["queda", "phaser"], ["queda", "reverso", "phaser", "tremolo"]])
})

test("a throw goes to the refrão first: of two lines with the same rest, the one the song sings again", () => {
  // Baixa spends 4 throws; eight lines rest alike, and only "ai meu amor" comes back.
  const at = (ms, label) => ({ms, end_ms: ms + 2_000, voice_end_ms: ms + 2_000, gap_ms: 2_000, label})
  const lines = [at(20_000, "primeiro verso"), at(26_000, "ai meu amor"), at(32_000, "segundo verso"), at(38_000, "terceiro verso"),
    at(44_000, "ai meu amor"), at(50_000, "quarto verso"), at(56_000, "quinto verso"), at(62_000, "ai meu amor")]
  let hooks = 0, loads = 0
  for (let seed = 0; seed < 30; seed++) {
    const throws = planRoteiro({lines, bpm: 120, durationMs: 90_000, level: "baixa", seed}).filter(move => move.layer === "voz")
    hooks += throws.filter(move => move.label === "ai meu amor").length
    loads += throws.length
  }
  // Three refrão lines in eight: by chance a throw would land on one 3 times in 8.
  assert.ok(hooks / loads > 0.6, `${hooks} of ${loads} throws on the refrão`)
})

test("the Picote is never a bed: a record the voice does not come back on gets no chop", () => {
  // Placed anywhere, a chop is a skipping CD: only the bars into a voice's return take one.
  for (const lines of [[], [{ms: 12_000, label: "esta é a voz"}], [{ms: 12_000, end_ms: 14_000, label: "uma linha só"}]]) {
    for (let seed = 0; seed < 20; seed++) {
      const plan = planRoteiro({lines, bpm: 120, durationMs: 96_000, level: "alta", seed})
      assert.equal(plan.filter(move => move.kind === "picote").length, 0, `${lines.length} lines, seed ${seed}`)
      assert.ok(plan.some(move => move.layer === "banda"), "the beds still fill the record")
    }
  }
})

test("a Picote before a return leaves every sustained voice intact", () => {
  const lines = [{ms: 30_000, end_ms: 32_000, label: "outro verso"},
    {ms: 56_000, end_ms: 57_000, label: "volta da voz"}]
  // Which moves a load gets is the seed's: over ten loads the return gets its Picote, and none cuts the sustained voice.
  const seeds = Array.from({length: 10}, (_, seed) => seed)
  const chops = lines => seeds.flatMap(seed => planRoteiro({lines, bpm: 120, durationMs: 96_000, level: "alta", seed}))
    .filter(move => move.kind === "picote")
  assert.ok(chops(lines).some(move => move.landMs === 56_000), "the band has two clear bars before the voice returns")
  const sustained = {ms: 20_000, end_ms: 65_000, label: "a voz continua"}
  assert.equal(chops([sustained, ...lines]).some(move => move.fromMs < sustained.end_ms && move.landMs > sustained.ms), false)
})


test("the bars are the record's own: Repete and Picote follow its grid phase", () => {
  // The grid starts 300 ms in and the voice with it.
  for (let seed = 0; seed < 20; seed++) {
    const plan = planRoteiro({lines: nudged(300), bpm: 120, durationMs: SONG_MS, level: "alta", seed, gridPhaseMs: 300})
    const cut = plan.filter(m => ["picote", "repete"].includes(m.kind))
    assert.ok(cut.length > 0)
    for (const move of cut) assert.equal((move.fromMs - 300) % BAR, 0, move.id)
  }
})

test("each load its own remix: the same seed plans the same roteiro, another seed another", () => {
  assert.deepEqual(roteiro("alta", song, 7), roteiro("alta", song, 7))
  const sig = m => `${m.kind}@${m.fromMs}`
  const shared = seed => {
    const one = new Set(roteiro("alta", song, seed).map(sig)), other = roteiro("alta", song, seed + 1).map(sig)
    return other.filter(s => one.has(s)).length / other.length
  }
  const loads = Array.from({length: 10}, (_, seed) => shared(seed + 1))
  assert.ok(loads.filter(share => share < 0.6).length >= 8, `most moves differ from one load to the next: ${loads.map(share => share.toFixed(2))}`)
  // What carries the song stays: every rest is thrown and the solo gets its jet, whatever the seed.
  for (const seed of [1, 2, 3]) {
    const plan = roteiro("alta", song, seed)
    assert.equal(plan.filter(m => m.id.startsWith("voz@")).length, restLines().length)
    assert.ok(coverage(plan).share >= 0.7, `seed ${seed}`)
  }
})

test("at every level two moves of one group never meet, no two voice hits land together, and no more sound at once than the level stacks", () => {
  // Rests of two beats on every line, four seconds apart: each echo rings past the next line's throw.
  const crowded = Array.from({length: 30}, (_, i) => sung(20_000 + i * 4_000, i % 5 ? `verso ${i}` : "vem dançar", 2))
  for (const lines of [song, crowded]) {
    for (const level of AUTO_LEVEL_ORDER) for (const seed of [0, 5]) {
      const plan = roteiro(level, lines, seed), rules = AUTO_LEVELS[level]
      assert.ok(plan.length > 0)
      assert.ok(peak(plan) <= rules.atOnce, `${level}: at most ${rules.atOnce} at once`)
      for (const [i, early] of plan.entries()) {
        for (const late of plan.slice(i + 1)) {
          if (early.layer === "voz" && late.layer === "voz") {
            assert.ok(Math.abs(late.landMs - early.landMs) >= BEAT, `${early.id} and ${late.id} hit apart (${level})`)
          }
          if (FX_GROUP[early.kind] !== FX_GROUP[late.kind] && rules.layered) continue
          const [first, second] = early.fromMs <= late.fromMs ? [early, late] : [late, early]
          assert.ok(second.fromMs - 2 * BEAT >= first.tailMs, `${first.id} is over before ${second.id} is armed (${level})`)
        }
      }
    }
  }
})

test("every voice move is one the engine takes, with the tail the engine will play", () => {
  for (const move of roteiro("alta").filter(m => m.layer === "voz")) {
    // Armed as the booth arms it: two beats or more ahead of the move, with only its own line.
    const positionMs = move.fromMs - 4 * BEAT
    const spot = findSpot(move.kind, {positionMs, bpm: 120, lyrics: [move.line], durationMs: SONG_MS})
    const sized = sizeSpot(move.lush ? {...spot, lush: true} : spot, {bpm: 120, durationMs: SONG_MS, earliestMs: positionMs + 120})
    assert.equal(sized.startMs, move.fromMs, `${move.id} starts where the engine starts it`)
    assert.equal(planFor(sized, {bpm: 120}).tailEndMs, move.tailMs, `${move.id} tail`)
    // An echo catches whole words, up to the voice's stop: never the last syllable alone.
    if (["eco", "pingpong"].includes(move.kind)) {
      assert.ok(sized.catchBeats >= 1 && sized.stopMs === move.landMs, `${move.id} catches ${sized.catchBeats} beats`)
    }
  }
})

test("lyrics the voice step never refined still get the refrão and the return from the solo", () => {
  const raw = song.map(({ms, end_ms, label}) => ({ms, end_ms, label}))
  const media = roteiro("media", raw)
  assert.deepEqual(media.filter(m => m.layer === "voz").map(m => m.kind), ["plateia"], "no measured rest, no throw")
  // Six band moves a record at Média: which sections get one is the seed's, the return from the solo most loads.
  const returns = SEEDS.filter(seed => roteiro("media", raw, seed).some(m => ["subida", "queda"].includes(m.kind) && m.landMs === 84_000))
  assert.ok(returns.length >= 20, `the return from the solo, in ${returns.length} of 30 loads`)
  assert.deepEqual(roteiro("baixa", raw), [])
})

test("a marked section still gets its climb", () => {
  // A record with no solo and no refrão back: the DJ's own chorus mark is the section.
  const marker = {type: "cue", source: "manual", role: "chorus", ms: 80_000}
  const plan = planRoteiro({lines: song.slice(0, 6), markers: [marker], bpm: 120, durationMs: SONG_MS, level: "media"})
  const climb = plan.find(m => m.kind === "subida")
  assert.deepEqual([climb.id, climb.fromMs, climb.landMs, climb.label], ["subida@80000", 78_000, 80_000, null])
})

test("no tempo, no plan; a move keeps its id across re-plans, levels and seeds", () => {
  assert.deepEqual(planRoteiro({lines: song, bpm: 0}), [])
  assert.deepEqual(roteiro("alta"), roteiro("alta"))
  const ids = (level, seed = 0) => roteiro(level, song, seed).map(m => m.id)
  assert.equal(new Set(ids("alta")).size, ids("alta").length)
  // The moment, not the effect: a throw is voz@<line>, a refrão plateia@<line>, the swell into a
  // line reverso@<line>, a band move kind@<landing>.
  assert.ok(roteiro("alta").every(m => m.id === (m.layer === "voz"
    ? `${["plateia", "reverso"].includes(m.kind) ? m.kind : "voz"}@${song.indexOf(m.line)}` : `${m.kind}@${m.landMs}`)))
  const throws = level => ids(level).filter(id => id.startsWith("voz@"))
  assert.ok(throws("baixa").every(id => ids("alta").includes(id) && ids("alta", 9).includes(id)), "a skipped throw stays skipped at Alta, whatever it became")
})

test("each level says what it does, for the booth to show", () => {
  for (const level of ["baixa", "media"]) {
    const {description, budget, fillMax} = AUTO_LEVELS[level]
    assert.ok(description.includes(`Até ${budget + fillMax}`), `${level} states its most`)
  }
  assert.match(AUTO_LEVELS.baixa.description, /só na voz/)
  assert.match(AUTO_LEVELS.alta.description, /faixa inteira/)
  assert.match(AUTO_LEVELS.alta.description, /três efeitos juntos/)
  assert.match(AUTO_LEVELS.alta.description, /remix diferente/)
  // What the dancers are promised is on the label, with the numbers the roteiro keeps.
  const {description, picoteMax, repeteMax, quedaMax, reversoMax} = AUTO_LEVELS.alta
  assert.match(description, new RegExp(`queda do grave[^.]*um compasso[^.]*até ${quedaMax} por faixa`, "i"))
  assert.match(description, new RegExp(`reverso[^.]*primeira palavra[^.]*até ${reversoMax} por faixa`, "i"))
  assert.match(AUTO_LEVELS.media.description, new RegExp(`queda do grave por um compasso, até ${AUTO_LEVELS.media.quedaMax} por faixa`))
  assert.doesNotMatch(AUTO_LEVELS.media.description, /reverso|tremolo/i)
  assert.doesNotMatch(AUTO_LEVELS.baixa.description, /queda|reverso|phaser|tremolo/i)
  assert.match(description, new RegExp(`picote nos 8 tempos antes de a voz voltar[^.]*até ${picoteMax} por faixa`, "i"))
  assert.match(description, new RegExp(`repete[^.]*2 ou 4 vezes[^.]*até ${repeteMax} por faixa`, "i"))
  for (const level of AUTO_LEVEL_ORDER) assert.equal("chop" in AUTO_LEVELS[level], false)
})

// The DJ's own tuning (fx_settings.js) over a level: what is off, how much of each, the ceilings, the mix.
const tuned = (level, effects = {}, mix = {}) => Object.entries(mix).reduce((s, [key, value]) => setMix(s, key, value),
  Object.entries(effects).reduce((s, [kind, patch]) => setEffect(s, kind, patch), setLevel(defaultFxSettings(), level)))
const tunedPlan = (settings, lines = song, seed = 0) => planRoteiro({lines, bpm: 120, durationMs: SONG_MS, settings, seed})
const SEEDS = Array.from({length: 30}, (_, seed) => seed)
// How many moves of each kind a tuning plans over the library, every seed.
function kindCounts(settings) {
  const counts = {}
  for (const lines of library) for (const seed of SEEDS) for (const m of tunedPlan(settings, lines, seed)) counts[m.kind] = (counts[m.kind] || 0) + 1
  return counts
}

test("settings with nothing tuned plan exactly what their level plans, whatever `level` says", () => {
  for (const level of AUTO_LEVEL_ORDER) for (const lines of library) for (const seed of [0, 1, 2]) {
    assert.deepEqual(planRoteiro({lines, bpm: 120, durationMs: SONG_MS, level: "baixa", settings: tuned(level), seed}), roteiro(level, lines, seed))
  }
})

test("an effect the DJ turned off never sounds, in any lane, at any seed", () => {
  for (const kind of ONE_CLICK_FX) {
    const counts = kindCounts(tuned("alta", {[kind]: {on: false}}))
    assert.equal(counts[kind] ?? 0, 0, `${kind} is off`)
    assert.ok(Object.keys(counts).length >= ONE_CLICK_FX.length - 2, `the rest still play without ${kind}`)
  }
  assert.deepEqual(Object.keys(kindCounts(tuned("alta"))).sort(), [...ONE_CLICK_FX].sort(), "with nothing off the library hears every effect")
  // Baixa with its only throw off: the room is what is left.
  assert.deepEqual(Object.keys(kindCounts(tuned("baixa", {eco: {on: false}}))), ["salao"])
  assert.deepEqual(kindCounts(tuned("baixa", {eco: {on: false}, salao: {on: false}})), {})
})

test("muito and pouco shift each effect's share of the library", () => {
  const share = (effects, kind, level = "alta") => {
    const counts = kindCounts(tuned(level, effects)), total = Object.values(counts).reduce((a, b) => a + b, 0)
    return (counts[kind] || 0) / total
  }
  // The throws: who takes more turns on the line ends.
  const ecoUp = {eco: {amount: "muito"}, pingpong: {amount: "pouco"}, dub: {amount: "pouco"}}
  const ecoDown = {eco: {amount: "pouco"}, pingpong: {amount: "muito"}, dub: {amount: "muito"}}
  assert.ok(share(ecoUp, "eco") > 1.5 * share(ecoDown, "eco"), `eco ${share(ecoUp, "eco")} vs ${share(ecoDown, "eco")}`)
  assert.ok(share(ecoUp, "eco") > share({}, "eco") && share({}, "eco") > share(ecoDown, "eco"))
  assert.ok(share(ecoDown, "pingpong") > 1.3 * share(ecoUp, "pingpong"))
  // The beds: which one fills the quiet stretches (two beds of one group never follow each other, so they still mix).
  const sweep = {varredura: {amount: "muito"}, jato: {amount: "pouco"}}, jet = {varredura: {amount: "pouco"}, jato: {amount: "muito"}}
  assert.ok(share(sweep, "varredura") > 1.15 * share(jet, "varredura"), `varredura ${share(sweep, "varredura")} vs ${share(jet, "varredura")}`)
  assert.ok(share(jet, "jato") > 1.15 * share(sweep, "jato"))
  // The moments the budget chooses among: a climb worth more is chosen more (Média has 12 to spend).
  for (const kind of ["subida", "salao", "repete"]) {
    const level = kind === "repete" ? "alta" : "media"
    const more = share({[kind]: {amount: "muito"}}, kind, level), less = share({[kind]: {amount: "pouco"}}, kind, level)
    assert.ok(more > 1.15 * less, `${kind}: ${more} vs ${less}`)
  }
})

test("the DJ's ceilings hold: never more Repete, Picote or Plateia in a record than asked", () => {
  for (const [kind, cap] of [["repete", 1], ["picote", 2], ["picote", 6], ["plateia", 1], ["plateia", 2], ["repete", 0], ["picote", 0], ["plateia", 0],
    ["queda", 1], ["queda", 2], ["queda", 0], ["reverso", 1], ["reverso", 0]]) {
    let most = 0
    for (const lines of library) for (const seed of SEEDS) {
      most = Math.max(most, tunedPlan(tuned("alta", {[kind]: {cap}}), lines, seed).filter(m => m.kind === kind).length)
    }
    assert.ok(most <= cap && (cap === 0 || cap === 6 || most === cap), `${kind} capped at ${cap}: ${most}`)
  }
  // A ceiling raised on a level that never plays the effect raises nothing.
  assert.equal(kindCounts(tuned("media", {picote: {cap: 6}, repete: {cap: 2}})).picote ?? 0, 0)
})

test("the mix is the DJ's: how many per record, how many at once, the rest a throw needs and the free start", () => {
  const fromSong = plan => plan.filter(m => m.id.startsWith("voz@") || m.id.startsWith("plateia@") || m.label != null || ["subida", "radio"].includes(m.kind))
  for (const lines of library) for (const seed of [0, 1, 2]) {
    assert.ok(tunedPlan(tuned("media", {}, {budget: 4}), lines, seed).length <= 4 + AUTO_LEVELS.media.fillMax)
    assert.ok(fromSong(tunedPlan(tuned("alta", {}, {budget: 8}), lines, seed)).length <= 8)
    const alone = tunedPlan(tuned("alta", {}, {atOnce: 1}), lines, seed).sort((a, b) => a.fromMs - b.fromMs)
    for (let i = 1; i < alone.length; i++) assert.ok(alone[i].fromMs - 2 * BEAT >= alone[i - 1].tailMs, `one at a time: ${alone[i].id}`)
    const late = tunedPlan(tuned("alta", {}, {introBeats: 64}), lines, seed)
    assert.ok(late.every(m => m.fromMs >= 64 * BEAT - BEAT / 2), "nothing in the free start")
    const rested = tunedPlan(tuned("alta", {}, {minGapBeats: 2}), lines, seed).filter(m => m.id.startsWith("voz@"))
    assert.ok(rested.every(m => lineSpans(lines, SONG_MS).find(s => s.line === m.line).gapMs >= 2 * BEAT), "only rests of two beats")
  }
  assert.ok(tunedPlan(tuned("media", {}, {budget: 24})).length > roteiro("media").length)
  assert.ok(tunedPlan(tuned("alta", {}, {introBeats: 0}))[0].fromMs < roteiro("alta")[0].fromMs + 1)
  // Alta stacks three; told two, it never passes two.
  const most = settings => Math.max(...library.flatMap(lines => SEEDS.map(seed => {
    const plan = tunedPlan(settings, lines, seed)
    return Math.max(0, ...plan.map(m => plan.filter(o => o.fromMs <= m.fromMs && m.fromMs < o.tailMs).length))
  })))
  assert.deepEqual([most(tuned("alta")), most(tuned("alta", {}, {atOnce: 2}))], [3, 2])
})

test("an explicit per-track limit includes the band beds as well as the chosen moments", () => {
  const lines = Array.from({length: 20}, (_, i) => sung(18_000 + i * 8_000, `verso ${i}`, 2))
  const plan = (settings, lyrics = lines) => planRoteiro({settings, lines: lyrics, bpm: 120, durationMs: 480_000, seed: 1})
  for (const level of ["media", "alta"]) {
    const base = setLevel(defaultFxSettings(), level)
    assert.ok(plan(base).length > 4)
    assert.equal(plan(setMix(base, "budget", 4)).length, 4)
  }
  const alta = setLevel(defaultFxSettings(), "alta")
  assert.ok(plan(alta, []).length > 48, "a preset can fill the full instrumental")
  assert.equal(plan(setMix(alta, "budget", 48), []).length, 48)
})

test("a tuned roteiro still keeps the engine's laws, and the same seed plans it the same", () => {
  const settings = tuned("alta", {eco: {amount: "muito"}, dub: {amount: "pouco"}, varredura: {amount: "muito"}, salao: {amount: "pouco"},
    subida: {on: false}}, {atOnce: 2, budget: 32})
  for (const lines of library) for (const seed of [0, 1, 2, 3]) {
    const plan = tunedPlan(settings, lines, seed)
    assert.deepEqual(plan, tunedPlan(settings, lines, seed))
    for (const [i, a] of plan.entries()) for (const b of plan.slice(i + 1)) {
      const touch = a.fromMs - 2 * BEAT < b.tailMs && b.fromMs - 2 * BEAT < a.tailMs
      assert.ok(!(FX_GROUP[a.kind] === FX_GROUP[b.kind] && touch), `${a.id} and ${b.id} share a group`)
    }
    for (const m of plan) assert.ok(plan.filter(o => o.fromMs <= m.fromMs && m.fromMs < o.tailMs).length <= 2, `${m.id}: two at once at most`)
  }
})

test("the export report follows the booth grid and can include records with no lyrics", () => {
  const path = join(mkdtempSync(join(tmpdir(), "roteiro-")), "export.json")
  const phase = 300, markers = [{type: "intro", ms: phase}]
  const lines = Array.from({length: 20}, (_, i) => ({
    ms: phase + 16_000 + i * 8_000, end_ms: phase + 18_000 + i * 8_000, label: `verso ${i}`,
  }))
  writeFileSync(path, JSON.stringify([{bpm: 120, duration_ms: 200_000, markers, lines}, {bpm: 120, duration_ms: 120_000}]))
  const run = (...args) => execFileSync(process.execPath, [new URL("./support/roteiro_stats.mjs", import.meta.url).pathname, ...args],
    {env: {...process.env, ROTEIRO_EXPORT: path}, encoding: "utf8"})
  const transcribed = run()
  assert.match(transcribed, /^1 tracks with lyrics, tempo and length/)
  // A Repete needs a turn on the grid's own bar (300 ms in): any at all says the phase was read.
  assert.match(transcribed, /== alta[^=]*most in one track: picote \d+, repete [12]/)
  const all = run("--all-tracks")
  assert.match(all, /^2 tracks with tempo and length/)
  assert.match(all, /== media\n tracks with no move: 0 \(0%\); with at least one: 100%/)
  assert.match(all, /== alta[^=]*most in one track: picote \d+, repete [12]/)
})

test("the measurement harness reads an export and prints counts, never a line", () => {
  const path = join(mkdtempSync(join(tmpdir(), "roteiro-")), "export.json")
  writeFileSync(path, JSON.stringify([{bpm: 120, duration_ms: SONG_MS, markers: [], lines: song}, {bpm: 100, duration_ms: 90_000, lines: []}]))
  const out = execFileSync(process.execPath, [new URL("./support/roteiro_stats.mjs", import.meta.url).pathname],
    {env: {...process.env, ROTEIRO_EXPORT: path}, encoding: "utf8"})
  assert.match(out, /^1 tracks with lyrics/)
  for (const level of AUTO_LEVEL_ORDER) assert.match(out, new RegExp(`== ${level}\\n tracks with no move: 0 `))
  assert.match(out, /== alta[^=]*with two moves of one group overlapping \(must be 0\): 0/)
  const [, picotes, repetes] = /== alta[^=]*most in one track: picote (\d+), repete (\d+)/.exec(out)
  assert.ok(picotes >= 1 && picotes <= AUTO_LEVELS.alta.picoteMax && repetes <= AUTO_LEVELS.alta.repeteMax, `picote ${picotes}, repete ${repetes}`)
  assert.match(out, /== media[^=]*most in one track: picote 0, repete 0; the other ceilings: queda [01], reverso 0/)
  const [, quedas, reversos] = /== alta[^=]*the other ceilings: queda (\d+), reverso (\d+)/.exec(out)
  assert.ok(quedas <= AUTO_LEVELS.alta.quedaMax && reversos <= AUTO_LEVELS.alta.reversoMax, `queda ${quedas}, reverso ${reversos}`)
  assert.match(out, /== alta[^=]*time with an effect sounding \(16 beats in to the last 8\): median \d+%/)
  assert.ok(song.every(line => !out.includes(line.label)))
  // With the DJ's tuning (level aside), it measures the tuned roteiro.
  const noEcho = execFileSync(process.execPath, [new URL("./support/roteiro_stats.mjs", import.meta.url).pathname],
    {env: {...process.env, ROTEIRO_EXPORT: path, ROTEIRO_SETTINGS: JSON.stringify({effects: {eco: {on: false}}})}, encoding: "utf8"})
  assert.match(out, /== alta[^=]*kinds: [^\n]*\beco \d/)
  assert.doesNotMatch(noEcho, /kinds: [^\n]*\beco \d/)
  assert.match(noEcho, /== alta[^=]*kinds: [^\n]*\bdub \d/)
})

test("the pauta shows the roteiro around the needle: next with its count, later, and what sounds", async () => {
  const {pautaItems} = await import("../../assets/js/dj/fx_roteiro.js")
  const moves = [
    {id: "voz@0", layer: "voz", kind: "eco", fromMs: 23_750, landMs: 24_000, tailMs: 25_000, label: "olha o salão"},
    {id: "voz@1", layer: "voz", kind: "pingpong", fromMs: 27_750, landMs: 28_000, tailMs: 29_000, label: "luz no céu"},
    {id: "subida@30000", layer: "banda", kind: "subida", fromMs: 28_000, landMs: 30_000, tailMs: 30_000, label: null},
  ]
  // 120 BPM: the window runs 1 s behind to 8 s ahead of 23 s.
  const {items, playhead} = pautaItems({plan: moves, positionMs: 23_000, bpm: 120})
  assert.equal(playhead, 2 / 18)
  assert.deepEqual(items.map(i => [i.name, i.state]), [["Eco voz", "next"], ["Ping-pong", "later"], ["Subida", "later"]])
  assert.equal(items[0].beatsLeft, 2)
  const climb = items.find(i => i.kind === "subida")
  assert.ok(climb.x0 < climb.x1, "a band move runs from its start to its hit")

  const sounding = pautaItems({plan: moves, positionMs: 23_900, bpm: 120,
    live: {eco: {state: "on", startMs: 23_750, endMs: 24_000, moveId: "voz@0"}}, skipped: new Set(["subida@30000"])})
  assert.deepEqual(sounding.items.map(i => [i.name, i.state]), [["Eco voz", "on"], ["Ping-pong", "next"], ["Subida", "skipped"]])
  // The remix kinds have their names on the pauta too.
  const bed = pautaItems({plan: [{id: "varredura@26000", layer: "banda", kind: "varredura", fromMs: 22_000, landMs: 26_000, tailMs: 26_000}],
    positionMs: 21_000, bpm: 120})
  assert.deepEqual(bed.items.map(i => [i.name, i.layer]), [["Varredura", "banda"]])
})

test("an effect a hand armed outside the roteiro still shows on the pauta", async () => {
  const {pautaItems} = await import("../../assets/js/dj/fx_roteiro.js")
  const {items} = pautaItems({plan: [], positionMs: 10_000, bpm: 120,
    live: {radio: {state: "armed", startMs: 11_000, endMs: 14_000, label: null}}})
  assert.deepEqual(items.map(i => [i.name, i.layer, i.state, i.hand]), [["Rádio", "banda", "armed", true]])
})
