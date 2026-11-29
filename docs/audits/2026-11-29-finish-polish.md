# A Cabine — acabamento de contraste e iconografia

Continuação da revisão de notebook e movimento, base `03112bc1436be9af8475c353e65c0ad730d8305a` (inclui #386, trabalho de áudio de outra frente). A identidade escura, escala de texto, layout e linguagem de movimento são preservadas. O objetivo é corrigir problemas encontrados no navegador, não produzir mudanças arbitrárias.

## Evidência renderizada

Em Chromium, 19 rotas/variantes com dados reais, a 1280 × 720 e 375 × 812 CSS px, com movimento reduzido para medir o estado estável. Medição de cores computadas das amostras de texto visíveis sobre fundos planos, compostos com suas transparências. A referência é 4,5:1 para texto normal, 3:1 para texto grande. Imagens/gradientes, elementos fechados/ocultos, desabilitados e com opacidade parcial, opções nativas e ícones não entram nesta amostra. Não é certificação completa de acessibilidade.

| Caso observado | Antes | Depois |
|---|---:|---:|
| Contadores das abas da revisão — selecionado | 4,16:1 | 5,48:1 |
| Contadores das abas da revisão — não selecionado | 4,08:1 | 5,53:1 |
| Contador zero selecionado do repertório | 4,22:1 | 7,18:1 |
| Transição selecionada na montagem (amostra detalhada) | 3,75:1 | 5,88:1 |
| Sem match / faixa já incluída / apagar áudio (estado neutro) | 4,22:1 | 5,72:1 |
| Modo de recorte selecionado | 4,16:1 | 5,48:1 |
| Recorte: indicador de tesoura | 4,22:1 | 6,42:1 |
| Cabine: indicador neutro de direção/scratch | 4,22:1 | 5,72:1 |

A matriz comparável passou de **38 ocorrências potenciais abaixo da referência em 1.639 amostras para zero em 1.577 amostras elegíveis**, sem erro JavaScript. As contagens de amostras mudam porque símbolos de ação deixam de ser texto e passam a ícones. Os ícones renderizam máscaras Heroicons reais, mantendo o nome acessível, alvo e foco. Não foi alterada a paleta: o tom secundário/soft separa texto legível do tingimento semântico da superfície. Não se aumentou indiscriminadamente nenhum controle (nenhum alvo icon-only elegível abaixo de 24 px na amostra inicial).

## Cobertura

| Responsável | Superfície | PR | Estado |
|---|---|---|---|
| Coordenação | chip de confiança; controles compartilhados, Selo Ouro, player global | #392 | validado |
| Biblioteca | recorte, filtro, seleção, ficha, fechamento e reprodução original | #390 | validado — 63 checks, quatro larguras |
| Curadoria | importações, painel, revisão, duplicatas, gêneros e resgate | #389 | validado — 18 combinações; ajustes apenas nos casos observados |
| Sets | montagem, gravações e estudo/recorte; seleção de transição | #388 | validado — contraste real e foco nos estados estendidos |
| Cabine | transportes, ejeção, tocada, estado neutro MIDI/ferramentas | #391 | validado — 13 checks pausados, mais reprodução real |
| Sistema | tarefas, manutenção e ajustes | sem diff | revisado; nenhuma ocorrência baixa na amostra ou mudança cosmética necessária |

Os símbolos matemáticos e musicais de dados mantêm seu significado. Ícones de ação usam a família que já existia no sistema; não há fonte, biblioteca ou dependência nova. A classe de ícone de play/pause e `aria-pressed` seguem o evento real de mídia, sem introduzir um segundo estado de reprodução. O teste unitário foi escrito antes da mudança (falhou com o controle antigo e passou com o novo). A lógica de áudio, as operações de arquivo e a concorrência do ensaio permanecem fora deste escopo.

## Validação

- Lint da base aprovado. Gate candidato: lint, formatação fixada, 1.292 testes Elixir (8 exclusões existentes) e 595 testes JS; todas as verificações CI dos cinco PRs de implementação. Matriz de viewport em Chromium/WebKit (114 combinações e dois estados extras por motor) e gate de movimento (cinco transições × duas preferências × dois motores) sem falhas.
- Player e cabine reais a 1280 × 720 e 1024 × 576: ícones `hero-play-solid` e `hero-pause-solid` renderizados por máscara CSS 16 × 16; `aria-pressed` acompanha reprodução e pausa. Dois decks carregados; A reproduziu e pausou, B permaneceu pausado. Atalho de crossfader 50 → 56 e retorno; documento igual à janela. Áudio silenciado no navegador de teste.
- Auditoria reproduzível abaixo com exemplos descobertos no acervo: 38 estados, 1.583 amostras elegíveis e nenhuma ocorrência, sem IDs privados fixos. Evidências antes/depois em `/tmp/beatgrid-finish-1129/evidence/` e subpastas por superfície. Estados indisponíveis no acervo (por exemplo, resolver duplicatas) têm cobertura por fixtures, não foram fabricados. Sem chamadas pagas, operações de arquivo ou gravações de preferências.
- #387 (eco do ensaio) de outra frente foi incorporado ao mesmo arquivo de apresentação da cabine em hunk independente, preservando as duas mudanças. Alteração local preexistente em `root.html.heex` preservada. Não há deploy.

### Reexecutar a amostra de contraste

Com Beatgrid já rodando localmente em 4003 e Playwright disponível:

```sh
PLAYWRIGHT_MODULE=/caminho/para/playwright node test/browser/contrast_workspaces.mjs
```

O comando lê somente o conteúdo existente, reporta as amostras elegíveis e os achados, falha quando encontra texto potencialmente abaixo da referência ou falta um exemplo real. Os gates de viewport e movimento continuam separados. A avaliação de contraste em imagens, transparências complexas, ícones e outros estados deve ser feita em contexto. Hardware MIDI físico não foi testado.
