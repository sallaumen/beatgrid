# Coleção e escuta em uma tela de notebook

A referência principal foi a janela de 1280 × 720 CSS px. A revisão começou em `9ad7a001`, com o lint completo passando. A comparação usou o mesmo acervo local nos dois lados. Os testes de gravação usaram o banco de teste com rollback.

## Checklist da versão integrada

| Tela e responsável | Antes | Conferência |
| --- | --- | --- |
| Biblioteca · Coleção · #451 | Com as colunas de energia e volume ocultas, esses critérios de ordenação ficavam inacessíveis. Em 375 px, o cabeçalho ocupava 150 px. | Os oito critérios ficam disponíveis no notebook. O cabeçalho de celular mede 104 px. Foram conferidos busca vazia e única, seleção, título longo, menu da última pasta visível e retorno de foco. |
| Capas com prévia · Componentes · #450 | Nas primeiras 11 linhas, a falta de arte repetia uma capa colorida com dois símbolos. | A prévia ocupa o centro da capa ausente. A imagem disponível conserva o controle no canto. Foram conferidos os dois estados, a falha de carregamento, o foco e a preferência por movimento reduzido. |
| Revisão · Curadoria · #449 | Uma sugestão de classificação ocupava 160 px. Cabiam três fichas completas. | A mesma ficha mede 96 px. Cabem cinco, com o botão Marcar de 89 × 36 px. Nas três abas, foram conferidos seleção, comparação, histórico, edição e devolução do foco à faixa correta. |
| Importações · Origens · #452 | Em 1366 × 768, o campo de caminho ocupava 1092 px e o navegador de arquivos começava fechado. O histórico de playlists empurrava as avulsas para baixo. | Caminho e navegador de arquivos aparecem lado a lado. A seção de avulsas começa 50 px mais acima. Entrar em uma pasta, navegar por teclado, abrir uma playlist, ordenar e voltar da fila foram conferidos. |
| Repertório · Distribuições · #456 | A lista de 28 intervalos de BPM ocupava 793 px a 1366 × 768. O intervalo mais frequente ficava fora da área visível. | O gráfico e o resumo ocupam 201 px. A lista de contagens exatas abre pelo teclado. A janela curta permite escolher uma das quatro distribuições. Em 1280 × 720, o histograma cabe acima do player aberto. |
| Sets gravados e estudo da gravação · Escuta · #454 | A ficha com 23 trechos mantinha 46 campos de edição na lista de escuta. O campo do título tinha 166 px. | Cada linha dedica até 386 px à identificação na mesma amostra. Enter abre a edição. Foram conferidos erro de comprimento, correção, gravação, recarga e preservação do rascunho em outra aba. |
| Menu lateral e player · Navegação · #453 | O destino ativo aparecia cortado em 37 de 48 combinações de rota, altura, menu e reserva do player. | O destino ficou visível nas 48. Foram conferidos rolagem manual, clique, redimensionamento, teclado e histórico em Chromium e WebKit. |

## Cobertura das demais rotas

| Tela | Responsável | Estado conferido na versão integrada |
| --- | --- | --- |
| Ficha da faixa | Navegação | Ida e volta pela Biblioteca ordenada, faixa vizinha, seção ativa, marcadores e foco de retorno. |
| Duplicatas e Gêneros | Curadoria | Rota, navegação e limites da área de trabalho nas seis janelas. A lista de duplicatas conserva a prévia compartilhada de áudio. |
| Recuperação de arquivos | Curadoria | Origem, filtros, ficha e retorno no histórico. |
| Montagem de sets, lista e detalhe | Sets | Busca vazia, escolha de set, posição direta, cancelamento, recarga e retorno à origem. |
| Discotecagem | Cabine | Fila e biblioteca, player, dois decks carregados, reprodução e pausa do A, crossfader por teclado e modal de ensaio. |
| Manutenção e Fila de tarefas | Operações | Origem da tarefa, histórico filtrado e retorno com foco. |
| Ajustes | Preferências | Troca de grupo, preservação de rascunho e descarte. |

A checklist detalhada de abas, ferramentas e modais das demais áreas segue no [inventário dos espaços de trabalho](2026-11-29-notebook-workspaces.md).

## Verificação local

Os sete PRs de interface estão no commit `ddcec666`. A compilação e o lint passaram em uma cópia isolada desse commit. A suíte padrão passou em 1.418 testes Elixir e 640 testes JavaScript. Seis integrações opcionais de ffmpeg e ffprobe também passaram. A fixture de sets e edição de trechos passou em três janelas com os dois navegadores. A gravação ocorreu em uma transação de teste revertida ao fim.

## Como repetir

O inventário cobre as 16 rotas LiveView do produto. A matriz inclui 375 × 812, 1024 × 576, 1280 × 720, 1280 × 800, 1440 × 900 e 2560 × 1080. Em notebook e desktop, o documento cabe na janela. Listas extensas mantêm sua própria rolagem. A reprodução foi conferida pelo avanço do áudio no navegador silenciado. Aferição acústica e hardware MIDI ficaram fora desta rodada.

Com o app local em `127.0.0.1:4003`, os comandos abaixo usam o Playwright já instalado. Execute os três primeiros com `BEATGRID_BROWSER=chromium` e com `BEATGRID_BROWSER=webkit`. O último abre um endpoint isolado para testar gravações com dados descartáveis.

```sh
export PLAYWRIGHT_MODULE=/caminho/para/playwright
node test/browser/notebook_viewports.mjs
node test/browser/task_journeys.mjs
node test/browser/motion_workspaces.mjs
MIX_ENV=test mix run --no-start test/browser/set_preparation.exs
```
