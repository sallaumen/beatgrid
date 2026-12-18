# Qualidade musical dos efeitos da cabine

**Contrato para novos efeitos, 2026-12-10.** Consolida sete rodadas de bancada e seis
rodadas de escuta com o DJ. É a referência vigente para o som e a seleção dos efeitos;
os estudos de [01/12](2026-12-01-one-click-fx.md),
[refinamento](2026-12-01-one-click-fx-refinement.md) e
[grade de batidas](2026-12-03-beat-grid-audit.md) são evidência histórica, não instruções
para voltar aos parâmetros antigos.

## 1. O que faz um efeito musical

- **A faixa é a protagonista.** O casal dança com a zabumba e o balanço originais. Um efeito
  vocal é uma resposta paralela, não uma substituição ou um corte na voz. A coloração da
  banda deve ser breve e preservar o grave rítmico. O original seco é uma alternativa válida.
- **O tempo vem da gravação.** Use `beat_times_ms` e `beatGrid`, com BPM exato e local.
  Preserve a fração da batida de uma palavra; não desloque uma antecipação do baião
  para o começo nominal do compasso. O baião acentua o “a”. Batida rastreada não é
  garantia de um “um” anotado por uma pessoa. Travar ou repetir um bloco deve contar
  2× ou 4× e terminar no “um”; Repete é raro, não um preenchimento de orçamento.
- **Letra é contexto musical, não marcador de sílaba.** A transcrição informa intervalos;
  `voice_end_ms` e `gap_ms` refinam paradas e respiros. Não invente tempos de palavras.
  Se a frase repete uma palavra ou um motivo, procure capturar o motivo inteiro, com
  resposta coerente; se não cabe, escolha uma pausa diferente ou deixe a música tocar.
  Não confunda conversa, vinheta ou trecho instrumental com canto.
- **Entrada e saída precisam de gesto.** Evite ligar no máximo, cortes secos do retorno,
  encerrar o efeito isolado logo antes do início do canto ou abafar o ponto alto da voz.
  Uma cauda quieta pode ligar frases quando a nova entrada está medida e livre de
  outra voz. Nunca recapture a sílaba nova para prolongar o eco.
- **Menos é mais.** A intensidade percebida (ganho, timbre, tempo de decaimento) não é a
  densidade de aplicações. Não aumente ambos de uma vez. Use a sensibilidade e os
  limites de `fx_settings.js`; não mude os ajustes guardados do DJ para corrigir o motor.
  Não preencha todos os respiros. Preferir o silêncio do efeito a um gesto sem propósito.
- **Um efeito que parece falha do equipamento não é uma estética aprovada.** Não
  reintroduzir Picote por outro nome. Ensaios de gates mais suaves e sincronizados
  melhoraram métricas, mas o DJ ainda ouviu um disco/caixa com defeito e pediu a retirada.

## 2. Aprendizado das escutas e estado dos efeitos

O feedback é de escutas comparativas de 8–12 s, várias em bom fone estéreo, e não
de uma votação estatística. Preferência por um exemplo não autoriza mudança global.

