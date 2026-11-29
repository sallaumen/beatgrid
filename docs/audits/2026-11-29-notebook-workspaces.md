# A Cabine — áreas de trabalho para notebook

Esta rodada continua a revisão visual de 28/11, partindo de `f250545a5d8bfcbbc26b3f3e5069f9b3f643aafb` (#364). O objetivo é trabalhar em uma janela de notebook de 14″ sem rolar a página para encontrar uma ação essencial. A referência é **1280 × 720 CSS px** (também 1280 × 800), não a resolução física da tela. O layout limitado passa a valer a partir de 1024 × 576; telefones e janelas ainda menores mantêm um fluxo natural. Filas extensas, formulários detalhados e listas de faixas continuam acessíveis por rolagem interna, não por truncamento.

## Inventário de cobertura e responsáveis

| Superfície | Estados conferidos | Responsável | PR | Status |
|---|---|---|---|---|
| Shell, navegação, player | menu expandido/recolhido, móvel, player fechado/ativo e reserva | Coordenação | #365 | Validada |
| Biblioteca | busca, filtros Acervo/Mixagem, seleção, cabeçalho fixo, menu da faixa e player | Biblioteca | #367 | Validada |
| Ficha da faixa | nove áreas, edição/cancelamento, marcadores, links por fragmento, teclado e histórico | Biblioteca | #372 | Validada |
| Importações | online, disco local, fontes, fila extensa, prévia, confirmação e caminho | Curadoria | #370 | Validada |
| Repertório | panorama, gráficos, lacunas, escolha de gênero, ação de busca | Curadoria | #370 | Validada |
| Revisão de sugestões | renomeação, classificação, auditoria, seleção, edição, estados vazios | Curadoria | #374 | Validada |
| Duplicatas | grupos, estado vazio, ações de verificação e histórico | Curadoria | #374 | Validada |
| Recuperação | sinais de integridade, ausentes, quarentena, filtros e links | Curadoria | #374 | Validada |
| Gêneros | índice, descrições, criação, edição e cancelamento | Curadoria | #374 | Validada |
| Montagem de sets | lista de sets, nome, busca, sequência, arco, ferramentas e set de 70 faixas | Sets | #368 | Validada |
| Sets gravados | importação, busca, lista e estado vazio | Sets | #373 | Validada |
| Estudo de gravação | timeline, player, faixas, edição de recorte, análise, divisão por DJ, foco | Sets | #373 | Validada |
| Discotecagem | decks, mixer, fila, biblioteca, pré-check, Transições, Scratch, MIDI/Fone, ensaio e Viagem | Cabine | #369, #378 | Validada |
| Fila de tarefas | filtros, atualização, histórico real e lista longa simulada | Sistema | #371 | Validada |
| Manutenção | quatro áreas, detalhes, links por fragmento e retorno de Ajustes | Sistema | #371 | Validada |
| Ajustes | três grupos, formulários e retorno contextual | Sistema | #371 | Validada |

## Antes e depois: altura rolável do documento

Medição em 1280 × 720, LiveView conectado com dados reais do acervo. Dimensões do documento **e** do conteúdo principal verificadas; o fato de esconder overflow não é prova de que os controles estejam acessíveis.

| Rota/variante | Antes (px) | Depois (px) |
|---|---:|---:|
| Biblioteca | 720 | 720 |
| Ficha da faixa | 2.130 | 720 |
| Importações online | 2.601 | 720 |
| Importações por disco | 720 | 720 |
| Repertório | 1.428 | 720 |
| Revisão: renomes | 720 | 720 |
| Revisão: classificações | 2.024 | 720 |
| Revisão: auditoria | 720 | 720 |
| Duplicatas | 720 | 720 |
| Recuperação | 2.141 | 720 |
| Gêneros | 1.132 | 720 |
| Montagem de sets (índice) | 10.676 | 720 |
| Montagem de sets (detalhe) | 10.676 | 720 |
| Discotecagem | 917 | 720 |
| Sets gravados | 749 | 720 |
| Estudo de gravação | 2.554 | 720 |
| Fila de tarefas | 720 | 720 |
| Manutenção | 1.172 | 720 |
| Ajustes | 1.055 | 720 |

**13 de 19** rotas/variantes exigiam rolagem da página; a versão reorganizada conserva todas as 19 dentro da janela. A biblioteca recuperou 80 px de área de lista em repouso; o filtro BPM passou de fora da janela para a área útil. A primeira faixa do set passou de y475 a y344; a primeira faixa da gravação, de y560 a y380. O arco do set pode ser expandido quando necessário. A cabine desloca instrumentos para aproveitar a largura sem reduzir os controles principais (41 visíveis vazios; 43 com dois decks carregados).

## Validação e regressão

- Base inicial: `mix lint` passou sem erros. As 57 renderizações da base (três dimensões desktop) registraram os problemas acima.
- Gate antes do merge: `mix lint`, formatação e Credo com a versão fixada em `.tool-versions`, 1.288 testes Elixir (8 excluídos pelos tags já existentes) e 588 testes JavaScript passaram. Não se desativou regra de lint. O primeiro CI de importação mostrou a inversão de ordem da prévia/seleção local; a correção restaurou a ordem original e os 33 testes específicos passaram. Uma tentativa local concorrente com browsers teve timeout de 100 ms em um teste preexistente de QuietMode; o grupo isolado (6 testes) e a suíte completa repetida passaram, sem alteração desse motor ou teste.
- **Após os nove merges de UI, HEAD `27ab8123d3082c46e389eca6aab22249dae2aa6b`:** 114 estados em Chromium e 114 em WebKit (19 rotas/variantes × seis dimensões: 1024 × 576, 1280 × 720/800, 1440 × 900, 2560 × 1080, 375 × 812). Nenhuma falha de conexão, execução JS, largura ou altura do documento desktop/conteúdo principal; nenhum exemplo de detalhe ausente. Novo `mix lint` aprovado, 1.288 testes Elixir aprovados (8 excluídos) e 588 testes JavaScript aprovados. O inventário final confere as 16 rotas de produto; nenhuma rota nova apareceu nesse intervalo.
- 40 navegações na main integrada com o player real ativo (1280 × 720 e 1280 × 800, inclusive as variantes de detalhe, importação e revisão), sem sobreposição ou rolagem de página. Reprodução do player avançou a faixa; o menu e marcadores devolveram foco. Dois decks reais ficaram prontos e a reprodução/pausa do deck A e o atalho de crossfader funcionaram em 1280 × 720 e 1024 × 576, com áudio silenciado no browser de teste. O deck B permaneceu pausado. A cabine teve também 19 interações verificadas, inclusive ferramentas, ensaio e retorno de foco.
- Na verificação extra em 1024 × 576 com player ativo, o documento estava contido mas a biblioteca da cabine tinha viewport de 0 px. O mesmo risco aparecia com títulos longos carregados sem player. O PR #378 oferece a ação **Painéis** em janelas desktop de até 640 px de altura, abre a fila/biblioteca/ferramentas já montadas em uma área limitada e restaura o foco ao fechar. Com reprodução real do player e deck A carregado, a fila ficou com 184 px e a biblioteca com 123 px, sem rolagem do documento e sem sobreposição do player; também funcionou após fechar o player. Em 1280 × 720 o dock continua diretamente visível. A verificação de regressão agora abre/fecha esses painéis pelo teclado e exige ao menos 44 px de viewport das listas, com e sem reserva visual do player.
- Após a correção de janela extrema e as alterações concorrentes de áudio, a matriz repetida passou **114 combinações + 2 estados específicos da cabine por motor**, sem falhas, e o gate completo repetiu a formatação fixada, `mix lint`, 1.288 testes Elixir (8 excluídos) e 592 testes JavaScript. A navegação com player ativo em 1024 × 576 também percorreu 20 estados; o dock corrigido foi aberto e fechado com áudio real e deck carregado.
- 60 verificações de transições entre janela de notebook, menu recolhido/expandido e telefone, sem erro. Ficha: 77 capturas e 313 verificações; biblioteca: 24 capturas e filtros/seleção/player; curadoria: 45 combinações e seis interações, mais a prévia de 18 arquivos WAV temporários sem importar; sets: 36 ações seguras, incluindo recorte e divisão por DJ; sistema: 116 estados e 65 capturas e um histórico longo simulado (sem escrita no banco). Estados/controles ausentes dos dados reais (ex. duplicatas e jobs falhos) ficaram nos respectivos testes de fixtures.
- Evidências em `/tmp/beatgrid-notebook-1129/evidence/` (antes, candidato, integrado, player, reprodução e dimensionamento) e nas pastas por superfície. O gate abaixo permite repetir a evidência sem IDs privados ou caminhos de mídia fixos no código.

### Repetir a verificação

Com o Beatgrid **já rodando** na porta 4003 e os browsers do Playwright disponíveis, execute o gate de dimensões somente-leitura:

```sh
PLAYWRIGHT_MODULE=/caminho/para/playwright node test/browser/notebook_viewports.mjs
BEATGRID_BROWSER=webkit PLAYWRIGHT_MODULE=/caminho/para/playwright node test/browser/notebook_viewports.mjs
```

`PLAYWRIGHT_MODULE` é opcional quando o módulo já pode ser resolvido pelo Node. Nenhuma dependência foi adicionada ao projeto. `BEATGRID_EVIDENCE_DIR` é opcional para capturas. O gate descobre exemplos reais de faixa, montagem e gravação, informa se não houver dados suficientes e falha em erro de página, desconexão, overflow horizontal, rolagem do documento desktop ou conteúdo principal vertical cortado. Além das 114 combinações, testa os dois estados do dock de cabine em 1024 × 576 (reserva visual simulada, sem áudio), confirmando altura útil das listas e retorno de foco. Ele complementa os testes LiveView e a verificação de controles e foco por superfície; não dispara buscas pagas, alterações, importações ou áudio.

## Coordenação e limites

Cinco frentes trabalharam em worktrees separados; a coordenação manteve um responsável único pelo shell e pelo CSS compartilhado. Revisões de PR, gates locais e CI, depois integração da base local com preservação dos caminhos que já estavam modificados. Os PRs de áudio #366, #375 e #377, de outra atuação, foram integrados sem sobrepor a reorganização das telas. A alteração local anterior de `root.html.heex` não integra estes PRs. A comparação é feita na resolução CSS em browsers reais, sem depender de um monitor físico específico. Nenhum arquivo de música foi movido, apagado ou importado, nenhuma preferência foi salva e nenhuma integração paga foi acionada. Hardware MIDI/fones externos não foi certificado; os testes cobrem o motor e o estado da interface. Não há deploy.
