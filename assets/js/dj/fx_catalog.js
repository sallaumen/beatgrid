// The catalog: every one-click effect, what it does to the sound and where Auto places it,
// as the booth's sheet explains it to the DJ, with the code each sentence answers to.
// test/js/dj_fx_catalog.test.mjs fails when an effect in ONE_CLICK_FX has no entry here or
// an entry cites a symbol its file no longer declares: change the engine or the roteiro,
// then come back and make the sentence true again.
//   key    the pad's letter on the booth keyboard (booth_keyboard.js), null without one
//   what   what it does to the sound
//   where  where Auto places it (fx_roteiro.js); how many is the level's and the DJ's (fx_settings.js)
//   code   [{file, symbol}] under assets/js/dj: the effect's numbers, then where the roteiro puts it

import {LAYER} from "./fx_roteiro.js"
import {FX_GROUP, FX_NAMES, ONE_CLICK_FX} from "./one_click_fx.js"

const engine = symbol => ({file: "one_click_fx.js", symbol})
const roteiro = symbol => ({file: "fx_roteiro.js", symbol})

const ENTRIES = {
  eco: {key: "E", code: [engine("ECHO"), engine("catchBeats"), engine("echoBus"), roteiro("voiceMoments")],
    what: "Repete as últimas palavras da linha na faixa da voz, no ritmo da gravação. Se couber um compasso inteiro da frase, o retorno cresce antes do fim e se dissolve suavemente na próxima entrada medida.",
    where: "No fim de uma linha seguida de respiro, revezando com os outros ecos; uma resposta curta pode destacar o fim do refrão."},
  salao: {key: "S", code: [engine("ROOM"), engine("roomImpulse"), roteiro("voiceMoments"), roteiro("verseRooms")],
    what: "Soma a reverberação de uma sala à gravação. Pode acompanhar o verso ou responder às últimas palavras.",
    where: "Na Média e na Alta, pode abrir na primeira linha de um verso e fechar na última, antes do refrão ou do solo. Também responde a uma linha com pelo menos 1,5 s de respiro."},
  radio: {key: "R", code: [engine("RADIO"), roteiro("bandMoments"), roteiro("RADIO_BEATS")],
    what: "Acrescenta a cor de rádio AM com o volume compensado, preserva a zabumba e entra e sai suavemente.",
    where: "Uma vez na faixa: numa frase medida que repete as mesmas palavras e tem espaço depois dela; ou na introdução, abrindo na entrada do canto."},
  plateia: {key: "P", manual: true, code: [engine("PLATEIA"), roteiro("voiceMoments"), roteiro("sections")],
    what: "Abaixa parcialmente a faixa da voz e a devolve antes de a frase terminar; a zabumba e a sanfona seguem.",
    where: "Com o painel fechado, use P no deck no ar ou Shift + P no outro. O Auto preserva a voz do refrão."},
  subida: {key: "U", code: [engine("SUBIDA"), engine("createClimb"), roteiro("bandMoments")],
    what: "Tira os graves aos poucos por 4 tempos e devolve a faixa inteira no \"um\".",
    where: "Na volta da voz depois de um solo, num refrão já ouvido ou numa seção marcada. Com batidas rastreadas, o grave volta no início de compasso mais próximo."},
  pingpong: {key: "G", code: [engine("PINGPONG"), engine("catchBeats"), engine("pingpongBus"), roteiro("voiceMoments")],
    what: "Repete as palavras da voz, alternando entre esquerda e direita. Quando a frase inteira cabe no respiro, a resposta entra suavemente antes do fim.",
    where: "No fim de uma linha seguida de respiro, revezando com os outros ecos."},
  dub: {key: null, code: [engine("DUB"), engine("echoBus"), roteiro("voiceMoments")],
    what: "Eco da banda inteira, não só da voz, em colcheia pontuada, que soa por mais tempo.",
    where: "No fim de uma linha seguida de respiro, revezando com os outros ecos."},
  jato: {key: null, code: [engine("JATO"), roteiro("bandMoments"), roteiro("fill"), roteiro("measuredPhrases")],
    what: "Um flanger que passa uma vez pela banda. O grave da zabumba fica fora da varredura.",
    where: "Em solos de até 16 tempos. Na Média e na Alta, pode realçar 8 tempos de mudança no brilho ou na intensidade da banda, inclusive na introdução, longe do canto e do refrão."},
  varredura: {key: null, code: [engine("VARREDURA"), roteiro("fill")],
    what: "Um filtro ressonante que fecha e abre os agudos, um ciclo a cada 4 tempos.",
    where: "Em frases instrumentais fora do refrão. Na Alta, pode responder a Jato ou Phaser por 8 tempos depois de uma frase sem efeito."},
  repete: {key: null, code: [engine("REPETE"), roteiro("bandMoments")],
    what: "Prende um trecho e toca de novo, um tempo 4 vezes ou dois tempos 2 vezes, até o \"um\" da virada.",
    where: "No Forrodélico em Alta, dobra dois tempos antes da entrada ou responde a uma frase que perde força com uma cópia que perde agudos sobre a banda original. Deixa o compasso seguinte livre. Nos demais perfis, pode chegar até a virada da voz."},
  queda: {key: null, code: [engine("QUEDA"), engine("createDrop"), roteiro("bandMoments")],
    what: "Tira o grave, abaixo de uns 150 Hz, por um compasso inteiro e devolve tudo de uma vez no \"um\" seguinte.",
    where: "No compasso antes de um refrão ou da volta da voz que cai no \"um\", no lugar da subida, ou no fim da primeira frase de um solo; até o limite por faixa."},
  reverso: {key: null, code: [engine("REVERSO"), engine("reverseSwell"), roteiro("voiceMoments")],
    what: "Um eco ao contrário: o começo da linha que vem, só na faixa da voz, cresce por 2 tempos e para na primeira palavra.",
    where: "Antes de uma volta da voz ou da banda. No Forrodélico em Média e Alta, as barras também mudam a força da preparação. Os últimos 100 ms ficam iguais."},
  phaser: {key: null, code: [engine("PHASER"), engine("phaserBus"), roteiro("bandMoments"), roteiro("fill"), roteiro("measuredPhrases")],
    what: "Um primo mais suave do jato: quatro filtros giram a fase e abrem vales que sobem e descem uma vez a cada 8 tempos.",
    where: "Nos solos e intervalos sem canto. Na Média e na Alta, pode acompanhar 8 tempos de mudança na banda mesmo sem letra, com transcrição concluída e batidas rastreadas."},
  oitava: {key: null, code: [engine("OCTAVE"), {file: "fx_harmonic.js", symbol: "harmonicLayer"}, roteiro("bandMoments")],
    what: "Acrescenta uma oitava acima da camada tonal, como uma segunda cor de instrumento, sem mudar o tom da faixa inteira.",
    where: "Em 4 ou 8 tempos instrumentais com a camada tonal pronta e margem de pico. A soma permanece compatível com mono."},
  foco: {key: null, code: [engine("FOCO"), {file: "fx_harmonic.js", symbol: "harmonicLayer"}, roteiro("bandMoments")],
    what: "Realça a camada tonal do instrumental, preservando a posição original das notas e o pulso da banda.",
    where: "Por 4 ou 8 tempos, quando há uma camada tonal preparada e margem de pico no trecho sem voz."},
  suspensao: {key: null, code: [engine("SUSPENSION"), {file: "fx_tonal.js", symbol: "suspensionProfile"}, roteiro("bandMoments")],
    what: "Sustenta um halo tonal suave, derivado da harmonia do instrumental, sem atrasar nem repetir a frase original.",
    where: "Por 4 ou 8 tempos em passagens instrumentais com frequências persistentes e margem de pico."},
  calor: {key: null, code: [engine("CALOR"), engine("calorProfile"), engine("createCalor"), roteiro("bandMoments")],
    what: "Acrescenta harmônicos suaves à banda em paralelo, sem cortar o pulso nem alterar permanentemente a gravação.",
    where: "Por 4 ou 8 tempos instrumentais com margem de pico e agudos moderados. Gravações ruidosas ou incertas ficam de fora."},
  acento: {key: null, code: [engine("ACENTO"), engine("accentsIn"), engine("createAccent"), roteiro("supportPass")],
    what: "Realça um ou dois ataques da própria banda, sem repetir, mudar o tempo ou cortar a gravação.",
    where: "Toque de apoio nos instrumentais com ataques medidos, sem consumir a cota de efeitos principais."},
  horizonte: {key: null, code: [engine("HORIZONTE"), engine("horizonGain"), engine("createHorizon"), roteiro("bandMoments"), roteiro("colourPhrases")],
    what: "Amplia suavemente o espaço estéreo acima dos graves, preservando a soma mono e voltando à imagem original.",
    where: "Em 4 ou 8 tempos com margem de pico. No Forrodélico em Média e Alta, as barras também ajustam a abertura. Em mono, a diferença desaparece."},
  tremolo: {key: null, code: [engine("TREMOLO"), roteiro("fill")],
    what: "O volume da faixa respira em colcheias: inteiro em cada colcheia, 35% mais baixo no meio, nunca em silêncio.",
    where: "Por 8 ou 16 tempos, em compassos inteiros a partir do começo de uma frase, nos intervalos sem canto, fora do refrão."},
}

export const FX_CATALOG = Object.freeze(Object.fromEntries(Object.entries(ENTRIES).map(([kind, entry]) =>
  [kind, Object.freeze({kind, name: FX_NAMES[kind], layer: LAYER[kind], group: FX_GROUP[kind], ...entry,
    code: Object.freeze(entry.code.map(Object.freeze))})])))

// The sheet's order: the voice lane, then the band's, each as the engine lists them.
export function catalogList() {
  return ["voz", "banda"].flatMap(layer => ONE_CLICK_FX.filter(kind => LAYER[kind] === layer && FX_CATALOG[kind]).map(kind => FX_CATALOG[kind]))
}
