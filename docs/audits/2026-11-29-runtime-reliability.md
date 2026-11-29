# Beatgrid — confiabilidade da execução e fronteiras (29/11/2026)

## Escopo e critério

Continuação da auditoria de qualidade: ciclo de vida dos processos externos, transações da divisão de gravações, limites de leitura de faixas e uma extração de apresentação da Discotecagem. Risco principal: processo externo escrevendo depois do timeout/cancelamento e concorrência na persistência. Workflows `process-lifecycle`, `abstraction-layers`, `architecture-review` e `module-design` (Elixir Agent Kit 1.2.2). Base `80cb8611` (#415), lint aprovado e zero ciclos compile-connected. Nenhuma mudança no motor de áudio por esta frente, migrations, configuração de produção, dependências, filas ou portas de IA/Soundcharts. O Python continua opcional conforme o README.

## Mapa de responsabilidades e entrega

| Responsabilidade | Achado verificado | Alteração | PR |
|---|---|---|---|
| `Cli.Command` / proprietário do Port | O `System.cmd` dentro de uma tarefa podia continuar no SO mesmo após a tarefa retornar timeout. | API de argv explícito; proprietário efêmero monitora chamador, verifica grupo Unix, controla prazo absoluto e cancela grupo próprio. | #420 |
| `Audio.SetSegmenter.LibrosaCli` | Cada mensagem de progresso renovava o prazo; kill do líder não garantia filhos. Callback com erro também deixava execução. | Redutor em streaming no chamador, com proprietário controlando o processo, linhas completas, mesmo protocolo e tempo padrão. | #422 |
| Adapters locais | 10 módulos ainda executavam `System.cmd` via callback opaco. | Comandos gerenciados de metadata, análise, integridade, marcação, loudness, ganho, partes, recorte, tags e frame sampling; snippet AudD local. | #424 |
| Download e backup | Downloader podia continuar escrevendo após timeout; retry/limpeza simultânea era arriscado. | Três módulos migrados (YouTube, origem de gravação e pg_dump), argumentos, stdin, ambiente, códigos e timeouts preservados. | #425 |
| Divisões DJ (`Mixes`, `DjPart`, `MixQuery`) | Manual guard fora da transação; insert com bang podia abortar por nome excessivo, workers/LiveView não tratavam o erro. | Lock compartilhado da gravação antes da decisão, `Repo.transact`, validação varchar por codepoints, rollback e resultados corretos em quatro origens. | #423 |
| Leitura (`Tracks`) | Seis consumidores externos ao agregado ainda dependiam de `TrackQuery`. | Delegações coerentes na fachada de domínio, SQL, filtros, defaults e política de quota mantidos. `NameSync` continua interno a Library. | #419 |
| Apresentação (`BoothTracks`) | Lista de montagem e biblioteca e identidade das faixas estavam misturadas aos eventos/hooks da cabine. | Extração dos componentes coesos (~388 linhas deslocadas); mesmos atributos, estado/eventos no LiveView, sem JS/CSS novo. | #418 |

### Ciclo de vida de um comando

A execução gerenciada é um processo de duração limitada (não um cache nem uma nova infra), por invocação. Ele possui o Port, seu grupo e deadline; o chamador possui o acumulador/redutor e continua recebendo eventos. O launcher fixo aguarda um handshake antes de executar o argv, fecha stdin do comando e permanece líder enquanto o comando de primeiro plano executa. `ps` verifica PID=PGID do Port antes de iniciar e novamente antes de encerrar; o encerramento é limitado ao grupo verificado, nunca ao grupo do BEAM ou a uma busca genérica por nome. `Port.info` ainda deve corresponder ao PID ao cancelar. Uma saída normal aguarda status e EOF para não perder os últimos bytes. Timeout absoluto não é reiniciado por output; morte do chamador ou exceção no redutor cancela pelo proprietário. O resultado de uma exceção recuperável mantém reason/stack e não anuncia sucesso se a limpeza não puder ser confirmada.

O escopo é de subprocessos **de primeiro plano e descendentes no mesmo grupo verificado**, não processos deliberadamente destacados nem uma garantia após terminar toda a VM de forma abrupta. Se o líder desaparecer e não for mais possível verificar a identidade do grupo, não enviamos um sinal a um grupo desconhecido: há erro específico. `Cli.run/2` antigo permanece para o adapter Claude (port de IA explicitamente fora desta rodada), portanto a garantia não se estende a esse caminho. A arquitetura não adiciona pacote ou serviço; usa Port e utilitários POSIX já existentes no Mac/Linux. Medida local de 30 invocações de `/usr/bin/true`: mediana `System.cmd` 2,04 ms → `Cli.command` 6,38 ms (custo de verificação/ownership ~4,3 ms por comando, não medição da latência global do app).

- Prova Mac de separação: os PIDs de launcher e filho tinham o PGID do launcher; sinalizar esse grupo de fixture cancelou os filhos sem late-write. Testes independentes confirmam timeout, morte do chamador, exceção do redutor, ambiente/argv/EOF, saída não zero, stdin fechado e prazo sob progresso contínuo.
- Streaming: 11 testes baseline; 3 regressões reproduzidas (fluxo de progresso ultrapassa prazo, late-write por abandono e callback); 17 aprovados depois; 23 no gate integrado com core. Buffer trata fragmentos/UTF-8 e várias linhas, mantendo registros finais newline-terminated e callback no mesmo processo.
- Adapters: 16 chamadas de 13 módulos migradas; duas regressões reais reproduzidas com scripts finitos/arquivos temporários em ffprobe e yt-dlp. 61 aprovados em seam isolado e 75 no gate integrado com streaming/core e ffprobe/ffmpeg reais sobre mídias sintéticas; 3 testes opcionais de librosa/mp3gain excluídos nesse gate. Não houve download externo, reconhecimento pago ou backup real. `rg 'Cli.run\(|System.cmd\(|Port.open\(' lib/beatgrid` deixa somente o port de IA legado e os 3 pontos de infraestrutura gerenciada (Port, ps, kill).

### Divisão por DJs: transação e concorrência

`MixLive` (manual/chapters) e workers (audio/image) → `Mixes` → `MixQuery.lock` (gravação) → reavaliar divisão manual **sob lock** → calcular as mesmas partes/snap/cauda → delete + inserts transacionais → commit ou erro com rollback. Clear, rename e delete também usam o lock, refazendo a leitura para não aplicar ação desatualizada. Chapter role e enqueue ficam na mesma transação, com os efeitos ordenados como antes. Os workers tratam erro de persistência como falha; análise opcional mantém a gravação pronta, sem publicar completion enganoso. A divisão manual anterior não é substituída por um resultado automático. Limites de coluna e timestamps inválidos retornam dados de erro, interface mostra estado ao usuário em vez de crash. Testes com fixtures/telemetria verificam lock→manual guard→delete→insert, casos das quatro origens e rollback. RED: 93/101, oito falhas reproduzidas. GREEN: 103/103 integrados. Uma fixture visual precisou de dois segmentos-âncora distintos para testar a falha de persistência (o snap antigo deduplicava duas entradas na mesma âncora legitimamente); precedência/dedup não foi alterada.

### Fronteiras e apresentação

Consultas externas a Library (Mixing, Mixes, Soundcharts contexto, Sets.Planner, Repertoire, Settings.Registry) usam `Tracks`, sem alteração no SQL ou acesso pago. A leitura de backfill mantém inclusive faixas ligadas não presentes e preloads. Nenhum acesso direto a `TrackQuery` permanece fora da Library na camada web/domínio. A escolha do limiar instrumental continua na implementação que o usa, delegação explícita na fachada. `xref` sem novos ciclos compile-connected.

Discotecagem: comparação 4 combinações Chromium/WebKit × 1280×720/1024×576, 70 linhas de set, 50 de biblioteca, browse, busca vazia, Limpar + retorno de foco e estado pausado. Em 16 estados o DOM funcional antes/depois é idêntico (apenas atributos/comentários de debug de origem do HEEx mudam); geometria e viewport preservadas. 68 testes focados e compilação sem erros. Nenhum evento, hook, áudio ou alteração real dos sets.

## Limites e próximas decisões

- **Gold/enrichment:** não converti a exceção restante para erro retornado superficialmente. Após a chamada ao provider, o fluxo atual ignora resultados de escrita e registra tentativa no no-match; retornar erro sem contrato de worker poderia contar sucesso ou repetir consumo. Projetar durabilidade do resultado pago e concorrência de exclusão de faixa em uma frente específica, sem redisparar o Soundcharts. Sem mudança de quota/port nesta rodada.
- **AI.ClaudeCli:** único consumidor de `Cli.run/2` legado, mantido pela regra de não alterar o port de IA nesta frente. Uma eventual migração precisa preservar parsing/timeout/credenciais e não fazer chamadas pagas em testes.
- **Chão da cabine:** não extrair mecanismos de deck, mixer, MIDI e hooks durante a revisão concorrente do motor. A extração entregue envolve responsabilidade de apresentação, não meta artificial de tamanho de arquivo.

## Validação

Evidências em `/tmp/beatgrid-reliability-1129/`, sem dados de música ou segredos no git. Comandos reprodutíveis: `mix lint`, `mix compile --warnings-as-errors`, `mix test`, `node --test test/js/*.test.mjs`, `mix xref graph --format cycles --label compile-connected`, `PLAYWRIGHT_MODULE=/caminho/para/playwright node test/browser/task_journeys.mjs`. No gate de adapters, incluir as etiquetas reais `--include ffprobe --include ffmpeg` com fixtures temporárias. Projeto local, sem deploy.


### Gate integrado

- Sete PRs de implementação (#418–420, #422–425) mergeados com CI verde. O Mac está sincronizado com `19ac22bc`, incluindo #415, #416, #417 e #421 das outras frentes de áudio; 47 caminhos de implementação já eram idênticos e três caminhos externos limpos foram atualizados. Layout raiz alterado antes da tarefa preservado byte a byte.
- `mix lint` completo aprovado (Credo, Sobelow, Dialyzer, formatação), compilação com warnings-as-errors aprovada na candidata, **1.371 testes Elixir aprovados (9 exclusões padrão)** e **615 testes JS aprovados** na versão integrada. `xref`: zero ciclos compile-connected, 11 grupos sem filtro (sem mudanças artificiais no roteador/schema).
- Gate focado de comandos e mídias: 75 aprovados, três opcionais excluídos; 103 testes de transação/ficha/workers; 270 de core/fronteiras/Discotecagem. Matriz candidata: 42 percursos de navegação, 232 estados de janela, 20 de movimento e 38 de contraste, sem falhas; comparação visual específica da cabine em 16 estados. O gate browser foi repetido após o merge e seus resultados estão nos logs `final-*`.
