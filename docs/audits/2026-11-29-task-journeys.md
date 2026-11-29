# Beatgrid — continuidade do trabalho (29/11/2026)

## Direção

Depois das rodadas de densidade, movimento e contraste, o próximo ganho está em reduzir as interrupções durante a preparação de um baile. A revisão aplicou heurísticas gerais de navegação, feedback, recuperação de busca e previsibilidade, sem importar padrões de landing page ou acrescentar um segundo sistema visual. Workflow `navigation-ux` e, nos campos de busca, `direct-interactions` (Elixir Agent Kit 1.2.2).

Base `cb1bcfbc` após #394; lint completo inicial aprovado. Revisão paralela por superfície, contrato compartilhado da ficha com responsável único. #396 e #401 também integrados de outra frente, sem alterações nos arquivos de áudio por esta frente.

## Mapa de navegação / cobertura

| Origem | Antes, observado no app | Depois | Estado que sobrevive ao retorno | Responsável / PR |
|---|---|---|---|---|
| Biblioteca | Filtros e ordem preservados; rolagem volta ao topo | Mantido (sem mudança cosmética) | Filtros e ordem canônicos, não a posição na lista | Biblioteca / revisado |
| Revisão | Ficha voltava para `/` | Voltar à revisão, aba ativa | `aba` (nomes, classificação, auditoria) | Curadoria / #397 |
| Importações online | Ficha voltava para `/` | Voltar às importações | Origem online e lote, se presente | Curadoria / #397 |
| Importações locais | Link simples para ficha (código, recibo real indisponível) | Voltar às importações locais | Origem local, lote do recibo quando disponível | Curadoria / #397 |
| Recuperação | Ficha voltava para `/`; filtros só no processo da tela | Voltar à recuperação, filtros endereçáveis | Busca e disponibilidade; voltar/avançar e recarga | Curadoria / #397 |
| Duplicatas | Link simples para ficha (código, fila real vazia) | Voltar às duplicatas | Fila; escolha do arquivo a manter continua transitória | Curadoria / #397 |
| Montagem | Já retornava ao set | Mantido; seção correta ativa na navegação | ID do set | Coordenação / #395 |
| Gravação | Ficha de segmento voltava para `/` | Voltar à gravação | ID da gravação existente; ficha de versão relacionada mantém origem | Sets / #400 |
| Discotecagem | Ficha abre em outra aba para preservar execução | Mantido | Nenhuma troca de motor ou aba na cabine | Cabine / revisado |
| Painel | Contagens de gênero e confiança sem ação | Links para os filtros exatos da Biblioteca | Gênero e confiança alta/baixa; Lacunas segue sendo ação distinta | Sistema / #399 |

A ficha aceita apenas destinos locais conhecidos, identificadores válidos e filtros específicos, preserva as rotas antigas de Biblioteca e set, e cai na Biblioteca se a gravação não existir. #395 centraliza esse contrato e a indicação de seção ativa; não expõe uma URL arbitrária de retorno. Ações de decisão, modais de confirmação, prévias ainda não salvas, expansão de grupos, rolagem e seleção em lote não passam a ser persistidas. Não se reativa uma seleção de aprovação ao retornar de outra tela.

## Busca sem resultados

- Montagem: distinguir a busca inicial de uma busca sem correspondência, indicar como buscar, limpar em um gesto e devolver foco ao campo. O navegador revelou que o LiveView preservava o texto do campo focado; o ajuste limpa o valor visual antes de restaurar o foco. Testada digitação logo após limpar, inclusive com debounce pendente.
- Cabine: estado vazio da biblioteca diferente da ausência de correspondência; atalho **Limpar**, status acessível e Enter na busca. Nenhum efeito no transporte, deck, fila ou áudio.
- Painel: links com foco visível, altura de toque deliberada e sem novas caixas. Somente métricas cujos filtros já existem são acionáveis. Exemplo real antes/depois: Forró Roots 174, confiança alta 335, confiança baixa 68. As contagens podem mudar com a biblioteca.

## Oportunidades encontradas, não implementadas às pressas

