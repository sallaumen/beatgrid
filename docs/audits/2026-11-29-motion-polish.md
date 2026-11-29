# A Cabine — movimento funcional e acabamento profissional

Rodada após a reorganização de notebook, base `d0c260326c0161e550334b9d732f80f40ce74089`. O objetivo não é animar a aplicação inteira: é deixar clara a relação entre cada ação e seu resultado, com a presença precisa de um instrumento de DJ. Nenhuma mudança no motor de áudio, domínio, dados, dependências/configuração ou dimensões de layout. A preferência por movimento reduzido sempre prevalece.

## Registro de movimento

| Gatilho | Material e duração | O que comunica |
|---|---|---|
| Navegação para outra área | spine ativo cresce do centro, 200 ms | localização na cabine |
| Recolher/expandir navegação | largura real 216 ↔ 88 px, 200 ms, curva standard | continuidade da bancada; única transição de layout deliberada |
| Pressionar ação discreta | cor/borda, opacidade .88 e 1 px durante a pressão; 110 ms | resposta imediata; estática com movimento reduzido |
| Escolher tarefa/contexto | 6 px horizontal e opacidade .65 → 1, 200 ms | conteúdo que pertence ao controle escolhido |
| Abrir ação contextual | 4 px vertical e opacidade .6 → 1, 160 ms | popover que nasce no próprio controle |
| Expandir detalhes nativos | opacidade .65 → 1, 160 ms | novo conteúdo; área rolável não se desloca |
| Abrir folha, ferramenta ou diálogo | opacidade .7 → 1, 240 ms | profundidade e foco, sem mover controles |
| Primeiro aparecimento do player | 12 px vertical e opacidade .7 → 1, 220 ms | contexto de reprodução, com reserva de espaço imediata |
| Nova identidade de faixa | contexto curto, 200 ms | mudança real de faixa e não de posição |
| Aviso/reconexão | entrada 200 ms, saída 100 ms sem bloqueio | foco num resultado/estado que precisa de atenção |

As curvas de entrada, estado e saída estão centralizadas em `tokens.css`. Os corpos de tarefas selecionadas, identidade da faixa e divulgações recebem o novo estado sem repetir por poll, stream, digitação ou patch; nada anima valores de BPM, relógio, ganho, medidores ou posição do transporte a cada atualização. Ao concluir, nenhum transform é retido. Sob movimento reduzido, os `animationstart` decorativos são zero e o estado/foco continuam disponíveis.

## Cobertura por frente

| Responsável | Superfície revisada | PR | Verificação |
|---|---|---|---|
| Coordenação | navegação, player, avisos, feedback de sugestão, tokens | #382 | quadros, rail, áudio real, reconexão, preferência reduzida |
| Biblioteca | Biblioteca, ficha e suas categorias/edições | #381 | 77 checks em notebook/celular/ultrawide, sem repetição ao atualizar filtros, seleção ou campos |
| Curadoria | Importações/local, Repertório, Revisão, Duplicatas, Gêneros, Recuperação | #380 | 24 observações notebook normal/reduzido, 6 checks mobile/rápidos, foco e leitura de prévia somente |
| Sets | Montagem, catálogo de gravações, estudo e recorte | #384 | 28 interações e 24 alternâncias nativas pelo teclado; busca/edição sem replay |
| Cabine | Painéis, ensaio, Viagem, conferência, ferramentas | #379 | 28 interações, 90 medições, notebook estreito/normal e celular; sem alterações de eventos/motor |
| Sistema | Fila de tarefas, manutenção, ajustes | #383 | 4 contextos de navegador, 12 capturas; mudança de tarefa sem repetir polling/patch, retorno de foco e pressão normal/reduzida |

Todos os 16 caminhos LiveView e suas 19 variantes permaneceram cobertos pela matriz de viewport. A animação em estados de longa duração não é usada para decoração; a interface continua com conteúdo utilizável quando não há animação, e as listas longas mantêm rolagem interna.

## Prova

- Base: `mix lint` aprovado; Chromium real mostrou animações `none` para spine, seleção de ficha, player e diálogo de ensaio (popover já tinha 160 ms). A base reduzida mostrou `none` em todos esses casos.
- Player normal medido ao abrir: 7,20 px de deslocamento e opacidade .820 na primeira amostra, 0,84 px e .979 aproximadamente 70 ms depois, estado estável em `transform:none`, opacidade 1. O reprodutor de áudio avançou de verdade; trocar marcadores não repetiu a entrada (um único `animationstart`). Com redução, as amostras foram estáticas. Navegação lateral mediu 216 → 122,28 → 88 px; redução cortou diretamente para 88 px.
- A conexão do LiveView foi interrompida e restaurada em contexto privado do navegador. Aviso `flex` com entrada de 200 ms em modo normal, sem animação no reduzido, saiu ao reconectar; nenhum erro de página. A primeira tentativa de tornar o browser offline sozinho não encerrou o WebSocket já aberto; a segunda fechou explicitamente o socket daquela página e comprovou a recuperação.
- `mix lint`, formatação fixada, **1.289 testes Elixir (8 exclusões existentes), 592 testes JS** e CI dos seis PRs passaram. Matriz Chromium e WebKit: 114 combinações + dois estados do dock por motor, sem falhas. O novo gate de movimento verificou cinco transições reais por modo, nos dois motores, incluindo foco, estado estável e documento contido.
- A cabine foi conferida com duas faixas reais carregadas: deck A reproduziu e pausou, deck B permaneceu pausado, o atalho de crossfader moveu 50 → 56 e retornou. Documento exatamente 1280 × 720 e 1024 × 576, controles visíveis, sem erros; áudio silenciado no navegador de teste.
- Evidências locais em `/tmp/beatgrid-motion-1129/` e `/tmp/beatgrid-system-motion-evidence/`: amostras de frames, capturas e resultados por frente. Não foram acionadas operações pagas, importações ou gravações de preferências. Estados ausentes da biblioteca real foram preservados nos testes de fixtures; não se fabricou conteúdo no banco de desenvolvimento.

### Reexecutar

Com a aplicação já rodando localmente na porta 4003 e Playwright disponível externamente:

```sh
PLAYWRIGHT_MODULE=/caminho/para/playwright node test/browser/motion_workspaces.mjs
BEATGRID_BROWSER=webkit PLAYWRIGHT_MODULE=/caminho/para/playwright node test/browser/motion_workspaces.mjs
```

O teste usa um exemplo real de faixa da biblioteca; não tem IDs privados nem inicia áudio, tarefas pagas ou operações persistentes. Valida navegação, popup, painel de faixa, ferramenta nativa, ensaio e contexto de ajustes com e sem movimento. A matriz `test/browser/notebook_viewports.mjs` continua sendo a prova das dimensões responsivas. Hardware MIDI físico não foi testado nesta rodada. Sem deploy.