| Efeito | Aprendizado do DJ | Decisão no sistema |
|---|---|---|
| Eco | Repetir uma sílaba soava artificial; motivo completo, entrada suave e cauda mais longa soaram naturais. Em um baião antigo a resposta tradicional curta venceu a antecipada. Na última escuta, cauda longa venceu em um caso; outros dois tiveram empate/potencial em ambos. O efeito venceu o seco em um caso, dependendo da intensidade. | Captura de 1, 2 ou 4 tempos conforme a frase/respiro; antecipação do Eco só com o compasso inteiro, entrada seguinte medida, sem voz concorrente. Retorno progressivo, sem prolongar o send. Trechos curtos mantêm a resposta no respiro no Auto. |
| Ping-pong | A largura e a alternância estéreo foram aprovadas; resposta suave foi percebida como mais natural que um Eco na mesma gravação. | Mesmo modelo de captura, antecipação de meia captura em frases completas elegíveis, alternância lateral ampla; manter a versão aprovada e medir em estéreo. |
| Rádio | Coloração estreita/forte abafava a voz; filtro mais aberto e retorno menor foram preferidos nas gravações comparadas, especialmente antigas. Pode ser marcante se breve, com bordas suaves. | Banda 500–4.200 Hz, retorno 0,30, makeup máximo 6 dB, envelope de entrada e saída gradual no botão e Auto. Motivo cantado só quando completo e com respiro medido. O novo envelope foi validado em bancada; a rodada de escuta dele ainda não retornou. Duração de dois tempos é sonda, não novo padrão do Auto. |
| Salão | Na rodada 7, a entrada suave evitou a impressão de um som surgindo de repente no caso 1 e soou mais natural no 4. No caso 5, a entrada anterior soou mais elegante e perceptível. Nos casos 2 e 3, as duas versões tiveram potencial. | Manter a entrada e a saída arredondadas em até meio tempo nos respiros medidos e preservar o ganho atual. O botão simples usa a mesma janela medida e respeita blocos explícitos. |
| Plateia | Ainda mal percebida, mesmo com maior presença da voz original; não há aprovação de utilidade musical. | Mantida manual, sem promover ao Auto nem aumentar às cegas; retirada depende de decisão do DJ. |
| Picote | Rejeitado repetidamente por soar como CD/caixa com defeito, mesmo após sincronização e menor profundidade. | Retirado do catálogo e do caminho de áudio (#783). |

Nos controles com o original da rodada 7, o Salão teve potencial no caso 6 e
fez pouca diferença no 7. A escuta sustenta a entrada suave como padrão nos
respiros. Para investigar o caso 5, compare meio tempo com um quarto de tempo
de entrada no mesmo trecho e mantenha ganho, saída e duração. Inclua o caso 1
para ouvir se a entrada mais rápida volta a chamar atenção na pausa.

### Parâmetros de referência — não metas universais

- Eco e Ping-pong: `one_click_fx.js` calibra o primeiro retorno pelo PCM e pela banda
  (550–2.200 Hz). O modo suave conserva as palavras capturadas, antecipa a primeira
  resposta em meia captura e multiplica o retorno calibrado por 0,55 (−5,2 dB).
  Não encurte a captura para antecipar a resposta. Limite de oito repetições.
- O Eco longo elegível usa feedback 0,58, em vez de 0,45, e uma cauda até 1,5 tempo
  local após a próxima entrada, contra 0,5 tempo no modo breve. O nível relativo na
  entrada é 0,40 do retorno calibrado suave, e cai progressivamente até zero.
  Se outra voz vier antes do limite maior, mantenha o limite de 0,5 tempo ou o
  comportamento conservador. Nunca abra o send sobre a nova frase.
- Rádio: o ganho e o filtro acompanham o mesmo envelope de cosseno em rampas
  canceláveis. Até um tempo local por borda; nos blocos menores, um terço do
  intervalo por borda. O nível central é o mesmo da calibração aprovada.
- O botão manual e o Auto chegam ao mesmo `createOneClickFx`. O Auto transmite o
  respiro e o limite no movimento; a pressão manual só recebe o retorno suave
  quando tem a mesma evidência de frase completa e entrada medida. Duração
  explícita é respeitada; bloco menor, frase incompleta ou entrada desconhecida
  preservam o gesto manual conservador. Cancelar, buscar, trocar faixa e mudar filtro continuam sendo
  ações do DJ, não do plano.
- A ficha de efeitos (`fx_catalog.js`) deve explicar as condições e o som que
  realmente existem. Alterar a implementação implica revisar sua descrição.

## 3. Evidência numérica de referência

Valores inferidos de WAVs float offline, amostras da biblioteca em teste privado.
A tabela registra agregados de bancada, não preferências humanas, não garantia
para toda faixa. Pico real aqui é aproximado por oversampling 4×.

| Ensaio | Antes → depois |
|---|---|
| Amostra inicial: 10 faixas × 5 efeitos vocais (50 sondas) | Mediana do primeiro retorno/captura: Eco e Ping-pong −6,1 dB na calibração base; Salão não tem repetição discreta. |
| Rádio: headroom (#776) | 5/10 true peaks ≥ 0 dBTP → 0/10, pior pico +2,4 → −0,26 dBTP. |
| Subida: headroom (#958) | Renders offline em WebKit: 4 de 75 Subidas planejadas e 4 de 20 disparos manuais passavam de 0 dBFS em amostra (pior +1,19 e +1,87 dBFS) → 0 de 95. Abaixo do joelho, 55 de 55 renders idênticos amostra a amostra; banda 40–120 Hz entre −0,08 e 0,00 dB. Sem escuta humana. |
| Ecos: batidas rastreadas versus grade fixa (#777) | Em 22 retornos comuns, erro absoluto médio medido 10,4 → 7,2 ms; erro de posição calculado da grade fixa chegou a 44,6 ms. Depende da precisão do rastreador. |
| Eco suave/estéreo (#784–785) | Na mesma passagem: retorno cerca de 1 s antes, captura de quatro tempos; −19,3 dB (Eco) / −20,5 dB (Ping-pong) relativamente ao seco antes do respiro; true peak −1,58 dBTP nos dois. Relação side/mid do retorno do Ping-pong −1,9 → +0,1 dB. |
| Eco longo (#787–788) | Em três sondas, extensão 406–500 ms, primeira repetição inalterada (−18,2 a −19,9 dB em relação ao seco na janela); retorno na nova voz −41,3 a −36,9 dB; true peaks inalterados. Só alongar o fade, sem desacelerar as repetições, deixava a extensão até −68 dB, pouco perceptível. |
| Auto: auditoria de 331 faixas com metadados, seed 1, três níveis | Zero sobreposições vocais não intencionais identificadas pelas transcrições, zero sobreposições do mesmo grupo. A extensão do Eco foi rara: 1/1/3 lances (Baixa/Média/Alta). Não detecta vozes não transcritas. |
| Botão e Auto (#791) | Na mesma frase sintética medida, a distância inicial do botão mudou de 2.000 para 1.000 ms; renderizações WebKit manual e Auto idênticas (delta abaixo de −180 dB, piso da medição). Fim da cauda no mesmo instante. |
| Rádio: envelope final (#789) | Tom sintético: diferença nos primeiros 25–100 ms em relação ao centro −9,5 → −27,7 dB, últimos 100–25 ms −20,1 → −27,8 dB. Cinco sondas reais mantiveram a coloração central, sem aumento de true peak e sem diferença detectável após o fim. |
| Salão: bordas suaves (rodada 7) | Dez sondas de respiro: primeira janela de 100 ms ficou de 10,1 a 21,2 dB mais baixa; centro, duração e true peak invariáveis. Banda 40–120 Hz variou entre −0,03 e +0,08 dB em relação ao seco; retorno após a próxima entrada nulo nas janelas medidas. No caso sintético WebKit, primeiros 100 ms −10,7 → −26,1 dB em relação ao seco; centro −6,9 dB; PCM manual e Auto idênticos. |

As janelas e denominadores importam: o primeiro retorno relativo às **palavras capturadas**
não equivale ao RMS do retorno relativo à música simultânea. Para Rádio e outros efeitos
sem retorno isolado, `mix − dry` inclui também o filtro e a proteção de headroom.

## 4. Checklist de aceitação de um efeito novo ou recalibrado

**Barreiras técnicas:** um novo efeito não pode criar clipping (sample peak ou
true peak ≥ 0 dBFS/dBTP), cortar o grave que sustenta a dança, recapturar a nova
voz sem intenção, estourar o seu intervalo planejado ou deixar ganho/filtro
preso depois de cancelar. Se o original já estiver acima da escala, relate a
condição e não a agrave; não normalize cada render para esconder o problema.
Rádio tem regressão de preservação do grave em ±1 dB na bancada sintética;
não confunda esse limite de teste com uma medida universal de musicalidade.
No Auto, conflitos vocais não intencionais e duas ações do mesmo grupo no
mesmo período são falhas. Para gestos discretos, o fim programado deve
coincidir com a batida rastreada prevista, ressalvada a precisão da análise.

**Barreira musical:** teste verde é necessário, mas não equivale a aprovação
humana. Marque cada candidato como experimental, aprovado em escuta ou
rejeitado; não declare aprovado porque um número melhorou. Um efeito sem
benefício discernível não ganha presença ou frequência só para ser ouvido.

1. Descreva em uma frase **por que** o efeito ajuda a dançar, em qual passagem,
   como começa/termina e quando não deve acontecer. Dê uma alternativa seca.
2. Faça uma bancada inicial com pelo menos dez trechos musicais de faixas reais
   identificadas, variadas (forró antigo/novo, arranjo denso/aberto, tempos diferentes).
   Inclua uma passagem que deve ser recusada e um pico forte. Não use conversas
   ou arquivos sem identificação como substituto de música. Teste dados sintéticos
   deliberadamente quando a propriedade for isolável.
3. Antes de editar, renderize seco e efeito no mesmo intervalo, com a mesma cadeia
   e o mesmo ganho. Em WAV float, meça pico dBFS, true peak estimado, quantidade de
   amostras acima de escala, preservação da zabumba (banda baixa, por exemplo
   40–120 Hz), energia da primeira resposta/captura, resíduo sobre a próxima voz,
   tempo das repetições e fim do gesto versus batidas rastreadas. Compare a grade
   fixa removendo as batidas do **mesmo** insumo. Para efeitos estéreo, meça os
   canais e o fold mono. Relate a janela e o denominador de cada dB.
4. Escreva o teste que falha com o motor antigo, conserte o proprietário da
   falha e reverta temporariamente para confirmar a regressão. A automação deve
   reportar a duração que de fato soa, cancelar de maneira limpa e preservar o
   caminho seco. Confirme com PCM WebKit, não só estado do deck ou desenho da onda.
   Rode o roteiro nos três níveis e em seeds variados: duração, colisões, voz,
   repetição excessiva e espaçamento. Observe que o roteiro é uma previsão.
5. Renderize pares A/B de 8–12 s, mesma faixa e janela, sem normalizar A e B
   individualmente. Se precisar de margem, aplique o mesmo ganho aos dois; use
   estéreo, um único áudio numerado com indicação A/B, e uma chave separada.
   Varie a ordem, inclua controle seco e um exemplo em que o efeito não convém.
   Não revele a chave antes da escuta. Permita “empate” e “nenhum”.
6. Separe a decisão de **timbre/envelope** da de **momento/duração** e da de
   **densidade**. Um teste A/B curto não decide a quantidade ideal num set.
   Compare passagens mais longas, com menos lances versus mais lances, antes de
   propor alterar a sensibilidade. Registre rejeições, preferências e limites
   nesta documentação; não transforme preferências isoladas em regras globais.
7. Entrega: PR pequeno por assunto, teste local e todos os jobs de CI verdes,
   incluindo `lint + test` e `booth (JS + WebKit)`, com a main incorporada à branch. Informe
   antes/depois, o que foi ouvido por uma pessoa e o que ainda falta. Não toque
   som nas caixas a menos que seja indispensável, curto e baixo, com relato.
   Não altere a cabine em execução nem o checkout primário sem pedido específico.

### Ferramentas no repositório

A partir do worktree isolado, seguindo o preflight de [AGENTS.md](../../../AGENTS.md):

```sh
node --test test/js/dj_one_click_fx.test.mjs test/js/dj_fx_roteiro.test.mjs
node --test test/js/*.test.mjs
# PLAYWRIGHT_MODULE aponta para o Playwright instalado, sem nova dependência.
PLAYWRIGHT_MODULE=/path/to/playwright node test/browser/fx_remix_sound.mjs
PLAYWRIGHT_MODULE=/path/to/playwright node test/browser/fx_listen.mjs \
  /private/path/track.json --probe --from-s=51 --to-s=61 \
  --out=/private/path/listen --tag=after
ROTEIRO_EXPORT=/private/path/tracks.json node test/js/support/roteiro_stats.mjs
```

`fx_listen.mjs` roda offline a mesma cadeia, produz WAV seco e tratado, relatório
e, nas sondas de Eco/Ping-pong/Salão, retorno estéreo separado.
`BEATGRID_DJ_SOURCES` aceita os módulos de uma revisão arquivada para o controle
antes/depois. `fx_listen_grid.mjs` protege a medição da grade. O relatório
`roteiro_stats.mjs` trabalha apenas com metadados e imprime contagens.
Mantenha a exportação, letras, WAVs e MP3s reais em diretório privado, fora do
Git (por exemplo, `scratchpad/ouvir/` fora da árvore versionada); nunca grave
no banco de desenvolvimento. Testes de regressão versionados usam dados
sintéticos; a documentação só recebe agregados e decisões.

## 5. Bancada instrumental e contraprovas de 13/12/2026

Base `2b65d4d8d5ac8da311b443cad626d844821fe8bf`. Os seis instrumentais ainda
dependem de escuta humana. Em `fx_listen.mjs`, uma sonda de banda recebe a letra
inteira e usa o PCM estéreo decodificado. Foco e Oitava precisam preparar no
worker a mesma janela e o mesmo modo antes do disparo. Para o plano completo,
a bancada repete a seleção com a mesma seed após cada lote de preparações.
Isso mede um plano estabilizado. O teste separado do piloto é indispensável
porque a sonda ignora o relógio de armação e a disputa por recursos do Auto.

Foram 78 comparações em WebKit offline, incluindo controles de grade e de
envelope. WAV float estéreo a 44,1 kHz, EQ da cabine antes do master, mesmo
ganho. Nenhuma amostra ou estimativa de pico real chegou a zero dB. O maior
pico tratado foi −0,68 dBTP por interpolação polifásica 4×. Na janela de
2 a 252 ms após o fim programado, a diferença RMS contra o seco ficou no
piso de −120 dB. A próxima entrada cantada nem sempre cabe no recorte.
Grave medido por filtro Butterworth de 4ª ordem em 40–120 Hz durante o gesto.

| Gesto | Observação no mesmo trecho | Critério de decisão |
|---|---|---|
| Horizonte | Relação lateral/central de −14,95 para −11,64 dB, soma mono inalterada. Em outra faixa, de −5,11 para −5,84 dB na banda completa. | Abertura acima de 150 Hz não garante aumento global. Recusar imagem estreita demais ou sem margem. |
| Acento | Em 25 ms, um ataque ganhou 4,42 dB. Em outra passagem, dois mudaram −0,07 e +0,14 dB. | Um pico localizado não garante reforço do ataque inteiro. Não aumentar o ganho global para compensar esse caso. |
| Calor | Em gravação antiga, 6–11 kHz aumentou 0,17 dB. Outra gravação antiga foi recusada por margem. | Não deduzir aspereza pela idade. Manter proteção de agudos e de pico. |
| Suspensão | Em oito tempos, diferença RMS de −9,38 dB contra o seco, grave estável. | Verificar se o halo ainda combina com o acorde de saída. |
| Foco e Oitava | No mesmo instrumental, diferença de −11,49 e −8,44 dB contra o seco. Ambos recusaram uma segunda passagem. | Não substituir textura indisponível por reprodução acelerada da faixa. |
| Eco e Ping-pong | Em cinco capturas convencionais, medianas da primeira resposta sobre a mistura capturada de −6,27 e −7,74 dB. Na resposta antecipada, −19,56 e −20,74 dB até a próxima repetição, contra os 1,96 s capturados. | Preservar a fração da batida, sem alongar a captura sobre a entrada seguinte. |
| Salão | Reduzir apenas o ataque de meio para um quarto de tempo elevou os primeiros 100 ms em 10,08 e 9,31 dB nos casos 1 e 5 da rodada 7. | O aumento de presença pode chamar atenção na pausa. Manter meio tempo até a escuta. |
| Rádio e Plateia | No mesmo baião, Rádio de 1.763 e 1.161 ms atingiu −4,65 e −5,16 dBTP. Em cinco sondas, Plateia atenuou 500–4.200 Hz em 0,91 a 1,65 dB. | Duração curta continua experimental. Plateia permanece manual e Picote ausente. |

Nos ecos, correlacionamos o retorno isolado em mono com os primeiros 50–350 ms
da captura, abreviados junto ao fim. Busca de ±55 ms em torno do retorno previsto,
correlação normalizada absoluta mínima de 0,10. Foram 11 posições comuns por
efeito com e sem batidas rastreadas, preservando a fase. Erro absoluto médio de
posição contra a fração de batida rastreada, grade fixa → rastreada, de 9,25 → 0,85 ms
no Eco e 9,03 → 0,45 ms no Ping-pong. Nos seis intervalos comuns por efeito,
14,90 → 0,54 ms e 15,06 → 0,01 ms. A referência é a grade da gravação, sem
anotação humana do “um” ou da antecipação.

O levantamento separado por metadados com seed 1 em 856 faixas com letra teve
medianas de 2, 7 e 10 lances em Baixa, Média e Alta. Zero sobreposições de grupo
ou de voz não intencionais detectadas. Repete apareceu 13 vezes, só na Alta.
Esse levantamento não oferece os instrumentais que precisam do PCM. No painel,
Suspensão sem valor salvo herda “muito”. “Normal” explícito, efeito desligado e
teto zero continuam valendo. Um padrão antigo omitido no armazenamento não pode
ser distinguido de uma preferência nunca ajustada.

### 5.1. Rádio e a antecipação do motivo

Em 14 gravações completas, três níveis e seeds 1 e 13, o piloto ativou
26 dos 38 Rádios do plano original. Em um motivo de 1.201 ms, a janela de
armação fechava 692 ms antes de abrir. Em outro, só havia 282 ms para um
relógio de 400 ms. O render de um gesto isolado contornava essa falha.
Com a armação de quatro a um tempo antes da primeira palavra, os 38 tiveram
evento de ativação e diferença de PCM no trecho. A introdução de oito
tempos mantém a própria regra. Preservamos a duração do motivo e o filtro.

### 5.2. Acento, agenda e quantidade

Armar um lance vizinho não significa que ele soa junto com o apoio. No
mesmo ensaio, dos 67 apoios previstos, 43 receberam ativação e apenas 38
tiveram ativação e diferença RMS acima de −85 dB em relação ao seco.
Comparando os intervalos sonoros, os 67 passaram nos dois critérios. A mão
do DJ e o lance principal que realmente coincide continuam com prioridade.

O ajuste de quantidade antes dava o mesmo resultado nas três posições.
Agora cada intervalo livre recebe um sorteio estável pela seed e pelo fim
do gesto. Os pesos de pouco, normal e muito dão chances de 31,25%, 62,5%
e 100% por oportunidade, ainda sujeitas a teto, proteção vocal e ataque
detectado. Com o mesmo perfil de elegibilidade, os planos tiveram 25, 48 e
67 apoios. Os 640 lances principais mantiveram tipo, início e fim.

No padrão de quantidade, eventos com ativação e diferença na janela sobre
lances planejados passaram de 84/84 a 84/84 em Baixa, de 226/243 a 234/234
em Média e de 356/380 a 370/370 em Alta, já com o Rádio corrigido. O ensaio
usa WebKit offline, relógio simulado de 400 ms, preparo tonal antes da
reprodução e exclusão de ciclos ociosos. A diferença da mistura não isola
cada camada simultânea. Seis caudas chegaram ao fim do arquivo antes
do aviso de encerramento. Não se mediu latência de saída ao vivo.

Nos seis instrumentais, cancelar à mão, chamar o aviso de busca ou reiniciar
o motor na troca durante o gesto liberou o estado em 18/18 casos. De 100 ms
após a ação até 200 ms depois do fim previsto, o resíduo ficou no piso de
−120 dB em relação ao seco. O teste manteve a mesma fonte para comparar PCM.

### 5.3. Horizonte e o pico entre amostras

A bancada isolada inicial não capturou o pior caso. Medimos também as
140 janelas de Rádio e dos seis instrumentais dentro da mistura do piloto.
Em uma delas, o Horizonte produziu −0,62 dBFS de amostra e **+0,20 dBTP**
sobre um trecho seco de −2,55 dBTP. Repetir a sonda isolada reproduziu o
mesmo pico. O limite de amostra do cálculo de abertura passou de 0,98 para
0,87, reservando cerca de 1,2 dB antes da saída. Na mesma janela deu
−1,19 dBFS e **−0,43 dBTP**. A relação lateral/centro ainda subiu de
−13,40 para −11,15 dB. As quatro sondas iniciais de Horizonte produziram
o mesmo PCM de antes.

Com o mesmo piloto, os 688 lances mantiveram tipo, início e fim. Das
140 janelas inspecionadas, nenhuma atingiu zero e a mais alta ficou em
−0,28 dBTP. O ensaio de regressão WebKit reconstrói a amplitude de uma
senoide de oito amostras por ciclo com uma dupla em quadratura. A margem
é conservadora e pode recusar outras gravações. Não equivale a um
limitador de pico real no master.

Nos mesmos roteiros, uma gravação chegou a 50,62% de cobertura das
janelas em Alta, apesar da mediana de 17,01%. Dois Salões sobre versos
ocuparam 34,32 s. Avaliar a duração acumulada junto com a quantidade
antes de alterar esse padrão. No controle de cauda vocal, silenciar a fonte
após o fechamento do envio preservou amostra por amostra os retornos
isolados de Eco e Ping-pong na passagem antecipada medida.

### 5.4. Jato e a pulsação · 15/12/2026

A cópia atrasada do Jato podia cancelar parte do grave ao voltar para a banda.
Em 11 passagens distintas de cinco gravações antigas, a diferença de RMS em
40–120 Hz ficou entre −5,10 e −2,82 dB, mediana de −3,57 dB. O teste repetiu
apenas o Jato nas janelas escolhidas pelo Auto, em WebKit offline estéreo a
44,1 kHz. Não atribuir ao Jato o corte intencional de uma Queda simultânea.

Duas seções passa-altas de 260 Hz no retorno, cada uma com Q de −3,01 dB,
levaram a mediana a −0,03 dB e a faixa a −0,07 até −0,01 dB. A pista seca,
o ganho, o tempo e a realimentação continuam iguais. Uma única seção de 350 Hz
elevou o grave em até 0,41 dB. Só baixar o retorno de 0,65 para 0,45 ainda
deixou perdas maiores que 2 dB em passagens sem outra camada.

O maior pico estimado por reamostragem polifásica 4× nesses intervalos passou
de −0,058 a −0,393 dBTP. A mediana do RMS de banda inteira contra o seco foi
de −0,02 a +0,67 dB e, em mono, de −0,03 a +0,58 dB. A preferência pelo timbre
continua aberta. Em `fx_remix_sound.mjs`, verificar o pulso de 90 Hz em sete
posições do gesto, a profundidade dos vales, o atraso, o fim e o cancelamento.

## 6. Perfis do FX Auto · 13/12/2026

Na base `6c9b296e`, a densidade sozinha não distinguia a intenção do DJ.
Com as regras de `a51b75c5` e a troca de `66c72eb4`, a bancada repetiu
a mesma semente 1 para cada perfil em seis gravações antigas. O piloto
revisado em `da52b4d7` repetiu os 864 planos (6 faixas × 6 perfis × 3
densidades × 8 sementes) e as quatro trocas com o mesmo PCM. Os 36 renders
completos da primeira passagem somam 188 gestos planejados, solicitados,
ativados e encerrados. Houve diferença de sinal em todas as janelas.
Uma delas ficou contida em outra. Nesse caso a diferença do par não prova
a contribuição isolada de cada gesto.

| Perfil | Densidade inicial | Gestos | Ocupação planejada | PCM diferente | Maior pico em dBTP |
| --- | --- | ---: | ---: | ---: | ---: |
| Seco | — | 0 | 0% | 0% | −0,826 |
| Minha mesa | Média | 46 | 19,30% | 17,59% | −0,377 |
| Raiz | Baixa | 16 | 4,31% | 3,48% | −0,826 |
| Cantador | Média | 30 | 5,16% | 3,18% | −0,732 |
| Zabumba | Média | 32 | 4,85% | 2,43% | −0,739 |
| Sanfona | Média | 21 | 6,11% | 5,40% | −0,542 |
| Forrodélico | Alta | 43 | 11,38% | 10,51% | −0,377 |

Ocupação é a união dos intervalos até o fim das caudas sobre 1.078,58 s.
PCM diferente conta blocos de 10 ms com diferença absoluta acima de 0,00001
em qualquer canal. Pico estimado por FIR polifásico 4× por canal, com margem
de 32 amostras entre blocos. Os valores são anteriores ao ganho comum da
escuta cega e não medem preferência musical.

- Dar peso pequeno ao Eco ainda preenchia os respiros em que ele era a única
  opção. Em 32 sorteios sintéticos de Zabumba na Média, o teto de respostas
  secundárias reduziu 163 Ecos para 64 e preservou 64 Acentos. A troca de
  perfil desconta as respostas já tocadas na mesma carga.
- Em Carne de Sol, Cantador deixou a faixa inteira seca na primeira passagem.
  Nenhum dos seis discos ofereceu 1,5 s de respiro medido antes de uma
  passagem instrumental ou no fim do canto para o Salão curto. Em Morena
  Jambo o Salão de verso de Minha mesa chegou a 31,13 s. São gestos distintos.
- Mesmo aumentando Repete em Zabumba, só 4 das 38 viradas se alinharam ao
  “um”. Três atingiriam refrões em Dr. Boticário, Forró do Remelexo e Carne
  de Sol. A quarta atingiria o canto em Dr. Boticário. Mantivemos as recusas.
- As esperas em Pisa Maneiro, Forró Pesado, Dr. Boticário e Morena Jambo
  foram de 4,0, 12,0, 14,4 e 25,2 s. O gesto em curso coincidiu amostra por
  amostra com o perfil original, os 100 ms de cada lado da troca com o seco
  e o primeiro gesto seguinte com o destino. Não impor um prazo fixo para
  a troca. Após busca, conferir o relógio do deck. Com entrada decodificada,
  o elemento de mídia ficou cerca de 1,3 s atrás no WebKit.

Ficam para o DJ a preferência nos 12 pares cegos, a densidade ao longo de
um baile e a tolerância à espera. Plateia continua manual e Picote ausente.

### 15/12 · Medir a frase até o encerramento

Bancada privada de forró roots e gravações antigas, a partir de `a942adaa`.
Dois lotes independentes de seis gravações. Em cada um, cruzamos os seis
perfis com as três densidades e as sementes 1, 2, 3, 8, 13, 21, 34 e 55.
Cada coluna abaixo representa 864 execuções inteiras em WebKit offline,
em estéreo a 44,1 kHz, com o relógio do piloto simulado, preparo tonal
e disparo do motor. Não houve escuta humana nem uso de caixas.

| Medição após os ajustes locais | Primeiro lote | Segundo lote |
| --- | ---: | ---: |
| Gestos planejados, pedidos, iniciados e concluídos | 4.072 | 2.808 |
| Execuções inteiramente secas | 32 | 176 |
| Maior pico de amostra | −0,385 dBFS | −0,362 dBFS |
| Maior pico estimado, FIR polifásico 4× | −0,377 dBTP | −0,357 dBTP |
| Inícios de Dub diferentes da pauta, antes → depois | 96 → 0 | 47 → 0 |
| Maior desvio indicado, antes → depois | 87,14 → 0 ms | 10,25 → 0 ms |

O sinal diferiu do seco em todas as janelas iniciadas (energia da diferença
acima de −85 dB em relação à gravação). Em uma mistura isso não identifica
a contribuição de cada camada. Comparar o início informado pelo motor ao
roteiro também não mede a latência da saída física. No primeiro lote, a
maior alteração do início real agendado no motor foi de 11,5 ms. Parte do
desvio do Dub estava na previsão do meio tempo, antes do disparo.

- Medir **quantidade e duração**. Na Média do primeiro lote, Zabumba e
  Forrodélico fizeram 256 gestos cada, com sinal alterado em 2,43% e 8,70%
  do tempo, respectivamente, pelo critério de blocos de 10 ms acima.
- Conferir a elegibilidade do perfil mesmo na Baixa. Um recorte de Raiz
  sem preparo tonal indicava um gesto na faixa inteira em vez de quatro
  e perdia o Foco de 120,616 a 125,318 s. O teste de escuta deve verificar
  também a escolha automática, além da sonda individual.
- No segundo lote, **contar os inícios teria aprovado três cortes**. Na
  mesma gravação em Minha mesa na Alta, a Subida armada com antecedência
  fechava Oitava (sementes 8 e 13) ou Suspensão (21) cerca de 380 ms antes
  de 49,981 s. O próximo gesto começava em 51,769 s. Verificar o fim por
  identificador e motivo, inclusive quando há silêncio entre os efeitos.
  Ao comparar os intervalos audíveis nos grupos independentes, os três
  terminaram normalmente, sem alterar o roteiro das 864 execuções.
  A prioridade do DJ e a exclusão dos controles compartilhados permanecem.

Os lotes não determinam preferência de timbre, dose ideal para o baile
nem segurança de pico de outros discos. Áudio, letras e exportações
ficam fora do repositório. Plateia continua manual e Picote permanece fora.

### 6.1. Antes da primeira Subida

Repetir o mesmo sorteio em WebKit revelou uma diferença intermitente ao
**armar** a primeira Subida, de 1,77 a 2,19 s antes de seu início. Ao inserir
um ganho na via seca, a cabine desconectava e reconectava filtros durante
a reprodução. A diferença ficou dentro de um bloco de 128 amostras a
44,1 kHz. Um teste restrito à janela do efeito não a captava.

| Gravação | Pedido | Maior diferença absoluta em duas passagens | Após o ajuste, cinco passagens |
| --- | ---: | ---: | ---: |
| Forró Pesado | 139,601 s | 0,011858 | 0 |
| Forró do Remelexo | 19,200 s | 0,005361 | 0 |
| Carne de Sol | 66,801 s | 0,030727 | 0 |

Comparação com o seco nos dois canais, desde um bloco antes do pedido até
dois blocos antes do início agendado. Foram 3 divergências em 6 tentativas
antes e 0 em 15 depois. Agora cada deck prepara os dois ganhos unitários na
montagem. Subida e Queda só acrescentam os filtros em paralelo ao armar.
A Queda usava a mesma reconexão. Não reproduzimos nela a diferença de PCM.
Em ruído sintético, 24 renderizações de cada efeito já passavam antes.
Por isso o teste de regressão observa as conexões na primeira ativação e a
restauração no encerramento, inclusive se a cabine solicitar o fim duas vezes.

### 13/12 · Quanto tempo o Salão ocupa

Na base 68595a36, Minha mesa, Média, Normal, sorteio 1, o Salão de Dr.
Boticário fechava no horário. O excesso vinha de escolher quatro estrofes.
Uma ocupava 46 tempos. Em Morena Jambo uma única escolha ocupava 52 tempos
(31,128 s). Contar lances não revela o problema.

O Auto agora reserva no máximo uma estrofe inteira de até 48 tempos por
faixa. Recusa a longa por inteiro e continua avaliando respostas curtas.
Muito mantém a liberdade anterior. Nos 192 roteiros de Média e Normal
(seis gravações, sorteios 1 a 32), a média de Salão sustentado por faixa
passou de 14,49 para 5,59 s. Baixa e os 576 roteiros em Muito não mudaram.

Em WebKit offline, mesma entrada e ganho, sorteio 1, foram 46 pedidos, 46
ativações e 46 diferenças de PCM nas duas versões. Contando blocos de 10 ms
com diferença absoluta maior que 0,00001 em qualquer canal, o total caiu de
189,70 para 134,53 s. Dr. Boticário passou de 58,40 para 33,47 s, com três
Ecos adicionais. Morena Jambo passou de 55,56 para 25,32 s, com um Eco a
mais. As outras quatro mantiveram a duração, inclusive Forró do Remelexo
(estrofe de 46 tempos, 16,70 s). Maior pico das seis em ambas as versões
−0,385 dBFS e −0,377 dBTP estimado por reamostragem polifásica 4×.
O limite é uma hipótese de escuta. Comparar em especial o Eco substituto
em Dr. Boticário aos 55,7 s e a entrada seca em Morena Jambo aos 28,52 s.

### 13/12 · Ler o tempo do efeito na comparação de perfis

O desenho da régua começa na abertura do retorno, inclusive quando ele
antecipa o fim do canto. Começar a marca na captura silenciosa inflava o
tempo de resposta. Em uma regressão com Salão e Eco antecipado a soma
incorreta foi 9,9 s, contra 3,5 s de retorno programado. A comparação
simula os dois roteiros completos do mesmo disco e sorteio. A cobertura
conta uma sobreposição uma vez. Um retorno programado pode ter trechos de
silêncio. O PCM continua sendo a referência para medir o que soou.

Em WebKit com a regra de estrofe de 08a46c90, seis gravações antigas,
sorteio 1 e 30 pares ordenados de perfis por disco, 168 simulações
completas coincidiram com os lances e janelas do perfil carregado.
Doze eram parciais e oito dessas mudaram com a preparação de Sanfona.
Por isso a comparação identifica a falta de medições e consulta Foco e
Oitava sem abrir um novo worker. O piloto segue responsável pela preparação.
A primeira comparação chegou a ocupar 86 ms em uma chamada. Ao distribuir
as medições entre quadros, nesta amostra o máximo ficou em 11 ms no clique
e 13 ms numa etapa posterior. Uma medição individual ainda pode exceder o
orçamento de 4 ms. Repetir a prova com áudio frio ao mudar os analisadores.

Em Dr. Boticário, aumentar de um para dois tempos a captura dos Ecos
que fecham o envio em 44,896 e 120,480 s não resolveu de graça o risco
de cortar uma palavra. Mantendo a saída da cauda, a diferença RMS sobre
o seco nos 250 ms da entrada seguinte passou de −45,45 para −31,28 dB e
de −37,17 para −24,04 dB. A variante ficou só na bancada. Conferir com
ouvido humano se vale mais a resposta curta, a longa ou a voz sem efeito.

### 15/12 · Quanto esperar para trocar de perfil

Uma pausa medida pode começar antes de terminar a proteção da linha.
Desconte essa diferença e exija que ainda reste um tempo local inteiro
antes da próxima linha e do fim da gravação. Não prolongue a pausa por
causa do atraso da legenda. Sem pausa medida, o fim da legenda sozinho
não autoriza a troca.

Comparei `nextProfileBoundary` de `a942adaa` e a revisão com as mesmas
janelas protegidas de `planRoteiro` (semente 1). Em 856 gravações com
letra, andamento e batidas, simulei o pedido em 1 s e a cada 10 s até
5 s antes do fim. Repeti retirando as batidas. A espera considera
somente pedidos com uma próxima janela na própria faixa.

| Grade | Pedidos | Com janela antes → depois | Mediana (s) | P90 (s) |
| --- | ---: | ---: | ---: | ---: |
| Gravada | 17.012 | 16.009 → 16.041 | 5,63 → 4,95 | 40,79 → 36,92 |
| Removida | 17.012 | 8.007 → 9.310 | 33,26 → 25,14 | 114,23 → 94,50 |

Com a grade, 35 pedidos ganharam uma janela e três perderam a última
opção. Nos três, o reconhecimento acabava depois da voz e faltava a
medição da pausa final. Em outros sete a espera aumentou. Em um deles,
a linha seguinte começava em 24 ms para um tempo local de 372 ms.
Nenhuma nova escolha interceptou uma janela protegida no primeiro tempo.
A medição é de oportunidades. Uma cauda ou o segundo deck ainda pode
adiar a troca no piloto.

Nas seis gravações antigas da comparação de perfis, com pedidos a cada
2 s, a mediana com grade caiu de 8,15 s para 6,20 s (491 de 525 pedidos
com janela nas duas versões). Em *Dr. Boticário* caiu de 7,96 s para
4,18 s. Em *Carne de Sol* permaneceu em 8,54 s e, sem a grade, nenhum
dos 65 pedidos encontrou uma janela em qualquer versão. Não presumir um
respiro só porque o DJ já esperou muito.

### 16/12 · Forrodélico, comparação guiada em 3bc882cf

O DJ preferiu o Phaser ao seco em um instrumental e na abertura de outra
faixa. Nessa abertura preferiu o Jato ao seco, mas relatou abafamento no
fim. No trecho mais longo escolheu o Médio com Phaser sobre dois Jatos
do Alto. Pediu variações curtas e espaçadas. Em outra passagem preferiu
Rádio, Reverso e Horizonte no Médio. Na resposta vocal de uma terceira
faixa preferiu Reverso, Ping-pong e Eco no Alto. Preservar esses contrastes.

A posição importa. Perto da saída o DJ preferiu tanto o seco quanto uma
combinação de Jato e Phaser em outras posições ao Jato isolado. Preferiu
também uma intervenção perto do fim em outra gravação. Isso não libera os
oito tempos finais protegidos. Dois controles eram idênticos entre A e B,
um com Rádio nos dois lados e outro seco. Não contam como preferência.

Experimento no Alto do Forrodélico, pendente de escuta. Em frases medidas
com pesos iguais, começar com Phaser e evitar Jatos seguidos. Se o segundo
compasso ganha brilho, soltar o Jato na virada. Em solos longos entre
vozes com grade medida, testar um Jato de dois compassos. Manter o ganho
e as proteções da voz, do refrão e da saída.

### 16/12 · Presença no Alto do Forrodélico

Na terceira rodada, o DJ escolheu o Reverso antes da entrada instrumental,
mas considerou a preparação fraca. Aprovou ambas as opções na outra
passagem instrumental e na entrada cantada. Na saída do Ping-pong preferiu
a pausa antes do Jato à abertura de Horizonte sobre o fim da resposta.

Experimento de escuta no Auto do Forrodélico em Alta. O Reverso pode ficar
mais presente antes dos últimos 100 ms, preservando esse final e o ataque
original. Horizonte pode sustentar a largura no centro da janela quando
a margem medida nos dois canais permite. Se não houver margem, conservar
o desenho anterior. Preservar os limites por faixa e a operação manual.
Usar a faixa seca como referência. A preferência desta rodada ainda
depende da escuta do DJ.
