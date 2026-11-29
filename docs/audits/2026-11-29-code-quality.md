# Beatgrid — arquitetura e qualidade de código (29/11/2026)

## Escopo e critérios

Rodada de manutenção após o refinamento da interface. Risco principal: responsabilidades atravessando limites, falhas de execução e duplicação de regras. Workflow `architecture-review` (Elixir Agent Kit 1.2.2), com `house-patterns`, `abstraction-layers`, `code-consolidation` e testes de caracterização nas respectivas frentes. A divisão preservou o desenho da Cabine, os contratos de domínio, os nomes persistidos de workers e os dados do DJ. Não houve troca de dependências, configuração de produção, migrations, filas ou adapters selecionados; não houve chamadas pagas.

Base `394b1389`: lint completo aprovado. O `mix xref graph --format cycles --label compile-connected` tinha **zero ciclos**; a modalidade sem filtro tinha **13 grupos**, não 13 falhas. Não se alterou o roteador/rotas verificadas nem associações legítimas apenas para reduzir o número. Os PRs #404 e #413, de outra frente de áudio, foram incorporados sem sobrescrever alterações.

## Mapa de responsabilidades

| Conceito/owner | Antes e consequência | Depois | PR / owner |
|---|---|---|---|
| Biblioteca (`Tracks`, `TrackQuery`, `Track`) | 8 chamadas em 4 LiveViews dependiam diretamente do módulo de consulta, apesar do contexto ser o contrato público. | Os quatro métodos passam por `Tracks`; SQL, paginação, ordenação, preload e seleção permanecem idênticos. | #406 / library |
| Ouro (`Gold`, `Tracks`) | `Gold` decide e escreve, `TrackQuery` lê limiar de `Gold`, `Tracks` chama query: ciclo de dependência. | `Gold` devolve transições; `Tracks` aplica a escrita. Os dois consumidores YouTube preservam a ordem de enfileiramento/refinamento e as mesmas decisões. | #412 / library |
| Sets (`Sets`, `Planner`, `RecSetQuery`) | `Sets` segura lock e chama `Planner`, que volta a `Sets` para escrever, estimar e consultar. | `Planner` entrega escolhas ordenadas, sem escrever; `Sets` mantém persistência, lock, transação e broadcast. `RecSetQuery` possui a leitura cruzada. | #410 / sets |
| Comando externo (`Cli`) | `Task.async` ligada ao chamador propagava exceção/saída antes de devolver o resultado previsto pelo contrato. | Falhas recuperáveis viram dados, com stack/reason; a ligação continua para cancelamento do chamador, e o limite da tarefa BEAM continua. | #405 / root |
| Probes e quadros (`Audio.Ffprobe`, `Video.FrameSampler.FfmpegCli`) | Quatro pontos `System.cmd` brutos podiam bloquear a tarefa chamadora, contrariando o contrato local. | Limite via `Cli.run`, stdin fechado em vídeo, 30 s no ffprobe e 70 min nas etapas de vídeo (mesmo teto do worker); erros anteriores preservados. | #408 / curation |
| Fila (`Jobs`, `Oban.Job`, `JobsLive`) | Vocabulário de estados duplicado; retry/cancel retornava :ok mesmo quando Oban não alterava linha; `String.to_integer` na borda. | Um contrato de estados, ação contabilizada sobre ID/estado elegível, erros estruturados e feedback preciso, sem novas operações de produção. | #409 / system |
| Gravações (`Mixes`, `Segment`, `MixAnalyzeWorker`) | Inserção imperativa com bang dentro de transação: alterações inválidas levantavam exceção; diagnóstico extenso podia falhar no varchar(255). | `Repo.transact` devolve changeset e desfaz deleção/inserção parcial; worker conserva análise anterior e comunica falha, com motivo completo no retorno e texto persistido limitado. | #411 / root |
| Apresentação de gravações (`MixPresentation`) | Duas telas repetiam status, tom, rótulo de origem, relógio e percentuais. | Contrato específico de apresentação compartilhado, mantendo a diferença significativa — vazio no índice versus 0% na ficha. | #407 / booth |

Não há novo consumidor de `Repo` na camada web. `rg 'TrackQuery' lib/beatgrid_web` não retorna ocorrências. O restante dos consumidores de consulta de domínio não foi migrado mecanicamente (Mixing, Mixes, Soundcharts, Repertoire, Settings.Registry e Planner); são fronteiras a analisar pelo contrato, não substituições automáticas. `NameSync` é interno a Library.

### Operações e prova das fronteiras

- **Consulta da Biblioteca:** `LibraryLive.handle_params` → carregar → `Tracks.count_library/library` → `TrackQuery` → `Repo`, com os mesmos filtros, preload, página e contagem total (ainda que a página contenha menos linhas). Comparação e seleção de IDs não sofrem limite/offset. Sem writes.
- **Plano:** `RecSetLive` → `Sets.plan` → lock do set → `Planner.selections` (pool uma vez) → `Sets.clear` condicional → calcular transição e inserir cada escolha no contexto → commit → um broadcast. A ordem foi medida por telemetria SQL; escolhas não mutam a coleção. Sem candidatas, a troca preserva a seleção anterior e não publica mensagem. O teste com posição no limite int4 força a segunda inserção a falhar após a primeira e confirma rollback integral e ausência de broadcast. Nenhuma alteração em schema de teste.
- **Ouro:** download/upsert → os três enqueues de análise existentes → avaliar candidato → `Tracks` aplica, se necessário. Enrichment → reload/repropose → transição Ouro → marca da tentativa no no-match. `:already_linked` devolve a mesma faixa, erro alheio não altera Ouro, override manual e status prévio continuam preservados. Porta de Soundcharts/AI inalterada. Testes com mocks.
- **Falha de análise:** `MixAnalyzeWorker` → segmenter mock → `Mixes.replace_segments` → transação (delete e inserts) → changeset inválido reverte tudo → status failed e broadcast. O teste verifica a identidade da análise prévia, o retorno de erro e que não foi emitido :ready. O diagnóstico comprido não impede persistência do estado.
- **CLI:** os testes provaram que o chamador morria no código antigo; na versão nova recebe erro e stack ou exit reason. O timeout termina a tarefa BEAM e o abandono do chamador ainda a encerra. Probes e quadros foram exercitados com scripts locais temporários e arquivos sintéticos, inclusive ffprobe/ffmpeg reais. Não foi feito download de vídeo externo.
- **Jobs:** a API instalada do Oban retorna `:ok` para retry/cancel individual mesmo quando o alvo já não é elegível. As APIs contabilizadas com query por ID e estado retornam quantas linhas mudaram e mantêm o engine/notifier. Os testes cobrem estado válido, terminal, indisponível e ID inválido em fixtures, além do último feedback na LiveView. Nenhuma tarefa real cancelada, reexecutada ou limpa.

