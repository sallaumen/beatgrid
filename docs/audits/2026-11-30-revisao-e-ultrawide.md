# Revisão de código e ultrawide

A revisão partiu da versão da cabine em `bc9e97be` e terminou a leitura na versão publicada em `c500c52c`. O intervalo abrange 62 arquivos, incluindo a seleção de faixas, os eventos compartilhados entre editores e as sete entregas da rodada de páginas. A [revisão anterior](2026-11-30-frentes-desktop.md) descreve as tarefas de DJ usadas como referência.

## Isolamento da cópia em uso

O checkout principal serve a sessão do DJ. Cada frente e a integração trabalharam em worktrees externas distintas. As verificações usaram compilações e assets privados, PostgreSQL de teste com uma partição por worktree, Oban manual e endpoints efêmeros.

A regra de isolamento foi publicada em `58836512` e aplicada à cópia principal antes das mudanças do aplicativo. Esse commit altera somente `AGENTS.md` e `CLAUDE.md`. O teste do procedimento rejeitou a cópia primária, outra worktree e uma worktree aninhada sob o diretório observado. A pasta externa designada passou. Os hashes do CSS e do JavaScript servidos, assim como o do template que já tinha uma edição local, coincidiram antes e depois.

## Achados da revisão

| Fluxo | Como reproduzir | Critério para aceitar a correção |
| --- | --- | --- |
| Montagem | Abrir dois editores e reenviar uma técnica que já estava salva, inclusive na reconexão | Preservar o motivo e o ponto de saída aprendido. Uma edição antiga não substitui uma decisão mais recente. |
| Importações | Abrir uma recomendação e navegar para outra na mesma LiveView | O título, as ações e o resultado da busca pertencem à recomendação atual, inclusive ao voltar pelo navegador. |
| Gêneros | Mover pela Biblioteca uma faixa de Baião para Xote enquanto Gêneros permanece aberto em outra janela | Ao retornar à janela, a contagem passa de 1/0 para 0/1 e o texto em edição continua no formulário. Focar um campo dentro da página não consulta as contagens. |
| Revisão de sugestões | Tentar salvar um nome inválido antes de confirmar as operações da fila | Exibir o erro e manter a proposta fora da seleção automática para aplicação. Uma sugestão que saiu da fila também pode ser recusada sem derrubar a conexão. |
| Discotecagem | Focar o player global com a cabine aberta e usar o teclado | O slider mantém seu foco. Um atalho usado fora da cabine não aciona a automação dos decks. |
| Ajustes | Abrir dois editores e submeter no primeiro o campo intacto depois que o segundo alterou o valor | A preferência salva pelo segundo editor é preservada. |
| Fila de tarefas | Acompanhar uma nova tentativa depois de um erro anterior | Erro antigo fica no histórico. O estado e o erro correntes permanecem distinguíveis. |
| Backup e testes | Executar o teste de backup com `MIX_TEST_PARTITION` preenchida | O teste verifica o nome exato do banco daquela partição. |

## Uso da tela de 3440 × 1440