| Prioridade | Evidência observada | Próxima solução com qualidade |
|---|---|---|
| Alta | Biblioteca em 1280×720: abrir faixa em `/?bpm_min=80` a 1749 px e retornar reinicia a rolagem em 0. | Cursor por ID no resultado ordenado, consulta de posição/janela limitada, navegação para páginas anteriores e foco restaurado. A consulta atual tem limite/offset e desempate por ID; `library_ids` ignora a paginação e não tem ordem. Não carregar todas as páginas nem fingir que um ID solto resolve. |
| Alta | Ajustes: alterar LUFS digitando −12,5, trocar de grupo e retornar restaurou −10,0 sem feedback (nenhum valor foi salvo). | Preservar rascunho local por campo, indicação de alteração pendente, manter Salvar/Restaurar explícitos, lidar com valor inválido. |
| Média | Tarefa de ganho em `/jobs?worker=GainApplyWorker` abre Manutenção no grupo de áudio padrão, não Volume. | Links bidirecionais entre seção de manutenção e trabalhador correspondente; manter a navegação existente e foco no destino. |
| Média | Ficha: “Próxima faixa” é recomendação harmônica, não a próxima faixa da lista filtrada. | Avaliar navegação anterior/próxima no escopo da pesquisa, sem confundir recomendação musical, sem tocar automaticamente e sem nova barra de ferramentas. |
| Média | Avaliar uma faixa isolada requer abrir ficha ou usar seleção em lote. | Se for frequente na curadoria, aproveitar o menu de linha e a mesma ação de avaliação (0–10 e limpar). |

A primeira proposta foi investigada em profundidade e adiada para evitar uma mudança incompleta no carregamento de milhares de faixas. As outras são hipóteses de produto sustentadas por fricção real, não requisitos de implementação desta rodada.

## Reprodução da verificação

Com o servidor local existente na porta 4003 e Playwright disponível:

```sh
PLAYWRIGHT_MODULE=/caminho/para/playwright node test/browser/task_journeys.mjs
BEATGRID_BROWSER=webkit PLAYWRIGHT_MODULE=/caminho/para/playwright node test/browser/task_journeys.mjs
```

O script descobre exemplos do acervo, abre a ficha pelos links reais, confere histórico, recarga, destino e navegação ativa, testa recuperação de busca sem resultado e informa estados indisponíveis. Complementa (não substitui) `notebook_viewports.mjs`, `motion_workspaces.mjs` e `contrast_workspaces.mjs`. Casos sem dados reais são cobertos em testes com fixtures. Evidências locais em `/tmp/beatgrid-journeys-1129/` (sem inclusão de informações da coleção no git).


## Validação integrada

- Cinco PRs de implementação (#395, #397–400) mergeados após CI verde. Gate local na versão integrada `a2027779`: lint completo sem erros (incluindo Credo, Sobelow e Dialyzer), **1.304 testes Elixir aprovados, 8 exclusões já existentes**, 601 testes JS aprovados (inclui #396); após sincronizar #401, 602 testes JS aprovados.
- 42 percursos verificados no aplicativo real (21 em cada um de Chromium e WebKit, em 1280×720 e 375×812), sem estados indisponíveis na matriz de amostras. Inclui destinos de retorno, histórico/recarga, contagens de drilldown e recuperação com foco. Recibo local e duplicata pendente não tinham exemplo real nesta coleção; fixtures verificam seus links e retornos.
- Busca da cabine: quatro combinações reais (dois motores, 1280×720 e 1024×576), limpar por teclado/mouse, sem perda de foco manual nem navegação por Enter. Montagem: dois motores × duas larguras, inclusive digitação após limpar com debounce pendente. Painel: 375×812, 1280×720, 1280×800 e 2560×1080; foco de 2 px, alvo de gênero 32 px, confiança 24 px desktop / 32 px celular, e biblioteca retorna a contagem informada. Nenhuma alteração na seleção de Lacunas ao abrir a biblioteca.
- Matriz de viewport: 114 estados e dois estados extras por motor, sem transbordamento do documento desktop, amostras ausentes ou erros; movimento: cinco transições × duas preferências × dois motores; contraste: 38 estados, 1.584 amostras elegíveis, zero achados (amostragem de texto sobre fundo plano, não auditoria de acessibilidade exaustiva).
- Player global e cabine: reprodução e pausa reais com navegador silenciado, 1280×720/1024×576, dois decks carregados (apenas A tocou), crossfader por teclado 50 → 56 → retorno, documento exatamente do tamanho da janela. Hardware MIDI não testado nesta rodada.
- Sem chamadas pagas, ações de importação, exclusões/movimentos de arquivos ou alterações de preferências. A alteração local preexistente de `root.html.heex` e artefatos de outras frentes foram preservados. Sem deploy.
