// One effect, one row. Every list the booth keeps about its one-click effects is read from
// here, so a new effect is a row, its sound (one_click_fx.js), its entry in the sheet
// (fx_catalog.js) and, if Auto counts it, its ceiling (fx_settings.js). A forgotten trait
// fails test/js/dj_fx_traits.test.mjs instead of playing without its guard.
//   name    what the DJ reads; a voice move's has to fit its chip on the pauta (84 px at the
//           narrowest, pauta_view.js chipWidth): "Reverso", not "Eco reverso"
//   lane    "voz" or "banda": two effects of one lane are judged against each other
//   group   what it drives; two effects of one group never sound together on a deck
//   peaks   it can lift a peak over the record's own, so the remix headroom watches it
//   bus     the bus of its own it sounds through, beside the dry
//   takes   "filters" or "dry": the part of the deck it holds, one at a time, and a
//           transition takes back
//   shape   "throw"  hangs on a line's last syllable and rings into the rest
//           "bed"    a block of the band on the phrase grid, or where the roteiro put it
//   catches a throw that repeats the line's last words (catchBeats)
//   whole   it plays its whole passage or not at all: no late entrance after a seek
//   solo    an optional colour of a passage the band plays alone; one at a time, and a
//           transition takes it back too
const TABLE = {
  eco: {name: "Eco voz", lane: "voz", group: "eco", peaks: true, bus: "echo", shape: "throw", catches: true},
  salao: {name: "Salão", lane: "voz", group: "salao", peaks: true, bus: "room", shape: "throw"},
  radio: {name: "Rádio", lane: "banda", group: "filtro", peaks: true, takes: "filters"},
  plateia: {name: "Plateia", lane: "voz", group: "voz", peaks: false},
  // A high-pass (Subida, Queda) cuts level, yet it turns a hot record's flat tops into spikes over its own peak.
  subida: {name: "Subida", lane: "banda", group: "filtro", peaks: true, takes: "filters", shape: "bed"},
  pingpong: {name: "Ping-pong", lane: "voz", group: "pingpong", peaks: true, bus: "pingpong", shape: "throw", catches: true},
  dub: {name: "Dub", lane: "voz", group: "dub", peaks: true, bus: "dub", shape: "throw"},
  jato: {name: "Jato", lane: "banda", group: "jato", peaks: true, bus: "jato", shape: "bed"},
  varredura: {name: "Varredura", lane: "banda", group: "filtro", peaks: true, takes: "filters", shape: "bed"},
  repete: {name: "Repete", lane: "banda", group: "seco", peaks: false, bus: "repete", takes: "dry", shape: "bed", whole: true},
  queda: {name: "Queda do grave", lane: "banda", group: "grave", peaks: true, shape: "bed"},
  reverso: {name: "Reverso", lane: "voz", group: "reverso", peaks: false, bus: "reverso"},
  phaser: {name: "Phaser", lane: "banda", group: "phaser", peaks: false, bus: "phaser", shape: "bed"},
  tremolo: {name: "Tremolo", lane: "banda", group: "seco", peaks: false, takes: "dry", shape: "bed"},
  horizonte: {name: "Horizonte", lane: "banda", group: "espaco", peaks: true, shape: "bed", whole: true, solo: true},
  acento: {name: "Acento", lane: "banda", group: "apoio", peaks: true, shape: "bed", whole: true, support: true},
  calor: {name: "Calor", lane: "banda", group: "cor", peaks: true, shape: "bed", whole: true, solo: true},
  suspensao: {name: "Suspensão", lane: "banda", group: "halo", peaks: true, shape: "bed", whole: true, solo: true},
  foco: {name: "Foco", lane: "banda", group: "tonal", peaks: true, shape: "bed", whole: true, solo: true},
  oitava: {name: "Oitava", lane: "banda", group: "tonal", peaks: true, shape: "bed", whole: true, solo: true},
}
export const FX_TRAITS = Object.freeze(Object.fromEntries(
  Object.entries(TABLE).map(([kind, traits]) => [kind, Object.freeze(traits)])))

const column = trait => Object.freeze(Object.fromEntries(
  Object.entries(FX_TRAITS).filter(([, row]) => row[trait] != null).map(([kind, row]) => [kind, row[trait]])))
const kindsWhere = holds => Object.freeze(Object.keys(FX_TRAITS).filter(kind => holds(FX_TRAITS[kind])))

// The order is the booth's: pads, rules and the seed's dice all walk it.
export const ONE_CLICK_FX = kindsWhere(() => true)
export const FX_NAMES = column("name")
export const FX_GROUP = column("group")
export const LAYER = column("lane")
export const BUS = column("bus")
export const THROWS = kindsWhere(row => row.shape === "throw")
export const CATCHES = kindsWhere(row => row.catches)
export const BEDS = kindsWhere(row => row.shape === "bed")
// Moves of the roteiro that sound exactly where it put them; the reverse echo runs into its word.
export const PLANNED_FX = Object.freeze(["radio", "reverso", ...BEDS])
export const WHOLE_FX = kindsWhere(row => row.whole)
export const SOLO_FX = kindsWhere(row => row.solo)
export const PEAK_FX = kindsWhere(row => row.peaks)
export const FILTER_FX = kindsWhere(row => row.takes === "filters")
export const DRY_FX = kindsWhere(row => row.takes === "dry")
// What a transition takes back: the filters and the dry are its tools too.
export const TRANSITION_FX = kindsWhere(row => row.takes || row.solo || row.support)
export const isSupportFx = kind => FX_TRAITS[kind]?.support === true