| Página | Resultado observado no navegador |
| --- | --- |
| Biblioteca | A tabela passou de 1.840 px, alinhada à esquerda, para 2.160 px centrados na área de trabalho. Álbum e duração distinguem versões da mesma faixa. |
| Ficha da faixa | O transporte fica junto da identificação da música enquanto os campos de edição usam uma área própria. |
| Importações | A fila de downloads tem uma terceira coluna quando há downloads para acompanhar. |
| Gêneros | Quatro descrições podem ser comparadas lado a lado no ultrawide, e duas no notebook. |
| Repertório | As quatro distribuições do acervo cabem na mesma linha. |
| Revisão | A distância entre o título e o controle de seleção caiu de 1.262 para 770 px. O teclado atravessou o separador de sugestões rejeitadas na ordem de leitura. |
| Duplicatas | Cópias da mesma gravação ficaram lado a lado mesmo com caminhos de comprimentos diferentes. |
| Recuperação | Cada linha da quarentena passou de 84 para 73 px, com origem e destino juntos. |
| Montagem e editor de set | Abrir o planejamento ampliou o painel de 399 para 559 px. Os estilos ficaram em duas colunas. O bloco de estilos caiu de 393 para 203 px de altura e a sequência ganhou 80 px de largura. |
| Sets gravados | O indicador de abertura agora fica a 12 px do título, antes ficava a 322 px. |
| Ficha da gravação | A identificação e os quatro indicadores ocupam uma linha. O transporte subiu 63 px. |
| Discotecagem | BPM, tom e destino A/B ficaram alinhados entre a biblioteca e a fila. O título passou de 351 para 377 px. A distância entre o sentido do filtro e a frequência caiu de 326 para 5 px. |
| Fila de tarefas | Os filtros ficaram lado a lado com o histórico, que ganhou 82 px de altura. |
| Manutenção | As quatro áreas aparecem em duas colunas com acesso direto às operações. |
| Ajustes | Os oito controles aparecem em três grupos. Redimensionar durante uma edição preservou o rascunho e o foco. |

Controles essenciais e rolagem interna foram verificados também em 1280 × 720. Nessa largura, a cabine conservou os 236 px do título, e Ajustes e Manutenção conservaram a navegação por grupo.

## Organização das mudanças

As regras de concorrência de transição ficaram no contexto de sets e o bloqueio da linha de associação ficou no módulo de consultas. Repetir uma edição já aplicada retorna sem gravar nem transmitir outra atualização. As decisões de navegação, foco e retorno de erro permaneceram nas LiveViews e nos hooks que possuem os controles. As regras de leitura e de layout compartilhadas pela curadoria e os estilos da ficha ficaram nos respectivos arquivos CSS. Gêneros atualiza a leitura ao voltar à janela. Em Chromium, a troca de abas foi verificada usando o navegador completo com emulação de foco desativada. No WebKit, o retorno de teclado à janela gerou foco nativo. Cada retorno atualizou as contagens uma vez. A revisão dos eventos de catálogo, mudança de estilo e da âncora de retorno da Biblioteca também verificou os consumidores já ativos em outra janela.

## Como repetir a revisão visual numa worktree

Depois de preparar a worktree e a partição conforme [AGENTS.md](../../AGENTS.md#agent-worktrees), disponibilize o Playwright com Chromium e WebKit no ambiente. A variável `PLAYWRIGHT_MODULE` aceita o caminho do módulo quando ele não está no caminho padrão do Node. Rode a partir da worktree:

```sh
MIX_ENV=test mix assets.build
MIX_ENV=test mix run --no-start test/browser/notebook_viewports.exs
MIX_ENV=test mix run --no-start test/browser/set_preparation.exs
MIX_ENV=test mix run --no-start test/browser/review_queues.exs
```

As três entradas usam a mesma preparação em `test/support/browser_fixture.ex`. A matriz confronta as URLs visitadas com o roteador Phoenix, confirma a aba renderizada e exige que as colunas e os grupos apareçam de fato no ultrawide. A biblioteca de teste é temporária. Uma exceção durante um cenário também encerrou o endpoint, reverteu o registro de teste e removeu os arquivos de mídia temporários.

## Resultado integrado

- `mix lint` passou. O ExUnit registrou 1.449 testes, zero falhas e três exclusões opcionais de librosa e mp3gain. Os testes com ffmpeg e ffprobe rodaram. Passaram 681 testes JavaScript.
- Chromium e WebKit visitaram as 16 rotas em 19 variantes e sete janelas por motor, totalizando 266 combinações. As fichas de faixa, set e gravação abriram dados relacionados reais da fixture. Os roteiros de edição e de fila também exercitaram a mudança de técnica pelo teclado e o cancelamento de quarentena.
- A integração também passou por 14 roteiros da cabine com mídia sintética, além do cenário em que o DJ sai da ficha de faixa com o player tocando e abre a cabine. Nos dois motores, ajustar o volume de 50 para 51 ou a posição de 22 para 23 segundos conservou o crossfader em 50.
