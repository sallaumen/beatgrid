# A Cabine — rodada de refinamento de 28/11/2026

A revisão parte da identidade escura, instrumental e voltada ao DJ já definida em `DESIGN.md`. Não é uma troca de identidade, não muda o motor de áudio, não adiciona dependências nem executa operações sobre arquivos do acervo. Base `f7e323182867224b8dc51ca751638a6e12afc10c` (#328), posterior às revisões de composição #218, #223, #228, #232. Durante a integração, a mudança de áudio em #329 foi preservada. A edição local preexistente de `root.html.heex` não faz parte dos PRs.

## Cinco fases, seis superfícies independentes

| Superfície | Identidade | Unslop | Interação | Movimento | Polimento |
|---|---|---|---|---|---|
| Compartilhado | 307a8ce | 02dae86 | 3525670 (+ correção Escape) | ec9a62a | 21dd860 |
| Biblioteca e ficha | 60e7832 (+ formatação) | b42fa7c | 93e45c5 | a0504bc | e258e81 |
| Curadoria (6 telas) | 474b532 | c127605 (+ teste) | f90cc71 | 2bcece8 | e57a61c |
| Montagem e gravações | 51dd7a2 | 52e198b | e12fa99 | 2fe12c1 | c54a9e2 |
| Discotecagem | 3709076 | e6716c7 | 39208e4 | 5f0fa3f | 75f7b50 |
| Sistema (3 telas) | 7ab797d | 0d6ce4f (+ alias) | 0db39d2 | 20dcbed | d9cc9b8 |

Fluxo: `delivery-coordination` de Elixir Agent Kit 1.2.2; fases `ui-identity`, `playbook-unslop`, `direct-interactions`, `motion-design` e Impeccable `polish`/acessibilidade. As mudanças foram separadas por concern e região, com worktrees e commits independentes. O CSS compartilhado tem um único responsável e precede a adoção dos seus novos tokens.

## Decisões de qualidade observadas

- **Identidade:** navegação recupera a única barra de acento da Cabine (3 px). Na ficha, BPM/tom/ganho formam uma leitura técnica separada da proveniência. A montagem mostra escalas e lacunas reais de BPM, sem inventar valores. O ensaio da cabine informa pré-requisitos na própria região persistente do diálogo.
- **Unslop:** playlists de mesmo nome ficam distinguíveis por faixas reais; listagem de importações usa um único ledger; comparação de gênero usa colunas de largura natural em vez de caixa de fundo aninhada, sem escondê-la. Estado vazio de duplicatas não instrui uma ação que não existe. Indicadores completos são discretos e o trabalho pendente lidera.
- **Interações:** menus de faixa devolvem foco; edição de sugestão foca o campo; o Selo Ouro mostra seu estado efetivo e o retorno ao automático, sem simular gravação. Controles do player fecham o popover por Escape e clique externo. O painel da montagem preserva foco em disclosure comum e foca a busca quando essa é a ação pedida. A cabine separa os sliders e controles nativos das regiões de disclosure.
- **Movimento:** feedback de fundo, borda e cor em 110 ms; disclosure novo entra em 160 ms, opacidade e 4 px, curva `cubic-bezier(.16,1,.3,1)`. Os estados permanecem estáticos sob `prefers-reduced-motion: reduce`; dados e medidores de áudio não ganham animações decorativas. Em navegador, o disclosure completou com opacidade 1 e deslocamento 0, com foco preservado; modo reduzido mediu `animation: none`, `0s` e nenhum deslocamento.
- **Polimento:** ordenação, nomes longos, marcadores, estados vazios/erros, áreas acionáveis e relações acessíveis entre botões, regiões e formulários; telas continuam em pt-BR e dados do DJ permanecem como foram digitados.

## Verificação

- Cada fase compara a interface real com dados do acervo local, nas larguras 375, 1280 e 2560 px, e a rodada final acrescenta 1536 px; a cabine recebeu larguras intermediárias. As matrizes percorrem as 16 rotas de produto e variantes de revisão/importação, mais ensaio, modo Viagem e controles seguros. As fases 1–4 registraram 63 renderizações por fase sem erro de página ou overflow horizontal.
- Reprodução local silenciada pelo Chromium avançou a faixa (duração 171 s); conferidos menu de faixa, Escape/restauração de foco, popover de marcadores, clique externo, edição/cancelamento, disclosure da montagem e presença do slider de cabine. Foi necessário corrigir a ligação de Escape do popover para que funcionasse nos descendentes focados; não se considerou o teste LiveView prova desse comportamento no navegador.
- A suíte de LiveView integrada avançou de 203 testes específicos na primeira fase para 435 na segunda e 438 na terceira/quarta. As divergências de formatação entre o Elixir instalado no Mac e o fixado em `.tool-versions` foram verificadas com o Elixir 1.19.5 / OTP 27; Credo strict e CI por PR são portas de integração, sem supressão de regras.
- Evidências da sessão em `/tmp/beatgrid-refine-1128/evidence/` (matrizes por fase, `interactions.json`, `motion.json`) e nas pastas de evidências por superfície. Os estados que dependem de gravações falhas, trabalho real pendente ou hardware físico não foram fabricados no banco de desenvolvimento; seus testes/fixtures continuam válidos. Nenhuma operação paga, alteração de preferência ou arquivo de áudio foi executada na revisão visual; a cabine foi conferida em repouso, sem certificar hardware físico.

### Fechamento visual do candidato integrado

- A matriz final em Chromium e WebKit registrou **84 estados em cada motor**, nas quatro larguras, sem erro de página ou overflow. As frentes também verificaram navegação por teclado, dados longos, estados existentes e foco no detalhe: biblioteca/ficha 31 capturas e 79 verificações; curadoria 34 capturas e sete interações; sets 28 capturas e 20 interações; cabine 26 capturas e 16 interações em seis larguras; sistema 40 capturas.
- Ajustes descobertos na última conferência: botões de marcação de recorte mediam 18,5 px em 375 px, agora 44 px (desktop permanece 44); retorno de Ajustes para manutenção restaura foco no grupo/operação em todas as quatro larguras sem interferir na abertura comum da página; controles de posição e volume do player medem 24 px de área acionável, marcadores anunciam um único tipo selecionado e o anel de foco de 2 px fica dentro da borda do seletor.
- Antes destas correções finais, o gate completo já registrara lint aprovado, 1.283 testes Elixir (8 excluídos) e 578 testes JS. O gate e a matriz são repetidos após a integração das correções.