## Evidência do resultado

`mix xref graph --format cycles --label compile-connected` continua **0**; sem filtro, **13 → 11** (removidos exatamente Ouro e Sets/Planner). Ciclos remanescentes incluem associações de schemas e rotas verificadas; também há conjuntos contexto/worker que precisam de análise específica de enfileiramento antes de uma alteração. Não são uma meta de zero indiscriminada.

Caracterização e regressões: 254 testes de biblioteca e baseline de planner; 40 testes do planner antes da refatoração; 83 de rollback/sets e análise; 142 de fila/apresentação/sets; 147 de Ouro/consultas/planejamento com mocks; 68 de análise e adapters, incluindo os testes etiquetados ffprobe/ffmpeg. As duas regressões da tarefa CLI e as duas de segment replacement falharam no código anterior e passaram após a correção. A falha adicional de persistência de diagnóstico longo foi detectada na primeira tentativa e corrigida, sem esconder erros.

Comparação renderizada: 5 linhas de gravações e 3 detalhes reais em 1280×720 e 1024×576; dados renderizados antes/depois idênticos (texto, classes, links, nomes acessíveis, cobertura, medidas); sem erros. No notebook 1280×720, screenshots idênticos. Nenhuma refatoração de desenho ou áudio.

## Dívida remanescente priorizada

1. **Ciclo de vida de subprocessos OS.** Um teste local finito mostrou que `Task.shutdown` encerra o BEAM task, mas o processo externo pode completar depois do retorno de timeout. Isso não foi mascarado: reaping de descendentes exige contrato de comando/Port e estratégia explícita de ownership, não `Task.Supervisor.async_nolink` isoladamente. Preservar cancelamento, limpeza de diretórios temporários e escrita concorrente em retries. Não foi introduzido um timeout de vídeo menor que o teto do worker.
2. **Erros como dados restantes.** `Mixes.do_replace_dj_parts` ainda usa `Repo.transaction` e `insert!`; os consumidores manual/chapter/audio/image têm contratos diferentes. Mudar isso exige testes das quatro origens, proteção do manual e mensagens/estados do worker. `Tracks.set_gold_status` mantém a semântica preexistente de falha neste refactor de ciclo; tratar a falha separadamente para não alterar silenciosamente fluxos de quota/enrichment.
3. **Fronteiras de leitura entre contextos.** Avaliar os seis consumidores de `TrackQuery` fora da própria Library (incluindo o limiar em Settings e as delegações em Repertoire). Evitar uma fachada que só declare dezenas de funções sem um limite coerente.
4. **Vista da cabine.** O LiveView mistura muitos componentes/colocated hooks e eventos, mas a frente de áudio está ativa. Extrair uma responsabilidade com contrato/testes por vez após coordenação; volume de linhas sozinho não justifica reestruturação e não se tocou no motor concorrente.

## Reprodução

```sh
mix lint
mix compile --warnings-as-errors
mix xref graph --format cycles --label compile-connected
mix xref graph --format cycles
mix test
node --test test/js/*.test.mjs
PLAYWRIGHT_MODULE=/caminho/para/playwright node test/browser/task_journeys.mjs
```

Evidências locais `/tmp/beatgrid-quality-1129/`, sem dados de música/segredos no git. O projeto continua local, sem deploy.


## Validação integrada

- Oito PRs de implementação #405–412 mergeados com CI verde. `main` integrada em `3f8cceda` (inclui #404 e #413 das demais frentes), lint completo aprovado novamente (formatação, Credo, Sobelow, Dialyzer), compilação sem warnings e **1.341 testes Elixir aprovados, 9 exclusões do gate padrão** (oito anteriores e uma nova fixture etiquetada ffmpeg, exercitada no gate focado). 605 testes JS aprovados.
- O gate focado de 68 incluiu ffprobe/ffmpeg reais em mídia sintética; a análise de visão usa apenas mocks. Nenhum acesso a serviços externos.
- Na candidata com as mesmas mudanças Elixir/HEEx: 42 percursos em Chromium e WebKit, 114 estados de janela e dois extras por motor (232), cinco transições × duas preferências × dois motores (20), 38 estados de contraste e 1.584 amostras planas elegíveis sem achados. Sem falhas, transbordamento desktop ou amostras ausentes. Os gates de navegador e transporte foram executados novamente após sincronizar as mudanças de áudio externas; os resultados ficam nos logs locais `final-*`.
- `xref` integrado confirma 0 ciclos compile-connected e 11 grupos sem filtro. A alteração local preexistente no layout raiz permaneceu byte-idêntica, e artefatos das outras frentes permanecem intactos.
